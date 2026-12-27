// The project runs at 48 kHz. Only the edges of the graph need conversion.
// Integer phase and a fixed bank of windowed sinc kernels keep the two
// directions in time across arbitrarily sized hardware callbacks.
use super::Pair;
use std::f64::consts::PI;

pub const RATES: [u32; 7] = [48000, 44100, 96000, 88200, 192000, 176400, 32000];
const HALF: usize = 64;
const TAPS: usize = 2 * HALF;

pub(super) struct Converter {
    taps: Vec<[f32; TAPS]>,
    history: [Pair; TAPS * 2],
    written: usize,
    // Number of input frames needed for the next output, including lookahead.
    need: usize,
    phase: usize,
    step: usize,
}
impl Converter {
    pub(super) fn new(input: u32, output: u32) -> Option<Self> {
        if input == output {
            return None;
        }
        let (mut a, mut b) = (input, output);
        while b != 0 {
            (a, b) = (b, a % b)
        }
        let phases = (output / a) as usize;
        let step = (input / a) as usize;
        let cutoff = 0.94 * (output as f64 / input as f64).min(1.);
        let taps = (0..phases)
            .map(|p| {
                let mut kernel = [0.; TAPS];
                let mut sum = 0.;
                for (i, t) in kernel.iter_mut().enumerate() {
                    let x = i as f64 - (HALF - 1) as f64 - p as f64 / phases as f64;
                    let w = PI * x / HALF as f64;
                    let window = 0.42 + 0.5 * w.cos() + 0.08 * (2. * w).cos();
                    let k = if x == 0. {
                        cutoff
                    } else {
                        (PI * x * cutoff).sin() / (PI * x)
                    };
                    *t = (k * window) as f32;
                    sum += *t;
                }
                for t in &mut kernel {
                    *t /= sum
                }
                kernel
            })
            .collect();
        Some(Self {
            taps,
            history: [[0.; 2]; TAPS * 2],
            written: 0,
            need: HALF + 1,
            phase: 0,
            step,
        })
    }
    pub(super) fn put(&mut self, frame: Pair) {
        debug_assert!(self.need > 0);
        let i = self.written;
        self.history[i] = frame;
        self.history[i + TAPS] = frame;
        self.written = (i + 1) % TAPS;
        self.need -= 1;
    }
    pub(super) fn take(&mut self) -> Option<Pair> {
        if self.need != 0 {
            return None;
        }
        let mut out = [0.; 2];
        let pcm = &self.history[self.written..self.written + TAPS];
        for (sample, k) in pcm.iter().zip(&self.taps[self.phase]) {
            out[0] += sample[0] * k;
            out[1] += sample[1] * k;
        }
        self.phase += self.step;
        self.need = self.phase / self.taps.len();
        self.phase %= self.taps.len();
        Some(out)
    }

    // At EOF the last HALF input frames are still inside the sinc filter.
    // Supply zero lookahead, but emit only the real duration of the take.
    pub(super) fn finish(mut self, mut emit: impl FnMut(Pair)) {
        // The next output is 'need' inputs away from a full kernel. Express
        // its distance to EOF in phase units, then round to output frames.
        let whole = (HALF + 1).saturating_sub(self.need);
        let pending = (whole * self.taps.len()).saturating_sub(self.phase);
        if pending == 0 {
            return;
        }
        let frames = ((pending + self.step / 2) / self.step).max(1);
        for _ in 0..frames {
            while self.need > 0 {
                self.put([0.; 2]);
            }
            if let Some(pair) = self.take() {
                emit(pair);
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::RATE;
    fn convert(from: u32, to: u32, hz: f64) -> Vec<Pair> {
        let mut src = Converter::new(from, to).unwrap();
        let mut v = Vec::new();
        for i in 0..from as usize + HALF {
            let y = (2. * PI * hz * i as f64 / from as f64).sin() as f32;
            src.put([y, -y]);
            while let Some(x) = src.take() {
                v.push(x)
            }
        }
        assert_eq!(v.len(), to as usize);
        v
    }
    #[test]
    fn stopping_capture_keeps_the_last_samples_at_every_device_rate() {
        for rate in RATES.into_iter().filter(|&rate| rate != RATE) {
            for n in [0, 1, 27, HALF, HALF + 1, 127, 441, 9883] {
                // Reference a real input that continues with silence after Stop.
                let run = |live: bool| {
                    let mut src = Converter::new(rate, RATE).unwrap();
                    let mut samples = Vec::new();
                    for i in 0..n + if live { HALF } else { 0 } {
                        let value = if i + 1 == n { 0.8 } else { 0. };
                        src.put([value, -value]);
                        while let Some(pair) = src.take() {
                            samples.push(pair);
                        }
                    }
                    if !live {
                        src.finish(|pair| samples.push(pair));
                    }
                    samples
                };
                let expected = ((n as f64 * RATE as f64 / rate as f64).round() as usize)
                    .max(usize::from(n != 0));
                let take = run(false);
                assert_eq!(take.len(), expected, "{rate} Hz, {n} frames");
                assert_eq!(take, &run(true)[..expected], "{rate} Hz, {n} frames");
            }
        }
    }
    #[test]
    fn both_directions_keep_pitch_phase_and_exact_frame_counts() {
        assert!(Converter::new(RATE, RATE).is_none());
        for rate in RATES.into_iter().filter(|&r| r != RATE) {
            for (a, b) in [(rate, RATE), (RATE, rate)] {
                let v = convert(a, b, 997.);
                for (i, [l, r]) in v.iter().enumerate().skip(512) {
                    let ideal = (2. * PI * 997. * i as f64 / b as f64).sin();
                    assert!(
                        (ideal - *l as f64).abs() < 0.0001 && *l == -*r,
                        "{a} to {b} at {i}"
                    );
                }
            }
        }
    }
    #[test]
    fn removes_aliases_when_downsampling() {
        for (a, b, hz) in [
            (96000, RATE, 30000.),
            (RATE, 32000, 19000.),
            (192000, RATE, 31000.),
        ] {
            let samples = convert(a, b, hz);
            assert!(samples[256..].iter().all(|s| s[0].abs() < 0.0002));
        }
    }
}
