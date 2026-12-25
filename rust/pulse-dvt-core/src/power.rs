//! Live estimate of the phone's power between two slow gauge readings.
//! An estimate from load, corrected by every reading. It is not a power sensor.
use crate::PulseSnapshot;
use std::{collections::VecDeque, sync::Mutex, time::Instant};

const N: usize = 5;
pub type Row = [f64; N];

// A19 Pro (iPhone18,1) clock and voltage states in MHz and mV.
const E: [(f64, f64); 7] = [(816., 615.), (1116., 640.), (1404., 660.), (1704., 675.),
    (2112., 720.), (2424., 790.), (2592., 840.)];
const P: [(f64, f64); 17] = [(852., 585.), (1308., 610.), (1608., 640.), (1932., 665.),
    (2220., 695.), (2508., 715.), (2820., 760.), (3072., 785.), (3300., 815.), (3516., 860.),
    (3720., 885.), (3876., 915.), (3996., 935.), (4104., 960.), (4164., 995.), (4212., 995.),
    (4260., 995.)];
const G: [(f64, f64); 13] = [(338., 580.), (486., 610.), (636., 645.), (796., 680.), (888., 700.),
    (988., 725.), (1084., 750.), (1182., 795.), (1278., 820.), (1374., 860.), (1470., 905.),
    (1542., 950.), (1620., 995.)];

// Watts for: everything else, four E cores, two P cores, GPU, tiler. Published full-load
// figures (0.92 W per E core, about 12 W for all cores or a GPU test) scaled by 0.4,
// which fits recorded games. Only a starting point: readings correct it.
const START: Row = [0.6, 1.48, 3.12, 4.0, 0.4];
const DOUBT: Row = [0.1, 2.0, 2.0, 2.0, 2.0];
const WINDOW: usize = 5;

// Watts measured on this phone: everything else, all cores and the GPU at full load.
static MEASURED: Mutex<Option<[f64; 3]>> = Mutex::new(None);

pub fn set_measured(watts: Option<[f64; 3]>) {
    *MEASURED.lock().unwrap_or_else(|e| e.into_inner()) = watts.filter(plausible);
}

fn plausible(w: &[f64; 3]) -> bool {
    (0.2..=6.0).contains(&w[0]) && (0.5..=25.0).contains(&w[1]) && (0.5..=25.0).contains(&w[2])
}

fn weights(measured: Option<[f64; 3]>) -> Row {
    let Some([base, cpu, gpu]) = measured else { return START };
    let (c, g) = (cpu / (START[1] + START[2]), gpu / START[3]);
    [base, c * START[1], c * START[2], g * START[3], g * START[4]]
}

pub fn start_weights() -> Row { weights(*MEASURED.lock().unwrap_or_else(|e| e.into_inner())) }

/// Gauge readings under a steady load: step 1 idle, 2 CPU, 3 GPU.
#[derive(Default)]
pub struct Calibration {
    step: i32,
    began: Option<Instant>,
    window: VecDeque<Row>,
    points: Vec<(i32, Row, f64)>,
}

impl Calibration {
    pub fn begin(&mut self, step: i32) {
        if step == 1 { self.points.clear(); }
        self.step = step;
        self.began = Some(Instant::now());
        self.window.clear();
    }

    pub fn second(&mut self, load: Option<Row>) {
        if self.step == 0 { return; }
        let Some(load) = load else { return self.window.clear() };
        self.window.push_back(load);
        if self.window.len() > 20 { self.window.pop_front(); }
    }

    pub fn reading(&mut self, watts: f64) {
        // A reading may describe the 20 s before it. Skip those that reach into the last step.
        let settled = self.began.is_some_and(|t| t.elapsed().as_secs() >= 35);
        if self.step == 0 || !settled || self.window.len() < 12 || !watts.is_finite() { return; }
        let count = self.window.len() as f64;
        let mean = std::array::from_fn(|i| self.window.iter().map(|r| r[i]).sum::<f64>() / count);
        self.points.push((self.step, mean, watts));
    }

    pub fn count(&self) -> i32 { self.points.iter().filter(|p| p.0 == self.step).count() as i32 }

    /// Least squares for the three watts. Every step also carries a little of the other loads.
    pub fn solve(&self) -> Option<[f64; 3]> {
        if (1..=3).any(|step| self.points.iter().filter(|p| p.0 == step).count() < 2) { return None; }
        let mut m = [[0.0; 4]; 3];
        for (_, x, w) in &self.points {
            let row = [1.0, (START[1] * x[1] + START[2] * x[2]) / (START[1] + START[2]),
                       x[3] + START[4] / START[3] * x[4], *w];
            for i in 0..3 { for j in 0..4 { m[i][j] += row[i] * row[j]; } }
        }
        for i in 0..3 {
            let pivot = (i..3).max_by(|&a, &b| m[a][i].abs().total_cmp(&m[b][i].abs()))?;
            m.swap(i, pivot);
            if m[i][i].abs() < 1e-6 { return None; }
            for j in 0..3 {
                if j == i { continue; }
                let f = m[j][i] / m[i][i];
                for k in 0..4 { m[j][k] -= f * m[i][k]; }
            }
        }
        let watts = std::array::from_fn(|i| m[i][3] / m[i][i]);
        plausible(&watts).then_some(watts)
    }
}

// Dynamic power follows f * V^2. The clock itself is not visible, so assume it from the load.
fn state(table: &[(f64, f64)], load: f64) -> (f64, f64) {
    let (low, high) = (table[0], table[table.len() - 1]);
    let target = low.0 + (high.0 - low.0) * load.powf(0.65);
    table.iter().copied().min_by(|a, b| (a.0 - target).abs().total_cmp(&(b.0 - target).abs()))
        .unwrap_or(high)
}

fn scale(table: &[(f64, f64)], load: f64) -> f64 {
    let (now, high) = (state(table, load), table[table.len() - 1]);
    now.0 * now.1 * now.1 / (high.0 * high.1 * high.1)
}

fn peak(c: &[f64]) -> f64 { c.iter().copied().fold(0.0, f64::max) }

pub fn features(s: &PulseSnapshot) -> Option<Row> {
    // The core order and the tables describe the six cores of A19 Pro only.
    if s.cores != 6 { return None; }
    let c = [s.core0, s.core1, s.core2, s.core3, s.core4, s.core5].map(|v| v / 100.0);
    let (gpu, tiler) = (s.gpu / 100.0, s.tiler / 100.0);
    if c.iter().chain([&gpu, &tiler]).any(|v| !(0.0..=1.0).contains(v)) { return None; }
    Some([
        1.0,
        c[..4].iter().sum::<f64>() / 4.0 * scale(&E, peak(&c[..4])),
        c[4..].iter().sum::<f64>() / 2.0 * scale(&P, peak(&c[4..])),
        gpu * scale(&G, gpu),
        tiler,
    ])
}

// Temperature above the battery, from the PC version. Uncalibrated: a slow part shared by the
// whole chip and a fast local part, 2 degrees per watt each.
#[derive(Default)]
pub struct Heat { shared: f64, cpu: f64, gpu: f64 }

impl Heat {
    fn step(&mut self, cpu: f64, gpu: f64, seconds: f64) {
        let toward = |now: &mut f64, goal: f64, time: f64| *now += (goal - *now) * -(-seconds / time).exp_m1();
        toward(&mut self.shared, 2.0 * (cpu + gpu), 35.0);
        toward(&mut self.cpu, 2.0 * cpu, 5.0);
        toward(&mut self.gpu, 2.0 * gpu, 5.0);
    }
}

/// Fill the estimated clocks, component watts and temperatures. None of them has a sensor.
pub fn details(s: &mut PulseSnapshot, load: Option<Row>, start: &Row, heat: &mut Heat, seconds: f64) {
    let Some(x) = load else {
        *heat = Heat::default();
        s.clear_details();
        return;
    };
    let c = [s.core0, s.core1, s.core2, s.core3, s.core4, s.core5].map(|v| v / 100.0);
    s.e_mhz = state(&E, peak(&c[..4])).0;
    s.p_mhz = state(&P, peak(&c[4..])).0;
    s.gpu_mhz = state(&G, s.gpu / 100.0).0;
    // Split by the full-load figures. Learned weights fit the total, not each part.
    let mut parts = [start[1] * x[1], start[2] * x[2], start[3] * x[3] + start[4] * x[4]];
    let sum: f64 = parts.iter().sum();
    if s.live_w.is_finite() && sum > 0.0 {
        // Far more than the load explains comes from elsewhere, such as the screen or the radio.
        let share = (s.live_w / (start[0] + sum)).min(1.5);
        parts = parts.map(|w| w * share);
        [s.e_w, s.p_w, s.gpu_w] = parts;
    } else {
        [s.e_w, s.p_w, s.gpu_w] = [f64::NAN; 3];
    }
    heat.step(parts[0] + parts[1], parts[2], seconds.clamp(0.0, 5.0));
    s.cpu_c = s.battery_c + heat.shared + heat.cpu;
    s.gpu_c = s.battery_c + heat.shared + heat.gpu;
}

fn dot(a: &Row, b: &Row) -> f64 { a.iter().zip(b).map(|(a, b)| a * b).sum() }

pub struct Live {
    weights: Row,
    doubt: [Row; N],
    window: VecDeque<Row>,
    seen: Option<Row>,
    offset: f64,
    reading: Option<f64>,
    errors: VecDeque<f64>,
}

impl Live {
    pub fn new(start: Row) -> Self {
        let mut doubt = [[0.0; N]; N];
        for i in 0..N { doubt[i][i] = DOUBT[i]; }
        Self { weights: start, doubt, window: VecDeque::new(), seen: None, offset: 0.0,
               reading: None, errors: VecDeque::new() }
    }

    fn predict(&self, x: &Row) -> Option<f64> {
        let distance: f64 = x.iter().zip(&self.seen?).map(|(a, b)| (a - b).abs()).sum();
        Some((dot(x, &self.weights) + self.offset * (-distance).exp()).max(0.0))
    }

    // Recursive least squares, one step per gauge reading.
    fn learn(&mut self, x: &Row, watts: f64) {
        if self.window.len() >= 3 {
            let p: Row = std::array::from_fn(|i| dot(&self.doubt[i], x));
            let d = 1.0 + dot(x, &p);
            let miss = (watts - dot(x, &self.weights)).clamp(-4.0, 4.0);
            for i in 0..N {
                self.weights[i] = (self.weights[i] + p[i] / d * miss).clamp(0.0, 12.0);
                for j in 0..N { self.doubt[i][j] -= p[i] * p[j] / d; }
            }
        }
        let rest = watts - dot(x, &self.weights);
        self.offset = if self.seen.is_none() { rest } else { 0.5 * self.offset + 0.5 * rest };
        self.seen = Some(*x);
        self.reading = Some(watts);
    }

    /// Call once per second with the latest load and the latest gauge reading.
    pub fn step(&mut self, now: Option<Row>, watts: f64) -> Option<f64> {
        let Some(now) = now else {
            self.window.clear();
            return None;
        };
        self.window.push_back(now);
        if self.window.len() > WINDOW { self.window.pop_front(); }
        let count = self.window.len() as f64;
        let x: Row = std::array::from_fn(|i| self.window.iter().map(|r| r[i]).sum::<f64>() / count);
        if self.reading != Some(watts) || self.seen.is_none() {
            // Score the estimate before the new reading can influence it.
            if let Some(guess) = self.predict(&x) {
                self.errors.push_back((guess - watts).abs());
                if self.errors.len() > 8 { self.errors.pop_front(); }
            }
            self.learn(&x, watts);
        }
        self.predict(&x)
    }

    /// Mean distance to the last readings, once there are three.
    pub fn error(&self) -> f64 {
        if self.errors.len() < 3 { return f64::NAN; }
        self.errors.iter().sum::<f64>() / self.errors.len() as f64
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(cores: [f64; 6], gpu: f64, tiler: f64) -> PulseSnapshot {
        let mut s = PulseSnapshot { cores: 6, gpu, tiler, ..PulseSnapshot::default() };
        s.set_cores(&cores);
        s
    }

    // Reference values come from the Python version that was scored on real recordings.
    #[test]
    fn matches_reference() {
        let mut live = Live::new(START);
        let mut out = vec![];
        for t in 0..60 {
            let time = t as f64;
            let a = 30.0 + 20.0 * (time * 0.3).sin();
            let watts = if t < 20 { 5.0 } else if t < 40 { 6.5 } else { 5.8 };
            let s = sample([a, a, a * 0.8, a * 0.6, a + 20.0, a * 0.5],
                           60.0 + 30.0 * (time * 0.1).sin(), 40.0);
            out.push(live.step(features(&s), watts).unwrap());
        }
        for (i, expected) in [(0, 5.0), (10, 5.640353841), (19, 5.381968632), (20, 7.22064151),
                              (35, 3.980305725), (40, 5.243893364), (59, 5.238416817)] {
            assert!((out[i] - expected).abs() < 1e-6, "{i}: {} != {expected}", out[i]);
        }
        // Only two readings arrived after the first one.
        assert!(live.error().is_nan());
        assert!((live.errors.iter().sum::<f64>() / 2.0 - 1.883819347).abs() < 1e-6);
    }

    #[test]
    fn follows_load_between_readings() {
        let idle = features(&sample([5.0; 6], 5.0, 2.0));
        let busy = features(&sample([80.0; 6], 95.0, 50.0));
        let mut live = Live::new(START);
        for _ in 0..10 { live.step(idle, 1.2); }
        let before = live.step(idle, 1.2).unwrap();
        assert!((before - 1.2).abs() < 0.05);
        let mut after = 0.0;
        for _ in 0..6 { after = live.step(busy, 1.2).unwrap(); }
        assert!(after > before + 2.0);
    }

    #[test]
    fn details_share_the_live_total() {
        let near = |a: f64, b: f64| assert!((a - b).abs() < 1e-9, "{a} != {b}");
        let mut s = sample([50.0, 50.0, 50.0, 50.0, 100.0, 20.0], 100.0, 50.0);
        s.live_w = 6.6;
        s.battery_c = 30.0;
        let mut heat = Heat::default();
        let load = features(&s);
        let x = load.unwrap();
        let sum = dot(&x, &START) - START[0];
        s.live_w = 100.0;
        details(&mut s, load, &START, &mut heat, 1.0);
        near(s.e_w + s.p_w + s.gpu_w, 1.5 * sum);
        s.live_w = 1.1 * (START[0] + sum);
        heat = Heat::default();
        for _ in 0..600 { details(&mut s, load, &START, &mut heat, 1.0); }
        near(s.e_w + s.p_w + s.gpu_w, 1.1 * sum);
        let shared = 2.0 * 1.1 * sum;
        assert_eq!((s.p_mhz, s.gpu_mhz), (4260.0, 1620.0));
        assert!((s.cpu_c - (30.0 + shared + 2.0 * (s.e_w + s.p_w))).abs() < 1e-6);
        assert!((s.gpu_c - (30.0 + shared + 2.0 * s.gpu_w)).abs() < 1e-6);
        s.live_w = f64::NAN;
        details(&mut s, load, &START, &mut heat, 1.0);
        assert!(s.gpu_w.is_nan() && s.cpu_c.is_finite());
        details(&mut s, None, &START, &mut heat, 1.0);
        assert!(s.cpu_c.is_nan() && s.e_mhz.is_nan());
    }

    #[test]
    fn calibration_finds_each_part() {
        let truth = [1.8, 9.0, 7.5];
        let mut c = Calibration::default();
        assert!(c.solve().is_none());
        for (step, load) in [(1, sample([6.0; 6], 4.0, 2.0)), (2, sample([98.0; 6], 5.0, 2.0)),
                             (3, sample([12.0; 6], 97.0, 1.0))] {
            let x = features(&load).unwrap();
            for _ in 0..3 { c.points.push((step, x, dot(&x, &weights(Some(truth))))); }
        }
        let found = c.solve().unwrap();
        for i in 0..3 { assert!((found[i] - truth[i]).abs() < 1e-6, "{found:?}"); }
        // Nothing is accepted before the load has settled.
        c.begin(1);
        for _ in 0..20 { c.second(features(&sample([6.0; 6], 4.0, 2.0))); }
        c.reading(2.0);
        assert_eq!((c.count(), c.points.len()), (0, 0));
        assert!(!plausible(&[1.0, -3.0, 5.0]));
        assert_eq!(weights(None), START);
    }

    #[test]
    fn needs_complete_six_core_load() {
        assert!(features(&PulseSnapshot::default()).is_none());
        let mut s = sample([10.0; 6], 10.0, 10.0);
        assert!(features(&s).is_some());
        s.core3 = f64::NAN;
        assert!(features(&s).is_none());
        s = sample([10.0; 6], 10.0, 10.0);
        s.cores = 8;
        assert!(features(&s).is_none());
        assert!(Live::new(START).step(None, 5.0).is_none());
    }
}
