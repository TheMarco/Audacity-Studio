use super::{Pair, PassClock, Result, RATE};
use serde::Deserialize;

#[derive(Deserialize)]
pub(super) struct Plan {
    bpm: f64,
    beats: u32,
    unit: u32,
    level: f64,
    bars: u32,
    continuous: bool,
}

// Built once off the audio thread. The output clock runs at the editor's
// 48 kHz rate before device resampling, even on a 44.1 kHz interface.
pub(super) struct Click {
    pub count: u64,
    origin: u64,
    punch: Option<PassClock>,
    period: f64,
    beats: u64,
    continuous: bool,
    pulses: Vec<Pair>,
}
impl Plan {
    pub fn prepare(&self, origin: u64, record: bool, punch: Option<PassClock>) -> Result<Click> {
        if !(20.0..=400.0).contains(&self.bpm)
            || !(1..=32).contains(&self.beats)
            || !matches!(self.unit, 1 | 2 | 4 | 8 | 16 | 32)
            || !(-48.0..=-6.0).contains(&self.level)
            || self.bars > 2
        {
            return Err("Invalid metronome settings".into());
        }
        let period = RATE as f64 * 240. / self.bpm / f64::from(self.unit);
        let gain = 10_f64.powf(self.level / 20.);
        let pulses = (0..RATE / 50)
            .map(|frame| {
                let t = f64::from(frame) / RATE as f64;
                let env = gain * (1. - t * 50.).powi(2);
                let phase = std::f64::consts::TAU * t;
                [
                    (env * 0.62 * (phase * 1000.).sin()) as f32,
                    (env * (phase * 1500.).sin()) as f32,
                ]
            })
            .collect();
        Ok(Click {
            count: if record {
                (period * f64::from(self.bars * self.beats)).round() as u64
            } else {
                0
            },
            origin,
            punch,
            period,
            beats: self.beats.into(),
            continuous: self.continuous,
            pulses,
        })
    }
}

impl Click {
    pub fn sample(&self, cursor: u64) -> f32 {
        let frame = if cursor < self.count {
            cursor
        } else if self.continuous {
            self.origin.saturating_add(cursor - self.count)
        } else {
            return 0.;
        };
        let (frame, first) = match self.punch {
            Some(p) if cursor >= self.count && frame >= p.from + p.frames => {
                (p.position(frame), p.from)
            }
            _ => (frame, self.origin),
        };
        // Derive every beat from its absolute position to avoid rounding
        // drift across long runs at fractional BPM.
        let beat = ((frame as f64 + 0.499999) / self.period).floor();
        let start = (beat * self.period).round() as u64;
        if start < first && cursor >= self.count {
            return 0.;
        }
        self.pulses
            .get(frame.saturating_sub(start) as usize)
            .map_or(0., |pulse| {
                pulse[usize::from((beat as u64) % self.beats == 0)]
            })
    }
}
