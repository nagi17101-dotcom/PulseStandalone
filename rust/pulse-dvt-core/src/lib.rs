mod dtx;
mod metrics;
mod pairing;
mod transport;

use idevice::remote_pairing::RpPairingFile;
use std::{
    ffi::{CStr, c_char},
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::Instant,
};
use tokio::sync::oneshot;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct PulseSnapshot {
    fps: f64,
    low1: f64,
    low5: f64,
    jitter: f64,
    frame_ms: f64,
    watts: f64,
    amps: f64,
    volts: f64,
    sequence: u64,
    stage: i32,
    error: i32,
    detail: i32,
    source: i32,
    power: i32,
    warning: i32,
}

impl Default for PulseSnapshot {
    fn default() -> Self {
        Self {
            fps: f64::NAN, low1: f64::NAN, low5: f64::NAN, jitter: f64::NAN,
            frame_ms: f64::NAN, watts: f64::NAN, amps: f64::NAN, volts: f64::NAN,
            sequence: 0, stage: 0, error: 0, detail: 0, source: 0, power: 0, warning: 0,
        }
    }
}

#[derive(Default)]
struct State {
    sample: PulseSnapshot,
    updated: Option<Instant>,
    tcp_error: Option<String>,
}
type Shared = Arc<Mutex<State>>;
type Result<T> = std::result::Result<T, i32>;

fn update(state: &Shared, f: impl FnOnce(&mut PulseSnapshot)) {
    let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
    let seq = s.sample.sequence;
    f(&mut s.sample);
    if seq != s.sample.sequence { s.updated = Some(Instant::now()); }
}

struct Session {
    state: Shared,
    _cancel: oneshot::Sender<()>,
}
static SESSION: Mutex<Option<Session>> = Mutex::new(None);

fn launch(job: Option<(RpPairingFile, SocketAddr, Vec<u8>, f64)>) -> i32 {
    pulse_stop();
    let state = Shared::default();
    let worker = state.clone();
    let (tx, rx) = oneshot::channel();
    let spawned = std::thread::Builder::new().name("pulse".into()).spawn(move || {
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let rt = tokio::runtime::Builder::new_current_thread().enable_all()
                .build().map_err(|_| 900)?;
            rt.block_on(async {
                tokio::select! {
                    _ = rx => Ok(()),
                    result = async {
                        match job {
                            Some((record, addr, archive, scale)) =>
                                transport::run(&worker, record, addr, archive, scale).await,
                            None => metrics::simulate(&worker).await,
                        }
                    } => result,
                }
            })
        })).unwrap_or(Err(901));
        if let Err(code) = outcome {
            update(&worker, |s| {
                s.error = code;
                s.source = 0;
                s.power = 0;
                s.watts = f64::NAN;
                s.amps = f64::NAN;
                s.volts = f64::NAN;
            });
        }
    });
    if spawned.is_err() { return 900; }
    *SESSION.lock().unwrap_or_else(|e| e.into_inner()) = Some(Session { state, _cancel: tx });
    0
}

unsafe fn string(p: *const c_char) -> Result<String> {
    if p.is_null() { return Err(100); }
    unsafe { CStr::from_ptr(p) }.to_str().map(str::to_owned).map_err(|_| 100)
}

fn endpoint(address: &str, port: u16) -> Result<SocketAddr> {
    if port == 0 { return Err(200); }
    let ip = address.trim().parse().map_err(|_| 200)?;
    Ok(SocketAddr::new(ip, port))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_validate(path: *const c_char) -> i32 {
    std::panic::catch_unwind(|| unsafe { string(path) }.and_then(pairing::read)
        .err().unwrap_or(0)).unwrap_or(901)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_start(
    path: *const c_char, address: *const c_char, port: u16,
    archive: *const u8, length: usize, ns_per_tick: f64,
) -> i32 {
    std::panic::catch_unwind(|| {
        let record = match unsafe { string(path) }.and_then(pairing::read) {
            Ok(r) => r, Err(code) => return code,
        };
        let Ok(address) = (unsafe { string(address) }) else { return 200 };
        let Ok(addr) = endpoint(&address, port) else { return 200 };
        if archive.is_null() || !(1..=65536).contains(&length)
            || !ns_per_tick.is_finite() || ns_per_tick <= 0.0 { return 500; }
        let data = unsafe { std::slice::from_raw_parts(archive, length) }.to_vec();
        launch(Some((record, addr, data, ns_per_tick)))
    }).unwrap_or(901)
}

#[unsafe(no_mangle)]
pub extern "C" fn pulse_mock() -> i32 { launch(None) }

#[unsafe(no_mangle)]
pub extern "C" fn pulse_stop() {
    *SESSION.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

// Copy while the session is alive. No pointer into Rust storage escapes the lock.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_tcp_error(buffer: *mut c_char, capacity: usize) {
    if buffer.is_null() || capacity == 0 { return; }
    unsafe { *buffer = 0; }
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return };
    let state = session.state.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(message) = &state.tcp_error {
        let n = message.len().min(capacity - 1);
        unsafe {
            std::ptr::copy_nonoverlapping(message.as_ptr(), buffer.cast::<u8>(), n);
            *buffer.add(n) = 0;
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn pulse_snapshot() -> PulseSnapshot {
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return PulseSnapshot::default() };
    let state = session.state.lock().unwrap_or_else(|e| e.into_inner());
    let mut s = state.sample;
    if s.error != 0 || state.updated.is_some_and(|t| t.elapsed().as_secs() >= 3) {
        s.fps = f64::NAN;
        s.low1 = f64::NAN;
        s.low5 = f64::NAN;
        s.jitter = f64::NAN;
        s.frame_ms = f64::NAN;
    }
    s
}

#[cfg(test)]
mod tests {
    use super::endpoint;

    #[test]
    fn numeric_endpoints_include_loopback_and_tunnels() {
        for host in ["10.7.0.1", "127.0.0.1", "192.168.1.17", "::1", "fd00::1"] {
            let addr = endpoint(&format!(" {host}\n"), 62078).unwrap();
            assert_eq!(addr.ip().to_string(), host);
            assert_eq!(addr.port(), 62078);
        }
        assert_eq!(endpoint("::1", 1).unwrap().to_string(), "[::1]:1");
        assert!(endpoint("127.0.0.1", 65535).is_ok());
    }

    #[test]
    fn invalid_endpoint_is_not_a_tcp_error() {
        for host in ["", "localhost", "127.0.0.1:62078", "256.0.0.1", "::x"] {
            assert_eq!(endpoint(host, 62078), Err(200));
        }
        assert_eq!(endpoint("10.7.0.1", 0), Err(200));
    }

    #[test]
    fn abi() {
        assert_eq!(std::mem::size_of::<super::PulseSnapshot>(), 96);
        assert!(super::pulse_snapshot().fps.is_nan());
    }
}
