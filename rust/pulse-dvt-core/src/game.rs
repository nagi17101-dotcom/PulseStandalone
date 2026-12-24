//! The game's own frame times, from the text that the Metal HUD writes about once a second.
use crate::{Shared, hand_over, metrics::Frames, single_frames, update};
use idevice::dvt::message::{Aux, AuxValue};
use plist::Value;
use std::time::Instant;

const MARK: &str = "metal-HUD:";

#[derive(Default)]
pub struct Output {
    pending: String,
    last: Option<u64>,
    frames: Frames,
}

#[derive(Debug, PartialEq)]
enum Line {
    Other,
    Hidden,
    Frames(u64, Vec<f64>),
}

// Longest string of the archive. Its class names are always shorter than a HUD line.
fn longest<'a>(value: &'a Value, best: &mut &'a str) {
    match value {
        Value::String(s) if s.len() > best.len() && s != "$null" => *best = s,
        Value::Array(items) => items.iter().for_each(|v| longest(v, best)),
        Value::Dictionary(items) => items.values().for_each(|v| longest(v, best)),
        _ => {}
    }
}

fn text(aux: Vec<u8>) -> Option<String> {
    let first = Aux::from_bytes(aux).ok()?.values.into_iter().next()?;
    match first {
        AuxValue::String(s) => Some(s),
        AuxValue::Array(bytes) => {
            let archive = Value::from_reader(std::io::Cursor::new(bytes)).ok()?;
            let mut best = "";
            longest(archive.as_dictionary()?.get("$objects")?, &mut best);
            Some(best.to_owned())
        }
        _ => None,
    }
}

// metal-HUD: first frame, graphics memory, process memory, then interval and GPU time per frame.
fn parse(line: &str) -> Line {
    let Some(at) = line.find(MARK) else { return Line::Other };
    let rest = &line[at + MARK.len()..];
    if rest.contains("<private>") { return Line::Hidden; }
    let Ok(numbers) = rest.trim().trim_end_matches(',').split(',')
        .map(|s| s.trim().parse::<f64>()).collect::<Result<Vec<_>, _>>() else { return Line::Other };
    // Some versions put one more field before the pairs.
    let head = if numbers.len() % 2 == 1 { 3 } else { 4 };
    if numbers.len() < head + 2 || numbers[0] < 0.0 { return Line::Other; }
    Line::Frames(numbers[0] as u64, numbers[head..].iter().step_by(2).copied().collect())
}

impl Output {
    pub fn receive(&mut self, aux: Vec<u8>, state: &Shared) {
        let Some(text) = text(aux) else { return };
        // A new report also ends the one before it, in case line ends are removed on the way.
        if text.lines().next().is_some_and(|l| l.contains(MARK)) && self.pending.contains(MARK) {
            let line = std::mem::take(&mut self.pending);
            self.line(&line, state);
        }
        self.pending.push_str(&text);
        while let Some(end) = self.pending.find('\n') {
            let line: String = self.pending.drain(..=end).collect();
            self.line(&line, state);
        }
        if self.pending.len() > 65536 { self.pending.clear(); }
    }

    fn line(&mut self, line: &str, state: &Shared) {
        let found = parse(line);
        let status = match found { Line::Other => 2, Line::Hidden => 3, Line::Frames(..) => 4 };
        {
            let mut s = state.lock().unwrap_or_else(|e| e.into_inner());
            s.game = s.game.max(status);
        }
        let Line::Frames(first, times) = found else { return };
        // The same report can arrive twice. A lower number is a restarted game.
        if self.last == Some(first) || !single_frames() { return; }
        if self.last.is_none_or(|last| first < last) { self.frames = Frames::default(); }
        self.last = Some(first);
        let mut any = false;
        for ms in times {
            if ms.is_finite() && ms > 0.0 && ms <= 3000.0 {
                self.frames.push(ms);
                any = true;
            }
        }
        if !any { return; }
        if !crate::game_live(state) {
            // Drop screen events that wait from before.
            state.lock().unwrap_or_else(|e| e.into_inner()).frames.clear();
        }
        state.lock().unwrap_or_else(|e| e.into_inner()).game_at = Some(Instant::now());
        update(state, |s| {
            s.stage = 7;
            s.source = 4;
            s.warning = 0;
            self.frames.apply(s);
        });
        hand_over(state, &mut self.frames.fresh);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hud_lines() {
        assert_eq!(parse("abc"), Line::Other);
        assert_eq!(parse("metal-HUD: 5,1.0,2.0,<private>"), Line::Hidden);
        assert_eq!(parse("x[1:2] metal-HUD: 5,1.0,2.0,16.6,3.0,33.3,4.0\n"), Line::Frames(5, vec![16.6, 33.3]));
        assert_eq!(parse("metal-HUD: 5,0,1.0,2.0,16.6,3.0"), Line::Frames(5, vec![16.6]));
        assert_eq!(parse("metal-HUD: 5,1.0,2.0"), Line::Other);
    }

    #[test]
    fn repeated_reports_count_once_and_lines_may_lack_an_end() {
        let state = Shared::default();
        let mut output = Output::default();
        let mut give = |text: &str| {
            let aux = Aux::from_values(vec![AuxValue::archived_value(text)]).serialize();
            output.receive(aux, &state);
        };
        give("metal-HUD: 1,1.0,2.0,16.6,3.0");
        give("metal-HUD: 1,1.0,2.0,16.6,3.0");
        give("metal-HUD: 2,1.0,2.0,16.7,3.0");
        give("metal-HUD: 3,1.0,2.0,16.8,3.0\n");
        assert_eq!(state.lock().unwrap().frames, [16.6, 16.7, 16.8]);
    }
}
