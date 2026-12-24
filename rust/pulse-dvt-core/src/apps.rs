use crate::{Result, Shared, dtx::{open, packet, send}, game::Output};
use idevice::{ReadWrite, dvt::message::AuxValue, installation_proxy::InstallationProxyClient,
    springboardservices::SpringBoardServicesClient};
use plist::{Dictionary, Value};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::time::{Duration, sleep, timeout};

fn line(app: &Value) -> Option<(String, String)> {
    let app = app.as_dictionary()?;
    let get = |key: &str| app.get(key).and_then(Value::as_string).filter(|s| !s.trim().is_empty());
    let bundle = get("CFBundleIdentifier")?;
    let name = get("CFBundleDisplayName").or(get("CFBundleName")).unwrap_or(bundle)
        .replace(|c: char| c.is_control(), " ");
    let game = get("LSApplicationCategoryType").is_some_and(|c| c.contains("games"));
    Some((name.to_lowercase(), format!("{bundle}\t{name}\t{}\n", game as u8)))
}

pub async fn list(client: Option<InstallationProxyClient>, state: &Shared) {
    let Some(mut client) = client else { return };
    let fields = ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName", "LSApplicationCategoryType"];
    let mut options = Dictionary::new();
    options.insert("ApplicationType".into(), "User".into());
    options.insert("ReturnAttributes".into(), Value::Array(fields.map(Value::from).to_vec()));
    let Ok(Ok(found)) = timeout(Duration::from_secs(20), client.browse(Some(Value::Dictionary(options)))).await
        else { return };
    let mut lines: Vec<_> = found.iter().filter_map(line).collect();
    lines.sort();
    state.lock().unwrap_or_else(|e| e.into_inner()).apps = Some(lines.into_iter().map(|l| l.1).collect());
}

// One at a time and only on request, so that nothing runs behind a game.
pub async fn icons(client: Option<SpringBoardServicesClient>, state: &Shared) {
    let Some(mut client) = client else { return };
    let mut faults = 0;
    while faults < 3 {
        let next = {
            let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
            if s.icons.len() < 32 { s.wanted.pop_front() } else { None }
        };
        let Some(bundle) = next else {
            sleep(Duration::from_millis(300)).await;
            continue;
        };
        match timeout(Duration::from_secs(5), client.get_icon_pngdata(bundle.clone())).await {
            Ok(Ok(png)) => {
                faults = 0;
                state.lock().unwrap_or_else(|e| e.into_inner()).icons.push_back((bundle, png));
            }
            // A late answer would be taken for the next app's icon.
            Err(_) => return,
            Ok(Err(_)) => faults += 1,
        }
    }
}

fn arguments(bundle: String, mode: i32) -> Vec<AuxValue> {
    let mut environment = Dictionary::new();
    if mode > 0 {
        // Transparent, not hidden: a hidden HUD stops writing.
        for (key, value) in [("MTL_HUD_ENABLED", "1"), ("MTL_HUD_LOG_ENABLED", "1"), ("MTL_HUD_OPACITY", "0")] {
            environment.insert(key.into(), value.into());
        }
    }
    if mode == 2 { environment.insert("OS_ACTIVITY_DT_MODE".into(), "enable".into()); }
    let mut options = Dictionary::new();
    options.insert("StartSuspendedKey".into(), false.into());
    // The HUD needs a fresh start. Otherwise a running game keeps its progress.
    options.insert("KillExisting".into(), (mode > 0).into());
    [Value::String(String::new()), Value::String(bundle), Value::Dictionary(environment),
     Value::Array(vec![]), Value::Dictionary(options)].map(AuxValue::archived_value).into()
}

fn finish(state: &Shared, code: i32) {
    let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
    if s.launch == 1 { s.launch = code; }
}

async fn replies(mut reader: impl AsyncRead + Unpin, state: &Shared) -> Result<()> {
    let mut output = Output::default();
    loop {
        let p = packet(&mut reader).await?;
        if p.conversation == 0 && p.kind == 2 { output.receive(p.aux, state); }
        if p.conversation != 1 || p.id < 2 { continue; }
        let refused = p.kind == 4 || p.body.windows(7).any(|w| w == b"NSError");
        finish(state, if refused { -1 } else { 2 });
    }
}

async fn requests(mut writer: impl AsyncWrite + Unpin, state: &Shared) -> Result<()> {
    let mut id = 2;
    loop {
        let request = state.lock().unwrap_or_else(|e| e.into_inner()).request.take();
        if let Some((bundle, mode)) = request {
            send(&mut writer, id, 1,
                 "launchSuspendedProcessWithDevicePath:bundleIdentifier:environment:arguments:options:",
                 arguments(bundle, mode), true).await?;
            id += 1;
        }
        sleep(Duration::from_millis(250)).await;
    }
}

async fn serve(mut io: impl ReadWrite, state: &Shared) -> Result<()> {
    timeout(Duration::from_secs(8), open(&mut io, 1, 1, "com.apple.instruments.server.services.processcontrol"))
        .await.map_err(|_| 501)??;
    // Keep reading: started apps may also send their output here.
    let (reader, writer) = tokio::io::split(io);
    tokio::select! {
        result = replies(reader, state) => result,
        result = requests(writer, state) => result,
    }
}

pub async fn launcher(io: Option<impl ReadWrite>, state: &Shared) {
    if let Some(io) = io { let _ = serve(io, state).await; }
    loop {
        finish(state, -1);
        sleep(Duration::from_secs(1)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_lines() {
        let mut app = Dictionary::new();
        assert!(line(&Value::Dictionary(app.clone())).is_none());
        app.insert("CFBundleIdentifier".into(), "com.x.y".into());
        app.insert("CFBundleName".into(), "A\tB".into());
        assert_eq!(line(&Value::Dictionary(app.clone())).unwrap().1, "com.x.y\tA B\t0\n");
        app.insert("CFBundleDisplayName".into(), "Oyun".into());
        app.insert("LSApplicationCategoryType".into(), "public.app-category.racing-games".into());
        assert_eq!(line(&Value::Dictionary(app)).unwrap().1, "com.x.y\tOyun\t1\n");
    }

    #[tokio::test]
    async fn icons_answer_requests() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let state = Shared::default();
        state.lock().unwrap().wanted = ["bad".to_owned(), "com.x.y".to_owned()].into();
        let (near, mut far) = tokio::io::duplex(65536);
        let phone = async {
            for name in ["bad", "com.x.y"] {
                let size = far.read_u32().await.unwrap() as usize;
                let mut body = vec![0; size];
                far.read_exact(&mut body).await.unwrap();
                assert!(body.windows(name.len()).any(|w| w == name.as_bytes()));
                let mut answer = Dictionary::new();
                if name != "bad" { answer.insert("pngData".into(), Value::Data(vec![1, 2, 3])); }
                let mut out = Vec::new();
                Value::Dictionary(answer).to_writer_xml(&mut out).unwrap();
                far.write_u32(out.len() as u32).await.unwrap();
                far.write_all(&out).await.unwrap();
            }
            while state.lock().unwrap().icons.is_empty() { sleep(Duration::from_millis(5)).await; }
        };
        let client = SpringBoardServicesClient::new(idevice::Idevice::new(Box::new(near), ""));
        tokio::select! {
            _ = icons(Some(client), &state) => panic!(),
            result = timeout(Duration::from_secs(5), phone) => result.unwrap(),
        }
        assert_eq!(state.lock().unwrap().icons, [("com.x.y".to_owned(), vec![1, 2, 3])]);
    }

    #[tokio::test]
    async fn game_output_becomes_frames() {
        let state = Shared::default();
        let (near, mut far) = tokio::io::duplex(65536);
        for text in ["hello\n", "metal-HUD: 10,100.5,200.5,16.67,3.1,16.", "67,3.0,33.33,4\n"] {
            send(&mut far, 1, -1, "outputReceived:fromProcess:atTime:",
                 vec![AuxValue::archived_value(text), AuxValue::U32(7)], false).await.unwrap();
        }
        drop(far);
        assert!(replies(near, &state).await.is_err());
        let s = state.lock().unwrap();
        assert_eq!((s.game, s.sample.source), (4, 4));
        assert_eq!(s.frames, [16.67, 16.67, 33.33]);
    }

    #[tokio::test]
    async fn launch_reports_a_lost_connection() {
        let state = Shared::default();
        state.lock().unwrap().launch = 1;
        let (near, far) = tokio::io::duplex(64);
        drop(far);
        tokio::select! {
            _ = launcher(Some(near), &state) => {}
            _ = sleep(Duration::from_millis(200)) => {}
        }
        assert_eq!(state.lock().unwrap().launch, -1);
    }
}
