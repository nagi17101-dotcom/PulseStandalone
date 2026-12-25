use super::{PulseSnapshot, Result, Shared, hand_over, power, update};
use std::{collections::VecDeque, time::{Duration, Instant}};

// The panel holds a frame for whole refresh slots. Event times carry about 0.2 ms of
// scheduling noise around them, which would otherwise be counted as jitter.
// 240 Hz slots cover every ProMotion rate, including 80 Hz.
const SLOT: f64 = 1000.0 / 240.0;

pub fn on_screen(ms: f64) -> f64 { (ms / SLOT).round().max(1.0) * SLOT }

#[derive(Default)]
pub struct Frames {
    last: Option<u64>,
    samples: VecDeque<f64>,
    total: f64,
    pub fresh: Vec<f64>,
}

impl Frames {
    pub fn ingest(&mut self, bytes: &[u8], scale: f64) -> bool {
        // Darwin kd_buf64: mach timestamp, five arguments, debugid, cpu, padding.
        if bytes.len() % 64 != 0 { return false; }
        let mut changed = false;
        for entry in bytes.chunks_exact(64) {
            let id = u32::from_le_bytes(entry[48..52].try_into().unwrap());
            if id & !3 != 0x3180_0318 { continue; }
            let tick = u64::from_le_bytes(entry[..8].try_into().unwrap());
            if let Some(last) = self.last {
                if tick <= last { continue; }
                let ms = (tick - last) as f64 * scale / 1_000_000.0;
                if ms < 1.0 { continue; }
                if ms > 3000.0 {
                    self.samples.clear();
                    self.total = 0.0;
                } else {
                    self.push(ms);
                    changed = true;
                }
            }
            self.last = Some(tick);
        }
        changed && !self.samples.is_empty()
    }

    pub fn push(&mut self, ms: f64) {
        self.samples.push_back(ms);
        self.fresh.push(ms);
        self.total += ms;
        while self.total > 10_000.0 && self.samples.len() > 1 {
            self.total -= self.samples.pop_front().unwrap();
        }
    }

    pub fn apply(&self, s: &mut PulseSnapshot) {
        let mut sorted: Vec<_> = self.samples.iter().map(|&ms| on_screen(ms)).collect();
        if sorted.is_empty() { return; }
        let mean = sorted.iter().sum::<f64>() / sorted.len() as f64;
        let mut span = 0.0;
        let mut count = 0;
        for ms in self.samples.iter().rev() {
            span += ms;
            count += 1;
            if span >= 1000.0 { break; }
        }
        s.fps = count as f64 * 1000.0 / span;
        s.frame_ms = *self.samples.back().unwrap();
        // Mean change between neighbours, percent of the mean. Same formula as the report.
        s.jitter = if sorted.len() < 2 { f64::NAN } else {
            100.0 * sorted.windows(2).map(|w| (w[1] - w[0]).abs()).sum::<f64>()
                / (sorted.len() - 1) as f64 / mean
        };
        sorted.sort_unstable_by(|a, b| b.total_cmp(a));
        let low = |pct: usize| {
            if sorted.len() * pct < 100 { return f64::NAN; }
            let n = (sorted.len() * pct).div_ceil(100);
            1000.0 * n as f64 / sorted[..n].iter().sum::<f64>()
        };
        s.low1 = low(1);
        s.low5 = low(5);
        s.sequence += 1;
    }
}

pub async fn simulate(state: &Shared) -> Result<()> {
    let mut frames = Frames::default();
    let start = Instant::now();
    let mut clock = tokio::time::interval(Duration::from_millis(333));
    clock.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut index = 0u64;
    let mut heat = power::Heat::default();
    let mut elapsed: f64 = 0.0;
    loop {
        clock.tick().await;
        let t = start.elapsed().as_secs_f64();
        let until = t * 1000.0 + 1600.0;
        elapsed = elapsed.max(until - 10000.0);
        while elapsed < until {
            index += 1;
            let ms = 9.2 + 0.8 * (index as f64 * 0.06).sin()
                + if index % 97 == 0 { 23.0 } else if index % 23 == 0 { 6.0 } else { 0.0 };
            elapsed += ms;
            frames.push(ms);
        }
        update(state, |s| {
            s.source = 3;
            s.stage = 7;
            s.power = 2;
            s.volts = 3.88 + 0.03 * t.cos();
            s.amps = -1.25 - 0.25 * t.sin();
            s.watts = (s.volts * s.amps).abs();
            s.battery_c = 35.0 + (t * 0.05).sin();
            let wave = |phase: f64| 45.0 + 30.0 * (t * 0.5 + phase).sin();
            let loads: Vec<f64> = (0..6).map(|i| wave(i as f64)).collect();
            s.load = 1;
            s.cores = 6;
            s.cpu = loads.iter().sum::<f64>() / 6.0;
            s.set_cores(&loads);
            s.app_cpu = s.cpu * 0.7;
            s.app_ram = 1450.0;
            s.own_cpu = 1.0;
            s.gpu = wave(1.0);
            s.renderer = s.gpu * 0.95;
            s.tiler = s.gpu * 0.4;
            s.ticks += 1;
            s.live_w = s.watts;
            s.live_error = 0.4;
            s.system_w = 4.9;
            let load = power::features(s);
            power::details(s, load, &power::start_weights(), &mut heat, 0.333);
            s.readings = (t / 20.0) as u64 + 1;
            frames.apply(s);
        });
        hand_over(state, &mut frames.fresh);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn mock_produces_live_snapshot_offline() {
        let state = Shared::default();
        let simulation = simulate(&state);
        tokio::pin!(simulation);
        tokio::select! {
            _ = &mut simulation => panic!("premature end of simulation"),
            _ = tokio::time::sleep(Duration::from_millis(450)) => {}
        }
        let s = state.lock().unwrap().sample;
        assert_eq!((s.source, s.power, s.stage), (3, 2, 7));
        assert!(s.sequence >= 1 && s.fps.is_finite());
        assert!(s.low1 <= s.low5 && s.low5 < s.fps);
        assert!(s.jitter > 0.0 && s.watts > 0.0);
    }

    #[test]
    fn tail_and_window() {
        let mut f = Frames::default();
        let mut s = PulseSnapshot::default();
        for _ in 0..99 { f.push(12.7); }
        f.push(49.8);
        f.apply(&mut s);
        assert!((s.low1 - 20.0).abs() < 1e-8);
        assert!((s.low5 - 50.0).abs() < 1e-8);
        assert!((s.jitter - 100.0 * 37.5 / 99.0 / 12.875).abs() < 1e-8);
        for n in 0..1000 { f.push(if n % 2 == 0 { 16.4 } else { 16.9 }); }
        f.apply(&mut s);
        assert!((s.low1 - 60.0).abs() < 1e-8 && s.jitter.abs() < 1e-8);
    }
    #[test]
    fn kd_records() {
        let mut f = Frames::default();
        let mut bytes = [0u8; 192];
        for (i, record) in bytes.chunks_exact_mut(64).enumerate() {
            record[..8].copy_from_slice(&(i as u64 * 240_000).to_le_bytes());
            record[48..52].copy_from_slice(&0x31800319u32.to_le_bytes());
        }
        assert!(f.ingest(&bytes, 125.0 / 3.0));
        assert_eq!(f.samples.len(), 2);
        assert_eq!(f.total, 20.0);
        assert!(!f.ingest(&bytes[..63], 1.0));
    }
}
