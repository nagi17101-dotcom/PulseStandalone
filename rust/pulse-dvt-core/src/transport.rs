use crate::{Result, Shared, dtx, update};
use idevice::{
    IdeviceError, ReadWrite, RsdService,
    diagnostics_relay::DiagnosticsRelayClient,
    dvt::{graphics::GraphicsClient, remote_server::RemoteServerClient},
    heartbeat::HeartbeatClient,
    remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native},
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use plist::Dictionary;
use std::{future::Future, io, net::{IpAddr, SocketAddr}};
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

async fn battery(state: &Shared, relay: Option<DiagnosticsRelayClient>) {
    let Some(mut relay) = relay else {
        update(state, |s| s.power = -1);
        return;
    };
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
    let side = async { tokio::join!(battery(state, relay), heartbeat(pulse)) };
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
