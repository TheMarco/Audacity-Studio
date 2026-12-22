// The render callback owns its cursors and filters. The UI only publishes
// parameter targets and reads the meters. No IPC, locks or allocation here.
use super::{Plan, RATE};
use serde::Deserialize;
use std::{
    collections::HashMap,
    f64::consts::PI,
    sync::{
        atomic::{AtomicU32, Ordering::Relaxed},
        Arc,
    },
};

pub type Sources = HashMap<u32, Arc<Vec<f32>>>;
#[derive(Deserialize)]
pub struct Strip {
    pub channels: Vec<u32>,
    clips: Vec<Clip>,
    gain: f32,
    pan: f32,
    low: f32,
    high: f32,
    mute: bool,
    solo: bool,
}
#[derive(Deserialize)]
struct Clip {
    at: u64,
    start: usize,
    frames: usize,
    #[serde(default)]
    curve: Vec<[f64; 2]>,
    #[serde(skip)]
    segment: usize,
}
impl Clip {
    fn validate(&self, len: usize) -> Result<(), String> {
        if self.at > 86400 * RATE as u64
            || self.frames == 0
            || self.frames > len
            || self.start > len - self.frames
        {
            return Err("Invalid playback range".into());
        }
        let c = &self.curve;
        if !c.is_empty()
            && (c.len() < 2
                || c.len() > 256
                || c[0][0] != 0.0
                || c.last().unwrap()[0] != 1.0
                || c.iter().flatten().any(|v| !(0.0..=1.0).contains(v))
                || c.windows(2).any(|w| w[0][0] >= w[1][0]))
        {
            return Err("Invalid volume envelope".into());
        }
        Ok(())
    }
    fn level(&mut self, offset: usize) -> f32 {
        if self.curve.is_empty() {
            return 1.0;
        }
        let x = offset as f64 / self.frames as f64;
        while x > self.curve[self.segment + 1][0] {
            self.segment += 1;
        }
        let [s, a] = self.curve[self.segment];
        let [e, b] = self.curve[self.segment + 1];
        (a + (b - a) * (x - s) / (e - s)) as f32
    }
}

#[derive(Default)]
pub struct Value(AtomicU32);
impl Value {
    pub fn set(&self, x: f32) {
        self.0.store(x.to_bits(), Relaxed)
    }
    pub fn get(&self) -> f32 {
        f32::from_bits(self.0.load(Relaxed))
    }
    pub fn peak(&self, x: f32) {
        self.0.fetch_max(x.abs().to_bits(), Relaxed);
    }
    pub fn take(&self) -> f32 {
        f32::from_bits(self.0.swap(0, Relaxed))
    }
}

#[derive(Default)]
pub struct Control {
    gain: Value,
    pan: Value,
    low: Value,
    high: Value,
    pub peak: Value,
}
impl Control {
    pub fn set(&self, k: &str, x: f32) -> Result<(), String> {
        match k {
            "gain" if (-60.0..=12.0).contains(&x) => self.gain.set(10f32.powf(x / 20.0)),
            "pan" if (-1.0..=1.0).contains(&x) => self.pan.set(x),
            "low" if (-12.0..=12.0).contains(&x) => self.low.set(x),
            "high" if (-12.0..=12.0).contains(&x) => self.high.set(x),
            _ => return Err("Unknown mixer setting".into()),
        }
        Ok(())
    }
}

// Web Audio low/high shelf transfer functions (slope = 1), direct form II.
#[derive(Default)]
struct Shelf {
    gain: f32,
    coeff: [f64; 5],
    delay: [[f64; 2]; 2],
}
impl Shelf {
    fn set(&mut self, gain: f32, high: bool) {
        if self.gain == gain {
            return;
        }
        self.gain = gain;
        if gain == 0.0 {
            self.delay = [[0.0; 2]; 2];
            return;
        }
        let a = 10f64.powf(gain as f64 / 40.0);
        let w = 2.0 * PI * (if high { 4500.0 } else { 160.0 }) / RATE as f64;
        let sign = if high { -1.0 } else { 1.0 };
        let c = w.cos() * sign;
        let beta = (2.0 * a).sqrt() * w.sin();
        let (p, m) = (a + 1.0, a - 1.0);
        let d = p + m * c + beta;
        self.coeff = [
            a * (p - m * c + beta) / d,
            sign * 2.0 * a * (m - p * c) / d,
            a * (p - m * c - beta) / d,
            sign * 2.0 * (m + p * c) / d,
            -(p + m * c - beta) / d,
        ];
    }
    fn process(&mut self, ch: usize, x: f32) -> f32 {
        if self.gain == 0.0 {
            return x;
        }
        let [b0, b1, b2, a1, a2] = self.coeff;
        let z = &mut self.delay[ch];
        let x = x as f64;
        let y = x * b0 + z[0];
        z[0] = x * b1 + y * a1 + z[1];
        z[1] = x * b2 + y * a2;
        y as f32
    }
}
fn balance(mono: bool, pan: f32, gain: f32) -> [f32; 4] {
    let angle = if mono { (pan + 1.0) * 0.5 } else { pan.abs() };
    let (s, c) = (angle * std::f32::consts::FRAC_PI_2).sin_cos();
    if mono {
        [gain * c, 0., gain * s, 0.]
    } else if pan <= 0. {
        [gain, gain * s, 0., gain * c]
    } else {
        [gain * c, 0., gain * s, gain]
    }
}
struct Voice {
    channels: Vec<Arc<Vec<f32>>>,
    clips: Vec<Clip>,
    next: usize,
    active: Vec<usize>,
    control: Arc<Control>,
    current: [f32; 4],
    target: [f32; 4],
    eq: [Shelf; 2],
    peak: f32,
}
impl Voice {
    fn begin(&mut self) {
        self.target = balance(
            self.channels.len() == 1,
            self.control.pan.get(),
            self.control.gain.get(),
        );
        self.eq[0].set(self.control.low.get(), false);
        self.eq[1].set(self.control.high.get(), true);
        self.peak = 0.;
    }
    fn sample(&mut self, at: u64) -> [f32; 2] {
        while self.next < self.clips.len() && self.clips[self.next].at <= at {
            self.active.push(self.next);
            self.next += 1;
        }
        let mut pair = [0.; 2];
        self.active.retain(|&i| {
            let clip = &mut self.clips[i];
            let offset = (at - clip.at) as usize;
            if offset >= clip.frames {
                return false;
            }
            let gain = clip.level(offset);
            for (out, ch) in pair.iter_mut().zip(&self.channels) {
                *out += ch[clip.start + offset] * gain;
            }
            true
        });
        for (i, s) in pair.iter_mut().enumerate() {
            *s = self.eq[0].process(i, *s);
            *s = self.eq[1].process(i, *s);
        }
        for (x, target) in self.current.iter_mut().zip(self.target) {
            *x += (target - *x) * 0.001735;
        }
        let [a, b, c, d] = self.current;
        let [l, r] = pair;
        let pair = [l * a + r * b, l * c + r * d];
        self.peak = self.peak.max(pair[0].abs()).max(pair[1].abs());
        pair
    }
}

pub struct Mixer {
    voices: Vec<Voice>,
    pub frame: u64,
    until: u64,
    pub controls: Vec<Arc<Control>>,
}
impl Mixer {
    pub fn new(plan: &mut Plan, sources: &Sources) -> Result<Self, String> {
        let mut mixer = Self {
            voices: vec![],
            frame: plan.frame,
            until: plan.until,
            controls: vec![],
        };
        let solo = plan.tracks.iter().any(|t| t.solo);
        for mut t in plan.tracks.drain(..) {
            let control = Arc::new(Control::default());
            mixer.controls.push(control.clone());
            if t.mute || solo && !t.solo {
                continue;
            }
            let channels = t
                .channels
                .iter()
                .map(|id| sources.get(id).cloned().ok_or("Missing audio buffer"))
                .collect::<Result<Vec<_>, _>>()?;
            if !(1..=2).contains(&channels.len())
                || channels[0].len() != channels.last().unwrap().len()
            {
                return Err("Expected mono or stereo audio".into());
            }
            for clip in &t.clips {
                clip.validate(channels[0].len())?
            }
            t.clips
                .retain(|c| c.at + c.frames as u64 > plan.frame && c.at < plan.until);
            if t.clips.is_empty() {
                continue;
            }
            t.clips.sort_by_key(|c| c.at);
            for (key, v) in [
                ("gain", t.gain),
                ("low", t.low),
                ("high", t.high),
                ("pan", t.pan),
            ] {
                control.set(key, v)?;
            }
            let current = balance(channels.len() == 1, t.pan, control.gain.get());
            mixer.voices.push(Voice {
                channels,
                active: Vec::with_capacity(t.clips.len()),
                clips: t.clips,
                next: 0,
                control,
                current,
                target: current,
                eq: Default::default(),
                peak: 0.,
            });
        }
        Ok(mixer)
    }
    pub fn begin(&mut self) {
        for v in &mut self.voices {
            v.begin()
        }
    }
    pub fn next(&mut self) -> [f32; 2] {
        let mut out = [0.; 2];
        if self.frame < self.until {
            for v in &mut self.voices {
                let pair = v.sample(self.frame);
                out[0] += pair[0];
                out[1] += pair[1];
            }
        }
        self.frame += 1;
        out
    }
    pub fn end(&self) {
        for v in &self.voices {
            v.control.peak.peak(v.peak)
        }
    }
}
