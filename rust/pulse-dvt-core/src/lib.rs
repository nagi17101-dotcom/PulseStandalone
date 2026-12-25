mod apps;
mod dtx;
mod game;
mod load;
mod metrics;
mod pairing;
mod power;
mod transport;

use idevice::remote_pairing::RpPairingFile;
use std::{
    collections::VecDeque,
    ffi::{CStr, c_char},
    net::SocketAddr,
    sync::{Arc, Mutex, atomic::{AtomicBool, Ordering}},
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
    battery_c: f64,
    cpu: f64,
    app_cpu: f64,
    app_ram: f64,
    gpu: f64,
    renderer: f64,
    tiler: f64,
    live_w: f64,
    live_error: f64,
    system_w: f64,
    input_w: f64,
    e_mhz: f64,
    p_mhz: f64,
    gpu_mhz: f64,
    e_w: f64,
    p_w: f64,
    gpu_w: f64,
    cpu_c: f64,
    gpu_c: f64,
    own_cpu: f64,
    core0: f64,
    core1: f64,
    core2: f64,
    core3: f64,
    core4: f64,
    core5: f64,
    core6: f64,
    core7: f64,
    sequence: u64,
    ticks: u64,
    readings: u64,
    stage: i32,
    error: i32,
    detail: i32,
    source: i32,
    power: i32,
    warning: i32,
    load: i32,
    cores: i32,
}

impl Default for PulseSnapshot {
    fn default() -> Self {
        Self {
            fps: f64::NAN, low1: f64::NAN, low5: f64::NAN, jitter: f64::NAN,
            frame_ms: f64::NAN, watts: f64::NAN, amps: f64::NAN, volts: f64::NAN,
            battery_c: f64::NAN, cpu: f64::NAN, app_cpu: f64::NAN, app_ram: f64::NAN,
            gpu: f64::NAN, renderer: f64::NAN, tiler: f64::NAN,
            live_w: f64::NAN, live_error: f64::NAN, system_w: f64::NAN, input_w: f64::NAN,
            e_mhz: f64::NAN, p_mhz: f64::NAN, gpu_mhz: f64::NAN, e_w: f64::NAN,
            p_w: f64::NAN, gpu_w: f64::NAN, cpu_c: f64::NAN, gpu_c: f64::NAN,
            own_cpu: f64::NAN,
            core0: f64::NAN, core1: f64::NAN, core2: f64::NAN, core3: f64::NAN,
            core4: f64::NAN, core5: f64::NAN, core6: f64::NAN, core7: f64::NAN,
            ticks: 0, readings: 0, load: 0, cores: 0,
            sequence: 0, stage: 0, error: 0, detail: 0, source: 0, power: 0, warning: 0,
        }
    }
}

pub const CORES: usize = 8;

impl PulseSnapshot {
    fn set_cores(&mut self, loads: &[f64]) {
        let slots = [&mut self.core0, &mut self.core1, &mut self.core2, &mut self.core3,
                     &mut self.core4, &mut self.core5, &mut self.core6, &mut self.core7];
        for (i, slot) in slots.into_iter().enumerate() {
            *slot = loads.get(i).copied().unwrap_or(f64::NAN);
        }
    }

    fn clear_details(&mut self) {
        for slot in [&mut self.e_mhz, &mut self.p_mhz, &mut self.gpu_mhz, &mut self.e_w,
                     &mut self.p_w, &mut self.gpu_w, &mut self.cpu_c, &mut self.gpu_c] { *slot = f64::NAN; }
    }

    fn clear_power(&mut self) {
        self.clear_details();
        for slot in [&mut self.watts, &mut self.amps, &mut self.volts, &mut self.battery_c,
                     &mut self.live_w, &mut self.live_error, &mut self.system_w,
                     &mut self.input_w] { *slot = f64::NAN; }
    }

    fn clear_load(&mut self) {
        self.set_cores(&[]);
        self.cores = 0;
        for slot in [&mut self.cpu, &mut self.app_cpu, &mut self.app_ram, &mut self.gpu,
                     &mut self.renderer, &mut self.tiler, &mut self.own_cpu] { *slot = f64::NAN; }
    }
}

#[derive(Default)]
struct State {
    sample: PulseSnapshot,
    app: Option<String>,
    updated: Option<Instant>,
    frames: VecDeque<f64>,
    tcp_error: Option<String>,
    apps: Option<String>,
    // Bundles that still need an icon, and icons that wait for the app.
    wanted: VecDeque<String>,
    icons: VecDeque<(String, Vec<u8>)>,
    request: Option<(String, i32)>,
    // 0 none, 1 waiting, 2 started, -1 failed.
    launch: i32,
    // See pulse_game_status.
    game: i32,
    game_at: Option<Instant>,
    calibration: power::Calibration,
}
type Shared = Arc<Mutex<State>>;
type Result<T> = std::result::Result<T, i32>;

fn update(state: &Shared, f: impl FnOnce(&mut PulseSnapshot)) {
    let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
    let seq = s.sample.sequence;
    f(&mut s.sample);
    if seq != s.sample.sequence { s.updated = Some(Instant::now()); }
}

// Single frame times wait here until the app collects them for a recording.
fn hand_over(state: &Shared, fresh: &mut Vec<f64>) {
    let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
    s.frames.extend(fresh.drain(..));
    let excess = s.frames.len().saturating_sub(4096);
    s.frames.drain(..excess);
}

static SINGLE: AtomicBool = AtomicBool::new(true);
fn single_frames() -> bool { SINGLE.load(Ordering::Relaxed) }

// The opened game reported its frames within the last seconds.
fn game_live(state: &Shared) -> bool {
    let s = state.lock().unwrap_or_else(|e| e.into_inner());
    single_frames() && s.game_at.is_some_and(|t| t.elapsed().as_secs() < 5)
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
                s.clear_power();
                s.clear_load();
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
unsafe fn copy_text(buffer: *mut c_char, capacity: usize, pick: impl Fn(&State) -> Option<&str>) {
    if buffer.is_null() || capacity == 0 { return; }
    unsafe { *buffer = 0; }
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return };
    let state = session.state.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(text) = pick(&state) {
        let mut n = text.len().min(capacity - 1);
        while !text.is_char_boundary(n) { n -= 1; }
        unsafe {
            std::ptr::copy_nonoverlapping(text.as_ptr(), buffer.cast::<u8>(), n);
            *buffer.add(n) = 0;
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_tcp_error(buffer: *mut c_char, capacity: usize) {
    unsafe { copy_text(buffer, capacity, |s| s.tcp_error.as_deref()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_app_name(buffer: *mut c_char, capacity: usize) {
    unsafe { copy_text(buffer, capacity, |s| s.app.as_deref()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_apps(buffer: *mut c_char, capacity: usize) {
    unsafe { copy_text(buffer, capacity, |s| s.apps.as_deref()) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_want_icons(bundles: *const c_char) {
    let Ok(bundles) = (unsafe { string(bundles) }) else { return };
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return };
    let mut state = session.state.lock().unwrap_or_else(|e| e.into_inner());
    state.wanted = bundles.lines().filter(|l| !l.is_empty()).map(str::to_owned).collect();
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_icon(name: *mut c_char, length: usize, buffer: *mut u8, capacity: usize) -> usize {
    if name.is_null() || buffer.is_null() { return 0; }
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return 0 };
    let mut state = session.state.lock().unwrap_or_else(|e| e.into_inner());
    while let Some((bundle, png)) = state.icons.pop_front() {
        if png.len() > capacity || bundle.len() >= length { continue; }
        unsafe {
            std::ptr::copy_nonoverlapping(bundle.as_ptr(), name.cast(), bundle.len());
            *name.add(bundle.len()) = 0;
            std::ptr::copy_nonoverlapping(png.as_ptr(), buffer, png.len());
        }
        return png.len();
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_launch(bundle: *const c_char, mode: i32) {
    let Ok(bundle) = (unsafe { string(bundle) }) else { return };
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return };
    let mut state = session.state.lock().unwrap_or_else(|e| e.into_inner());
    state.request = Some((bundle, mode));
    state.launch = 1;
    state.game = (mode > 0) as i32;
    state.game_at = None;
}

#[unsafe(no_mangle)]
pub extern "C" fn pulse_launch_status() -> i32 {
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    guard.as_ref().map_or(0, |s| s.state.lock().unwrap_or_else(|e| e.into_inner()).launch)
}

#[unsafe(no_mangle)]
pub extern "C" fn pulse_game_status() -> i32 {
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    guard.as_ref().map_or(0, |s| s.state.lock().unwrap_or_else(|e| e.into_inner()).game)
}

#[unsafe(no_mangle)]
pub extern "C" fn pulse_calibrate(step: i32) {
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return };
    session.state.lock().unwrap_or_else(|e| e.into_inner()).calibration.begin(step);
}

#[unsafe(no_mangle)]
pub extern "C" fn pulse_calibration_count() -> i32 {
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    guard.as_ref().map_or(0, |s| s.state.lock().unwrap_or_else(|e| e.into_inner()).calibration.count())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_calibration(watts: *mut f64) -> i32 {
    if watts.is_null() { return 0; }
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let found = guard.as_ref()
        .and_then(|s| s.state.lock().unwrap_or_else(|e| e.into_inner()).calibration.solve());
    let Some(found) = found else { return 0 };
    unsafe { std::ptr::copy_nonoverlapping(found.as_ptr(), watts, 3) };
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_set_powers(watts: *const f64) {
    power::set_measured(if watts.is_null() { None } else { Some(unsafe { *watts.cast::<[f64; 3]>() }) });
}

#[unsafe(no_mangle)]
pub extern "C" fn pulse_single_frames(enabled: bool) { SINGLE.store(enabled, Ordering::Relaxed); }

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pulse_frames(buffer: *mut f64, capacity: usize) -> usize {
    if buffer.is_null() { return 0; }
    let guard = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session) = guard.as_ref() else { return 0 };
    let mut state = session.state.lock().unwrap_or_else(|e| e.into_inner());
    let n = state.frames.len().min(capacity);
    for (i, ms) in state.frames.drain(..n).enumerate() {
        unsafe { *buffer.add(i) = ms; }
    }
    n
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
    fn waiting_frames_stay_bounded() {
        let state = super::Shared::default();
        let mut fresh: Vec<f64> = (0..5000).map(f64::from).collect();
        super::hand_over(&state, &mut fresh);
        let s = state.lock().unwrap();
        assert!(fresh.is_empty());
        assert_eq!((s.frames.len(), s.frames[0]), (4096, 904.0));
    }

    #[test]
    fn abi() {
        assert_eq!(std::mem::size_of::<super::PulseSnapshot>(), 344);
        assert!(super::pulse_snapshot().fps.is_nan());
    }
}
