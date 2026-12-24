use crate::{Result, Shared, dtx, pairing::{Record, valid_udid}, update};
use idevice::{
    Idevice, IdeviceService, ReadWrite, RsdService,
    core_device_proxy::CoreDeviceProxy, diagnostics_relay::DiagnosticsRelayClient,
    dvt::{graphics::GraphicsClient, remote_server::RemoteServerClient},
    rsd::RsdHandshake,
};
use plist::{Dictionary, Value};
use rustls::pki_types::ServerName;
use std::{future::Future, io::{self, Cursor}, net::SocketAddr};
use tokio::{io::{AsyncReadExt, AsyncWriteExt}, net::TcpStream, time::{Duration, sleep, timeout}};
use tokio_rustls::TlsConnector;

type Socket = Box<dyn ReadWrite>;

async fn limit<T>(code: i32, f: impl Future<Output = Result<T>>) -> Result<T> {
    timeout(Duration::from_secs(9), f).await.map_err(|_| code)?
}

fn tcp_failure(addr: SocketAddr, state: &Shared, error: io::Error) -> i32 {
    let kind = error.kind();
    let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
    s.sample.detail = error.raw_os_error().unwrap_or(0);
    s.tcp_error = Some(format!("{addr} | std::io::ErrorKind::{kind:?}"));
    match kind {
        io::ErrorKind::PermissionDenied => 201,
        io::ErrorKind::TimedOut => 204,
        _ => 203,
    }
}

async fn tcp(addr: SocketAddr, state: &Shared) -> Result<TcpStream> {
    connect_with_deadline(addr, state, Duration::from_secs(9), TcpStream::connect(addr)).await
}

async fn connect_with_deadline(addr: SocketAddr, state: &Shared, deadline: Duration,
                               connect: impl Future<Output = io::Result<TcpStream>>) -> Result<TcpStream> {
    // A Tokio deadline has no OS errno. Preserve that distinction from ETIMEDOUT.
    timeout(deadline, connect).await
        .unwrap_or_else(|_| Err(io::ErrorKind::TimedOut.into()))
        .map_err(|e| tcp_failure(addr, state, e))
}

async fn secure(stream: TcpStream, record: &Record) -> Result<Socket> {
    let tls = TlsConnector::from(record.tls.clone())
        .connect(ServerName::try_from("Device").map_err(|_| 303)?, stream)
        .await.map_err(|e| if e.to_string().contains("DeviceCertificate") { 304 } else { 303 })?;
    Ok(Box::new(tls))
}

async fn request(io: &mut dyn ReadWrite, name: &str, fields: &[(&str, &str)]) -> Result<Dictionary> {
    let mut req = Dictionary::new();
    req.insert("Request".into(), Value::String(name.into()));
    req.insert("Label".into(), Value::String("Pulse".into()));
    for &(key, val) in fields { req.insert(key.into(), Value::String(val.into())); }
    let mut bytes = Vec::new();
    Value::Dictionary(req).to_writer_xml(&mut bytes).map_err(|_| 301)?;
    io.write_u32(bytes.len() as u32).await.map_err(|_| 301)?;
    io.write_all(&bytes).await.map_err(|_| 301)?;
    io.flush().await.map_err(|_| 301)?;
    let size = io.read_u32().await.map_err(|_| 301)? as usize;
    if !(1..=1_048_576).contains(&size) { return Err(301); }
    bytes.resize(size, 0);
    io.read_exact(&mut bytes).await.map_err(|_| 301)?;
    let response = Value::from_reader(Cursor::new(bytes)).map_err(|_| 301)?
        .into_dictionary().ok_or(301)?;
    if let Some(err) = response.get("Error") {
        return Err(match err.as_string() {
            Some("InvalidHostID") => 305,
            Some("PasswordProtected" | "DeviceLocked") => 306,
            Some("InvalidService" | "ServiceProhibited") => 402,
            _ => 302,
        });
    }
    Ok(response)
}

async fn session(mut stream: TcpStream, record: &Record) -> Result<Socket> {
    let reply = request(&mut stream, "StartSession",
        &[("HostID", &record.host), ("SystemBUID", &record.buid)]).await?;
    if reply.get("EnableSessionSSL").and_then(Value::as_boolean) != Some(true) {
        return Err(302);
    }
    let mut tls = secure(stream, record).await?;
    let reply = request(&mut *tls, "GetValue", &[("Key", "UniqueDeviceID")]).await?;
    let id = reply.get("Value").and_then(Value::as_string).filter(|id| valid_udid(id)).ok_or(307)?;
    if record.udid.as_ref().is_some_and(|expected| !id.eq_ignore_ascii_case(expected)) {
        return Err(307);
    }
    Ok(tls)
}

async fn service(lock: &mut Socket, addr: SocketAddr, record: &Record, name: &str) -> Result<Idevice> {
    let reply = request(&mut **lock, "StartService", &[("Service", name)]).await?;
    let port = reply.get("Port").and_then(Value::as_unsigned_integer)
        .and_then(|p| u16::try_from(p).ok()).filter(|p| *p > 0).ok_or(402)?;
    let stream = TcpStream::connect(SocketAddr::new(addr.ip(), port)).await.map_err(|_| 403)?;
    let socket: Socket = if reply.get("EnableServiceSSL").and_then(Value::as_boolean) == Some(true) {
        secure(stream, record).await?
    } else { Box::new(stream) };
    Ok(Idevice::new(socket, "Pulse"))
}

fn power_reading(d: &Dictionary) -> Option<(f64, f64)> {
    let mv = d.get("Voltage")?.as_unsigned_integer()?;
    let raw = d.get("InstantAmperage").or_else(|| d.get("Amperage"))?;
    let raw_ma = raw.as_signed_integer().or_else(|| raw.as_unsigned_integer().map(|u| u as i64))?;
    let ma = if (0x8000_0000..=0xffff_ffff).contains(&raw_ma) {
        raw_ma as i32 as i64
    } else { raw_ma };
    if !(2000..=5500).contains(&mv) || !(-15000..=15000).contains(&ma) { return None; }
    Some((mv as f64 / 1000.0, ma as f64 / 1000.0))
}

async fn battery(state: &Shared, mut lock: Socket, addr: SocketAddr, record: Record) {
    let Ok(device) = limit(601, service(&mut lock, addr, &record,
        &DiagnosticsRelayClient::service_name())).await else {
        update(state, |s| s.power = -1);
        return;
    };
    drop(lock);
    drop(record);
    let mut relay = DiagnosticsRelayClient::new(device);
    let classes = ["AppleSmartBattery", "IOPMPowerSource"];
    let mut class = 0;
    loop {
        let sample = timeout(Duration::from_secs(4),
            relay.ioregistry(None, None, Some(classes[class]))).await
            .ok().and_then(|r| r.ok()).flatten().and_then(|d| power_reading(&d));
        if sample.is_none() && class == 0 {
            class = 1;
            continue;
        }
        update(state, |s| {
            if let Some((v, i)) = sample {
                s.volts = v;
                s.amps = i;
                s.watts = (v * i).abs();
                s.power = 1;
            } else {
                s.volts = f64::NAN;
                s.amps = f64::NAN;
                s.watts = f64::NAN;
                s.power = -1;
            }
        });
        if sample.is_none() { return; }
        sleep(Duration::from_secs(2)).await;
    }
}

pub async fn run(state: &Shared, record: Record, addr: SocketAddr,
                 archive: Vec<u8>, scale: f64) -> Result<()> {
    update(state, |s| s.stage = 2);
    let raw = tcp(addr, state).await?;
    update(state, |s| s.stage = 3);
    let mut lock = limit(300, session(raw, &record)).await?;
    update(state, |s| s.stage = 4);
    let proxy = limit(400, async {
        let dev = service(&mut lock, addr, &record, &CoreDeviceProxy::service_name()).await?;
        CoreDeviceProxy::new(dev).await.map_err(|_| 404)
    }).await?;
    let port = proxy.tunnel_info().server_rsd_port;
    let mut adapter = proxy.create_software_tunnel().map_err(|_| 405)?.to_async_handle();
    update(state, |s| s.stage = 5);
    let mut rsd = limit(410, async {
        let stream = adapter.connect(port).await.map_err(|_| 411)?;
        RsdHandshake::new(stream).await.map_err(|_| 412)
    }).await?;
    let dvt_port = rsd.services.get("com.apple.instruments.dtservicehub").ok_or(413)?.port;
    update(state, |s| s.stage = 6);
    let monitoring = async {
        let stream = limit(501, async { adapter.connect(dvt_port).await.map_err(|_| 502) }).await?;
        let warning = match dtx::trace(stream, state, archive, scale).await {
            Ok(()) => return Ok(()),
            Err(code) => code,
        };
        update(state, |s| {
            s.warning = warning;
            s.stage = 6;
            s.source = 0;
            s.low1 = f64::NAN;
            s.low5 = f64::NAN;
            s.jitter = f64::NAN;
            s.frame_ms = f64::NAN;
        });
        let mut client: RemoteServerClient<Socket> = limit(501, async {
            RemoteServerClient::connect_rsd(&mut adapter, &mut rsd).await.map_err(|_| 502)
        }).await?;
        let mut graphics = timeout(Duration::from_secs(8), GraphicsClient::new(&mut client))
            .await.map_err(|_| 501)?.map_err(|_| 503)?;
        limit(501, async { graphics.start_sampling(0.25).await.map_err(|_| 504) }).await?;
        loop {
            let tick = limit(505, async { graphics.sample().await.map_err(|_| 506) }).await?;
            if tick.fps.is_finite() && (0.0..=500.0).contains(&tick.fps) {
                update(state, |s| {
                    s.stage = 7;
                    s.source = 2;
                    s.fps = tick.fps;
                    s.sequence += 1;
                });
            }
        }
    };
    let power = battery(state, lock, addr, record);
    tokio::pin!(monitoring);
    tokio::select! {
        result = &mut monitoring => result,
        _ = power => monitoring.await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tcp_failure_preserves_kind_address_and_os_error() {
        let state = Shared::default();
        let addr = "[::1]:62078".parse().unwrap();
        let denied = io::Error::from_raw_os_error(1); // EPERM on Darwin
        assert_eq!(tcp_failure(addr, &state, denied), 201);
        {
            let s = state.lock().unwrap();
            assert_eq!(s.sample.detail, 1);
            assert_eq!(s.tcp_error.as_deref(), Some("[::1]:62078 | std::io::ErrorKind::PermissionDenied"));
        }
        assert_eq!(tcp_failure(addr, &state, io::ErrorKind::TimedOut.into()), 204);
        let s = state.lock().unwrap();
        assert_eq!(s.sample.detail, 0);
        assert!(s.tcp_error.as_ref().unwrap().ends_with("TimedOut"));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn loopback_can_connect() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let state = Shared::default();
        let client = tcp(addr, &state).await.unwrap();
        assert_eq!(client.peer_addr().unwrap(), addr);
        assert!(state.lock().unwrap().tcp_error.is_none());
    }

    #[tokio::test(flavor = "current_thread")]
    async fn refused_and_unanswered_connections_are_distinct() {
        // A closed port may silently drop SYNs on a hosted runner. Supply both
        // outcomes explicitly so the test doesn't depend on its firewall.
        let addr = "127.0.0.1:62078".parse().unwrap();
        let state = Shared::default();
        let refused = std::future::ready(Err(io::ErrorKind::ConnectionRefused.into()));
        let result = connect_with_deadline(addr, &state, Duration::from_secs(1), refused).await;
        assert_eq!(result.unwrap_err(), 203);
        assert!(state.lock().unwrap().tcp_error.as_ref().unwrap().ends_with("ConnectionRefused"));
        let result = connect_with_deadline(addr, &state, Duration::from_millis(1),
                                           std::future::pending()).await;
        assert_eq!(result.unwrap_err(), 204);
        let s = state.lock().unwrap();
        assert_eq!(s.sample.detail, 0);
        assert_eq!(s.tcp_error, Some(format!("{addr} | std::io::ErrorKind::TimedOut")));
    }

    #[test]
    fn signed_current() {
        let mut values = Dictionary::new();
        values.insert("Voltage".into(), Value::from(4000i64));
        assert_eq!(power_reading(&values), None);
        values.insert("InstantAmperage".into(), Value::from(-1250i64));
        assert_eq!(power_reading(&values), Some((4.0, -1.25)));
        values.insert("InstantAmperage".into(), Value::from(4_294_966_046i64));
        assert_eq!(power_reading(&values), Some((4.0, -1.25)));
    }
}
