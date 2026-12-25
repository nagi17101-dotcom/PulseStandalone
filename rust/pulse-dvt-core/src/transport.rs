use crate::{Result, Shared, apps, dtx, load, power::{Heat, Live, details, features, start_weights}, update};
use idevice::{
    IdeviceError, ReadWrite, RsdService,
    diagnostics_relay::DiagnosticsRelayClient,
    dvt::{graphics::GraphicsClient, remote_server::RemoteServerClient},
    heartbeat::HeartbeatClient,
    installation_proxy::InstallationProxyClient,
    springboardservices::SpringBoardServicesClient,
    remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native},
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use plist::Dictionary;
use std::{future::Future, io, net::{IpAddr, SocketAddr}};
use std::time::Instant;
use tokio::{net::TcpStream, time::{Duration, sleep, timeout}};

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

// Prove possession of the paired key. Never fall back to a new pairing here:
// that would put an unexpected prompt on screen in the middle of a measurement.
async fn verify(stream: TcpStream, record: &mut RpPairingFile)
    -> Result<RemotePairingClient<RpPairingSocket<TcpStream>>> {
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), "Pulse");
    client.attempt_pair_verify().await.map_err(|_| 301)?;
    client.validate_pairing(record).await.map_err(|e| match e {
        IdeviceError::Socket(_) => 301,
        _ => 305,
    })?;
    Ok(client)
}

// The device opens a one-off port for the encrypted tunnel. Everything after
// this point travels through a TCP stack inside the app.
async fn tunnel(client: &mut RemotePairingClient<RpPairingSocket<TcpStream>>, addr: SocketAddr)
    -> Result<(AdapterHandle, u16)> {
    let port = client.create_tcp_listener().await.map_err(|_| 402)?;
    let stream = TcpStream::connect(SocketAddr::new(addr.ip(), port)).await.map_err(|_| 403)?;
    let tunnel = connect_tls_psk_tunnel_native(stream, client.encryption_key())
        .await.map_err(|_| 404)?;
    let host: IpAddr = tunnel.info.client_address.parse().map_err(|_| 405)?;
    let device: IpAddr = tunnel.info.server_address.parse().map_err(|_| 405)?;
    let mss = (tunnel.info.mtu as usize).saturating_sub(60); // IPv6 + TCP headers
    let rsd = tunnel.info.server_rsd_port;
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), host, device);
    adapter.set_mss(mss);
    Ok((adapter.to_async_handle(), rsd))
}

// Optional services must not take the frame measurement down with them.
async fn optional<T: RsdService>(adapter: &mut AdapterHandle, rsd: &mut RsdHandshake) -> Option<T> {
    timeout(Duration::from_secs(5), T::connect_rsd(adapter, rsd)).await.ok()?.ok()
}

// iOS closes the shim services when nobody answers its heartbeat.
async fn heartbeat(client: Option<HeartbeatClient>) {
    let Some(mut client) = client else { return };
    let mut wait = 30;
    while let Ok(interval) = client.get_marco(wait).await {
        if client.send_polo().await.is_err() { return; }
        wait = interval.saturating_add(5);
    }
}

fn battery_celsius(d: &Dictionary) -> Option<f64> {
    let nested = || d.get("BatteryData")?.as_dictionary()?.get("Temperature");
    let raw = d.get("Temperature").or_else(nested)?.as_signed_integer()?;
    (-2000..=10000).contains(&raw).then(|| raw as f64 / 100.0)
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

fn flag(d: &Dictionary, name: &str) -> bool {
    d.get(name).is_some_and(|v| v.as_boolean().unwrap_or(v.as_unsigned_integer() == Some(1)))
}

// What the whole phone uses, in watts. The battery current is one instant, this is steadier.
fn system_load(d: &Dictionary) -> Option<f64> { telemetry(d, "SystemLoad") }

fn telemetry(d: &Dictionary, name: &str) -> Option<f64> {
    let mw = d.get("PowerTelemetryData")?.as_dictionary()?.get(name)?.as_unsigned_integer()?;
    (1..=50_000).contains(&mw).then(|| mw as f64 / 1000.0)
}

async fn registry(relay: &mut DiagnosticsRelayClient, class: &str) -> Option<Dictionary> {
    timeout(Duration::from_secs(4), relay.ioregistry(None, None, Some(class))).await
        .ok().and_then(|r| r.ok()).flatten()
}

// The gauge changes about every 20 s. Right after a change, look only now and then,
// which still notices a charger. Near the next change, look every second.
fn due(since_change: u64, since_query: u64) -> bool { since_change >= 15 || since_query >= 5 }

async fn battery(state: &Shared, relay: Option<DiagnosticsRelayClient>) {
    let Some(mut relay) = relay else {
        update(state, |s| s.power = -1);
        return;
    };
    let classes = ["IOPMPowerSource", "AppleSmartBattery"];
    let mut class = 0;
    let mut start = start_weights();
    let mut live = Live::new(start);
    let mut heat = None;
    let mut chip = Heat::default();
    let mut last = Instant::now();
    let mut turn = 0u32;
    let mut watts = f64::NAN;
    let mut external = false;
    let mut changed = Instant::now() - Duration::from_secs(15);
    let mut asked = changed;
    loop {
        if start_weights() != start {
            start = start_weights();
            live = Live::new(start);
        }
        {
            let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
            let load = features(&s.sample);
            s.calibration.second(load);
        }
        if !due(changed.elapsed().as_secs(), asked.elapsed().as_secs()) {
            update(state, |s| {
                let load = features(s);
                s.live_w = if external { f64::NAN } else { live.step(load, watts).unwrap_or(f64::NAN) };
                details(s, load, &start, &mut chip, last.elapsed().as_secs_f64());
                last = Instant::now();
            });
            sleep(Duration::from_secs(1)).await;
            continue;
        }
        asked = Instant::now();
        let info = registry(&mut relay, classes[class]).await;
        let Some((d, (v, i))) = info.and_then(|d| power_reading(&d).map(|r| (d, r))) else {
            if class == 0 {
                class = 1;
                continue;
            }
            update(state, |s| {
                s.clear_power();
                s.power = -1;
            });
            return;
        };
        // Some models keep the temperature in the pack entry. It changes slowly.
        if let Some(c) = battery_celsius(&d) {
            heat = Some(c);
        } else if turn % 10 == 0 {
            heat = registry(&mut relay, "AppleSmartBatteryPack").await
                .and_then(|d| battery_celsius(&d));
        }
        turn = turn.wrapping_add(1);
        external = flag(&d, "ExternalConnected") || flag(&d, "IsCharging");
        let system = system_load(&d);
        if external { live = Live::new(start); }
        let mut fresh = false;
        update(state, |s| {
            // The gauge refreshes about every 20 s. Count real changes only.
            if (v, i) != (s.volts, s.amps) {
                s.readings += 1;
                fresh = true;
                changed = Instant::now();
            }
            s.battery_c = heat.unwrap_or(f64::NAN);
            s.volts = v;
            s.amps = i;
            s.watts = (v * i).abs();
            s.system_w = system.unwrap_or(f64::NAN);
            s.input_w = if external { telemetry(&d, "SystemPowerIn").unwrap_or(f64::NAN) } else { f64::NAN };
            s.power = if external { 3 } else { 1 };
            // On a charger the battery current says nothing about the phone's use.
            let load = features(s);
            watts = system.unwrap_or(s.watts);
            s.live_w = if external { f64::NAN } else {
                live.step(load, watts).unwrap_or(f64::NAN)
            };
            s.live_error = live.error();
            details(s, load, &start, &mut chip, last.elapsed().as_secs_f64());
            last = Instant::now();
        });
        if fresh && !external {
            state.lock().unwrap_or_else(|e| e.into_inner()).calibration.reading(watts);
        }
        sleep(Duration::from_secs(1)).await;
    }
}

async fn monitor(state: &Shared, adapter: &mut AdapterHandle, rsd: &mut RsdHandshake, port: u16,
                 archive: Vec<u8>, scale: f64) -> Result<()> {
    loop {
        // The game's own frames need no screen events. Leave that stream closed.
        if crate::game_live(state) {
            sleep(Duration::from_millis(500)).await;
            continue;
        }
        // After a fault, use averages for a while and then try single frames again.
        let mut again = Instant::now();
        let mut warning = 0;
        if crate::single_frames() {
            let stream = limit(501, async { adapter.connect(port).await.map_err(|_| 502) }).await?;
            if let Err(code) = dtx::trace(stream, state, archive.clone(), scale).await {
                warning = code;
                again += Duration::from_secs(30);
            }
        }
        if crate::game_live(state) { continue; }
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
            RemoteServerClient::connect_rsd(adapter, rsd).await.map_err(|_| 502)
        }).await?;
        let mut graphics = timeout(Duration::from_secs(8), GraphicsClient::new(&mut client))
            .await.map_err(|_| 501)?.map_err(|_| 503)?;
        limit(501, async { graphics.start_sampling(0.25).await.map_err(|_| 504) }).await?;
        while (!crate::single_frames() || Instant::now() < again) && !crate::game_live(state) {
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
    }
}

pub async fn run(state: &Shared, mut record: RpPairingFile, addr: SocketAddr,
                 archive: Vec<u8>, scale: f64) -> Result<()> {
    update(state, |s| s.stage = 2);
    let raw = tcp(addr, state).await?;
    update(state, |s| s.stage = 3);
    let mut client = limit(300, verify(raw, &mut record)).await?;
    drop(record);
    update(state, |s| s.stage = 4);
    let (mut adapter, port) = limit(400, tunnel(&mut client, addr)).await?;
    update(state, |s| s.stage = 5);
    let mut rsd = limit(410, async {
        let stream = adapter.connect(port).await.map_err(|_| 411)?;
        RsdHandshake::new(stream).await.map_err(|_| 412)
    }).await?;
    let dvt_port = rsd.services.get("com.apple.instruments.dtservicehub").ok_or(413)?.port;
    let pulse = optional::<HeartbeatClient>(&mut adapter, &mut rsd).await;
    let relay = optional::<DiagnosticsRelayClient>(&mut adapter, &mut rsd).await;
    let gauges = timeout(Duration::from_secs(5), adapter.connect(dvt_port)).await.ok().and_then(|r| r.ok());
    let control = timeout(Duration::from_secs(5), adapter.connect(dvt_port)).await.ok().and_then(|r| r.ok());
    let installed = optional::<InstallationProxyClient>(&mut adapter, &mut rsd).await;
    let home = optional::<SpringBoardServicesClient>(&mut adapter, &mut rsd).await;
    update(state, |s| s.stage = 6);
    let monitoring = monitor(state, &mut adapter, &mut rsd, dvt_port, archive, scale);
    let side = async { tokio::join!(battery(state, relay), heartbeat(pulse), load::follow(gauges, state),
        apps::list(installed, state), apps::launcher(control, state), apps::icons(home, state)) };
    tokio::pin!(monitoring);
    tokio::select! {
        result = &mut monitoring => result,
        _ = side => monitoring.await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::Value;

    #[test]
    fn tcp_failure_preserves_kind_address_and_os_error() {
        let state = Shared::default();
        let addr = "[::1]:49152".parse().unwrap();
        let denied = io::Error::from_raw_os_error(1); // EPERM on Darwin
        assert_eq!(tcp_failure(addr, &state, denied), 201);
        {
            let s = state.lock().unwrap();
            assert_eq!(s.sample.detail, 1);
            assert_eq!(s.tcp_error.as_deref(), Some("[::1]:49152 | std::io::ErrorKind::PermissionDenied"));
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
        let addr = "127.0.0.1:49152".parse().unwrap();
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
    fn battery_temperature() {
        let mut d = Dictionary::new();
        assert_eq!(battery_celsius(&d), None);
        let mut inner = Dictionary::new();
        inner.insert("Temperature".into(), Value::from(3125i64));
        d.insert("BatteryData".into(), Value::Dictionary(inner));
        assert_eq!(battery_celsius(&d), Some(31.25));
        d.insert("Temperature".into(), Value::from(4450i64));
        assert_eq!(battery_celsius(&d), Some(44.5));
    }

    #[test]
    fn registry_queries_are_spread() {
        let mut last = 0;
        let asked: Vec<u64> = (1..=20).filter(|&t| {
            let ask = due(t, t - last);
            if ask { last = t; }
            ask
        }).collect();
        assert_eq!(asked, [5, 10, 15, 16, 17, 18, 19, 20]);
    }

    #[test]
    fn system_load_and_charger() {
        let mut d = Dictionary::new();
        assert_eq!(system_load(&d), None);
        assert!(!flag(&d, "ExternalConnected"));
        let mut inner = Dictionary::new();
        inner.insert("SystemLoad".into(), Value::from(5230u64));
        inner.insert("SystemPowerIn".into(), Value::from(18400u64));
        d.insert("PowerTelemetryData".into(), Value::Dictionary(inner));
        d.insert("ExternalConnected".into(), Value::from(true));
        assert_eq!(system_load(&d), Some(5.23));
        assert_eq!(telemetry(&d, "SystemPowerIn"), Some(18.4));
        assert_eq!(telemetry(&d, "Other"), None);
        assert!(flag(&d, "ExternalConnected"));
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
