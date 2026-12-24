//! CPU, GPU and per-app load over one Instruments connection.
use crate::{CORES, Result, Shared, dtx, update};
use idevice::{ReadWrite, dvt::{energy_monitor::decode_nka_int_keys, message::AuxValue}};
use plist::{Dictionary, Value};
use std::collections::HashMap;
use tokio::time::{Duration, timeout};

const INFO: u32 = 1;
const SYSMON: u32 = 2;
const GRAPHICS: u32 = 3;
const WANTED: [&str; 3] = ["pid", "cpuUsage", "physFootprint"];
// Another app has to lead for this many samples before the display follows it.
const SWITCH: u32 = 3;

fn number(v: &Value) -> Option<f64> {
    v.as_real().or_else(|| v.as_signed_integer().map(|i| i as f64))
        .or_else(|| v.as_unsigned_integer().map(|u| u as f64)).filter(|n| n.is_finite())
}

fn percent(v: Option<&Value>) -> f64 {
    v.and_then(number).filter(|n| *n >= 0.0).map_or(f64::NAN, |n| n.min(100.0))
}

fn strings(body: &[u8]) -> Result<Vec<Value>> {
    let names = decode_nka_int_keys(body).ok().and_then(Value::into_array).ok_or(521)?;
    Ok(names.into_iter().filter(|v| v.as_string().is_some()).collect())
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Usage { pid: u32, cpu: f64, bytes: f64 }

#[derive(Default)]
struct Load {
    own: u32,
    columns: Vec<String>,
    apps: HashMap<u32, String>,
    current: Option<u32>,
    rival: Option<(u32, u32)>,
    count: usize,
    warm_cpu: bool,
    warm_gpu: bool,
    unknown: bool,
}

impl Load {
    fn processes(&mut self, body: &[u8]) {
        let Some(list) = decode_nka_int_keys(body).ok().and_then(Value::into_array) else { return };
        self.apps = list.iter().filter_map(Value::as_dictionary).filter_map(|d| {
            let pid = d.get("pid").and_then(number)? as u32;
            let app = d.get("isApplication").and_then(Value::as_boolean)?;
            let name = d.get("name").and_then(Value::as_string)?;
            (app && pid != self.own && name != "SpringBoard").then(|| (pid, name.to_owned()))
        }).collect();
    }

    fn usage(&self, all: &Dictionary) -> Vec<Usage> {
        let at = |name: &str| self.columns.iter().position(|c| c == name);
        let (Some(cpu), Some(bytes)) = (at("cpuUsage"), at("physFootprint")) else { return vec![] };
        all.iter().filter_map(|(pid, row)| {
            let row = row.as_array()?;
            Some(Usage {
                pid: pid.parse().ok()?,
                cpu: row.get(cpu).and_then(number).unwrap_or(0.0),
                bytes: row.get(bytes).and_then(number).unwrap_or(f64::NAN),
            })
        }).collect()
    }

    // Follow the busiest app. Ignore short bursts from apps in the background.
    fn choose(&mut self, rows: &[Usage]) -> Option<Usage> {
        self.unknown = rows.iter().any(|r| r.cpu > 5.0 && r.pid != self.own
                                       && !self.apps.contains_key(&r.pid));
        let top = rows.iter().filter(|r| self.apps.contains_key(&r.pid))
            .max_by(|a, b| a.cpu.total_cmp(&b.cpu))?;
        let held = self.current.and_then(|pid| rows.iter()
            .find(|r| r.pid == pid && self.apps.contains_key(&pid)));
        let Some(held) = held else {
            self.current = Some(top.pid);
            self.rival = None;
            return Some(*top);
        };
        if held.pid == top.pid {
            self.rival = None;
            return Some(*held);
        }
        let seen = self.rival.filter(|r| r.0 == top.pid).map_or(1, |r| r.1 + 1);
        self.rival = Some((top.pid, seen));
        if seen < SWITCH { return Some(*held); }
        self.current = Some(top.pid);
        self.rival = None;
        Some(*top)
    }

    fn sysmon(&mut self, body: &[u8], state: &Shared) {
        let rows = match decode_nka_int_keys(body) {
            Ok(Value::Array(rows)) => rows,
            Ok(row @ Value::Dictionary(_)) => vec![row],
            _ => return,
        };
        for row in rows.iter().filter_map(Value::as_dictionary) {
            if let Some(cores) = row.get("PerCPUUsage").and_then(Value::as_array)
                .filter(|c| (1..=CORES).contains(&c.len())) {
                self.count = cores.len();
                // The first sample covers no complete interval.
                if std::mem::replace(&mut self.warm_cpu, true) {
                    let loads: Vec<f64> = cores.iter().map(|c| percent(c.as_dictionary()
                        .and_then(|d| d.get("CPU_TotalLoad")))).collect();
                    update(state, |s| {
                        s.load = 1;
                        s.cores = loads.len() as i32;
                        s.cpu = loads.iter().sum::<f64>() / loads.len() as f64;
                        s.set_cores(&loads);
                        s.ticks += 1;
                    });
                }
            }
            let Some(all) = row.get("Processes").and_then(Value::as_dictionary) else { continue };
            let usage = self.usage(all);
            let app = self.choose(&usage);
            let own = usage.iter().find(|u| u.pid == self.own).map_or(f64::NAN, |u| u.cpu);
            let name = app.and_then(|a| self.apps.get(&a.pid)).cloned();
            let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
            guard.app = name;
            let s = &mut guard.sample;
            s.app_ram = app.map_or(f64::NAN, |a| a.bytes / 1_048_576.0);
            s.own_cpu = if self.count > 0 { (own / self.count as f64).clamp(0.0, 100.0) } else { f64::NAN };
            s.app_cpu = app.filter(|_| self.count > 0)
                .map_or(f64::NAN, |a| (a.cpu / self.count as f64).clamp(0.0, 100.0));
        }
    }

    fn graphics(&mut self, body: &[u8], state: &Shared) {
        let Ok(Value::Dictionary(d)) = decode_nka_int_keys(body) else { return };
        if !d.contains_key("Device Utilization %") { return; }
        if !std::mem::replace(&mut self.warm_gpu, true) { return; }
        update(state, |s| {
            s.gpu = percent(d.get("Device Utilization %"));
            s.renderer = percent(d.get("Renderer Utilization %"));
            s.tiler = percent(d.get("Tiler Utilization %"));
        });
    }
}

pub async fn follow(io: Option<impl ReadWrite>, state: &Shared) {
    if let Some(io) = io { let _ = stream(io, state).await; }
    let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
    guard.app = None;
    guard.sample.clear_load();
    guard.sample.load = -1;
}

async fn stream(mut io: impl ReadWrite, state: &Shared) -> Result<()> {
    let mut load = Load { own: std::process::id(), ..Load::default() };
    let mut id = 0;
    let mut next = || { id += 1; id };
    timeout(Duration::from_secs(10), async {
        dtx::open(&mut io, next(), INFO, "com.apple.instruments.server.services.deviceinfo").await?;
        let columns = strings(&dtx::ask(&mut io, next(), INFO as i32,
                                        "sysmonProcessAttributes", vec![]).await?)?;
        let system = strings(&dtx::ask(&mut io, next(), INFO as i32,
                                       "sysmonSystemAttributes", vec![]).await?)?;
        load.processes(&dtx::ask(&mut io, next(), INFO as i32, "runningProcesses", vec![]).await?);
        // Rows follow the requested order. Asking for less keeps the overhead low.
        let columns: Vec<Value> = columns.into_iter()
            .filter(|c| c.as_string().is_some_and(|c| WANTED.contains(&c))).collect();
        load.columns = columns.iter().filter_map(|c| c.as_string().map(str::to_owned)).collect();
        let mut config = Dictionary::new();
        config.insert("ur".into(), 1000i64.into());
        config.insert("bm".into(), 0i64.into());
        config.insert("procAttrs".into(), Value::Array(columns));
        config.insert("sysAttrs".into(), Value::Array(system));
        config.insert("cpuUsage".into(), true.into());
        config.insert("physFootprint".into(), true.into());
        config.insert("sampleInterval".into(), 1_000_000_000i64.into());
        dtx::open(&mut io, next(), SYSMON, "com.apple.instruments.server.services.sysmontap").await?;
        dtx::send(&mut io, next(), SYSMON as i32, "setConfig:",
                  vec![AuxValue::archived_value(Value::Dictionary(config))], false).await?;
        dtx::send(&mut io, next(), SYSMON as i32, "start", vec![], false).await?;
        dtx::open(&mut io, next(), GRAPHICS, "com.apple.instruments.server.services.graphics.opengl").await?;
        dtx::send(&mut io, next(), GRAPHICS as i32, "startSamplingAtTimeInterval:",
                  vec![AuxValue::Double(0.0)], true).await
    }).await.map_err(|_| 520)??;
    let mut since = 0;
    loop {
        let p = timeout(Duration::from_secs(10), dtx::packet(&mut io)).await.map_err(|_| 520)??;
        if p.kind == 4 || p.body.is_empty() { continue; }
        match p.channel.unsigned_abs() {
            INFO => load.processes(&p.body),
            GRAPHICS => load.graphics(&p.body, state),
            SYSMON => {
                load.sysmon(&p.body, state);
                since += 1;
                // Names change only when an app starts. Look sooner for a busy newcomer.
                if since >= 30 || (load.unknown && since >= 4) {
                    since = 0;
                    dtx::send(&mut io, next(), INFO as i32, "runningProcesses", vec![], true).await?;
                }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn archive(v: Value) -> Vec<u8> {
        let AuxValue::Array(bytes) = AuxValue::archived_value(v) else { panic!() };
        bytes
    }
    fn dict(items: Vec<(&str, Value)>) -> Value {
        Value::Dictionary(items.into_iter().map(|(k, v)| (k.to_owned(), v)).collect())
    }
    fn app(pid: i64, name: &str, is: bool) -> Value {
        dict(vec![("pid", pid.into()), ("name", name.into()), ("isApplication", is.into())])
    }
    fn known() -> Load {
        let mut load = Load { own: 9, columns: vec!["physFootprint".into(), "cpuUsage".into()],
                              ..Load::default() };
        load.processes(&archive(Value::Array(vec![app(9, "Pulse", true), app(7, "Game", true),
            app(8, "Music", true), app(5, "daemon", false), app(6, "SpringBoard", true)])));
        load
    }
    fn u(pid: u32, cpu: f64) -> Usage { Usage { pid, cpu, bytes: 1.0 } }

    #[test]
    fn lists_only_other_apps() {
        let mut names: Vec<_> = known().apps.into_values().collect();
        names.sort();
        assert_eq!(names, ["Game", "Music"]);
    }

    #[test]
    fn follows_busiest_app_without_flicker() {
        let mut load = known();
        assert_eq!(load.choose(&[u(5, 300.0), u(9, 90.0), u(7, 50.0), u(8, 2.0)]).unwrap().pid, 7);
        assert!(load.unknown);
        for expected in [7, 7, 8] {
            assert_eq!(load.choose(&[u(7, 50.0), u(8, 60.0)]).unwrap().pid, expected);
        }
        assert_eq!(load.choose(&[u(7, 1.0)]).unwrap().pid, 7);
        assert_eq!(load.choose(&[u(5, 1.0)]), None);
    }

    #[test]
    fn reads_cpu_app_and_gpu_after_warmup() {
        let state = Shared::default();
        let mut load = known();
        let core = |v: f64| dict(vec![("CPU_TotalLoad", v.into())]);
        let row = archive(Value::Array(vec![
            dict(vec![("PerCPUUsage", Value::Array(vec![core(20.0), core(60.0)]))]),
            dict(vec![("Processes", dict(vec![
                ("7", Value::Array(vec![1_048_576_000i64.into(), 50.0.into()])),
                ("9", Value::Array(vec![1i64.into(), 3.0.into()]))]))]),
        ]));
        let gpu = archive(dict(vec![("Device Utilization %", 88i64.into()),
            ("Renderer Utilization %", 80i64.into()), ("Tiler Utilization %", 39i64.into())]));
        load.sysmon(&row, &state);
        load.graphics(&gpu, &state);
        assert!(state.lock().unwrap().sample.cpu.is_nan() && state.lock().unwrap().sample.gpu.is_nan());
        load.sysmon(&row, &state);
        load.graphics(&gpu, &state);
        let guard = state.lock().unwrap();
        let s = &guard.sample;
        assert_eq!((s.cpu, s.cores, s.core0, s.core1), (40.0, 2, 20.0, 60.0));
        assert!(s.core2.is_nan());
        assert_eq!((s.app_cpu, s.app_ram), (25.0, 1000.0));
        assert_eq!(s.own_cpu, 1.5);
        assert_eq!((s.gpu, s.renderer, s.tiler), (88.0, 80.0, 39.0));
        assert_eq!(guard.app.as_deref(), Some("Game"));
    }

    #[tokio::test]
    async fn missing_connection_is_reported() {
        let state = Shared::default();
        follow(None::<tokio::io::DuplexStream>, &state).await;
        assert_eq!(state.lock().unwrap().sample.load, -1);
    }
}
