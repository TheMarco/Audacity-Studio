// Long sessions run on the read-ahead producer, small ones in the callback.
// The UI only publishes parameter targets and reads the meters.
use super::storage::{Channel, Reader};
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

pub(super) type Sources = HashMap<u32, Arc<Channel>>;
#[derive(Deserialize)]
pub struct Strip {
    pub channels: Vec<u32>,
    clips: Vec<Clip>,
    #[serde(default)]
    rack: Vec<[f64; 5]>,
    gain: f32,
    pan: f32,
    #[serde(default, rename = "audacityMix")]
    audacity_mix: bool,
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
            "gain" if (-120.0..=36.0).contains(&x) => self.gain.set(if x <= -119.5 {
                0.
            } else {
                10f32.powf(x / 20.0)
            }),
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
fn balance(mono: bool, pan: f32, gain: f32, audacity_mix: bool) -> [f32; 4] {
    // Audacity's balance attenuates a side without mixing it into the other.
    // A centered mono track goes to both channels at unity.
    if audacity_mix {
        let l = gain * (1. - pan.max(0.));
        let r = gain * (1. + pan.min(0.));
        return if mono { [l, 0., r, 0.] } else { [l, 0., 0., r] };
    }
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
// The UI computes normalized biquads once per rack edit. Reject unstable
// denominator roots before a filter can ever reach the device callback.
fn compile_rack(slots: &[[f64; 5]]) -> Result<Vec<Shelf>, String> {
    if slots.len() > 16 {
        return Err("Too many effects".into());
    }
    slots
        .iter()
        .map(|&[b0, b1, b2, a1, a2]| {
            if a2.abs() >= 1.
                || a1.abs() >= 1. + a2
                || [b0, b1, b2, a1, a2]
                    .iter()
                    .any(|x| !x.is_finite() || x.abs() > 20.)
            {
                return Err("Invalid rack filter".into());
            }
            Ok(Shelf {
                gain: 1.,
                coeff: [b0, b1, b2, -a1, -a2],
                delay: Default::default(),
            })
        })
        .collect()
}
fn filter(rack: &mut [Shelf], pair: &mut [f32; 2]) {
    for effect in rack {
        for (i, sample) in pair.iter_mut().enumerate() {
            *sample = effect.process(i, *sample);
        }
    }
}
struct Voice {
    rack: Vec<Shelf>,
    channels: Vec<Reader>,
    clips: Vec<Clip>,
    next: usize,
    active: Vec<usize>,
    control: Arc<Control>,
    audacity_mix: bool,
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
            self.audacity_mix,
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
            for (out, ch) in pair.iter_mut().zip(&mut self.channels) {
                *out += ch.at(clip.start + offset) * gain;
            }
            true
        });
        for (i, s) in pair.iter_mut().enumerate() {
            *s = self.eq[0].process(i, *s);
            *s = self.eq[1].process(i, *s);
        }
        filter(&mut self.rack, &mut pair);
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
    master: Vec<Shelf>,
    voices: Vec<Voice>,
    pub frame: u64,
    until: u64,
    pub controls: Vec<Arc<Control>>,
}
impl Mixer {
    pub fn new(plan: &mut Plan, sources: &Sources) -> Result<Self, String> {
        let mut mixer = Self {
            voices: vec![],
            master: compile_rack(&plan.master)?,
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
            let current = balance(
                channels.len() == 1,
                t.pan,
                control.gain.get(),
                t.audacity_mix,
            );
            mixer.voices.push(Voice {
                audacity_mix: t.audacity_mix,
                rack: compile_rack(&t.rack)?,
                channels: channels.into_iter().map(Reader::new).collect(),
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
    pub fn needs_io(&self) -> bool {
        self.voices
            .iter()
            .any(|v| v.channels.iter().any(Reader::needs_io))
    }
    pub fn failed(&self) -> bool {
        self.voices
            .iter()
            .any(|v| v.channels.iter().any(Reader::failed))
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
            filter(&mut self.master, &mut out);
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

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn applies_rack_to_tracks_and_master_and_rejects_unstable_filters() {
        let mut plan: Plan = serde_json::from_value(serde_json::json!({
          "frame":0,"until":5,"master":[[0.5,0,0,0,0]],
          "tracks":[{"channels":[1,1],"clips":[{"at":0,"start":0,"frames":5}],
            "gain":0,"pan":0,"low":0,"high":0,"mute":false,"solo":false,"rack":[[0.5,0,0,0,0]]}]
        }))
        .unwrap();
        let mut m = Mixer::new(
            &mut plan,
            &Sources::from([(1, Arc::new(Channel::Memory(vec![1.; 5])))]),
        )
        .unwrap();
        m.begin();
        assert_eq!(m.next(), [0.25, 0.25]);
        assert!(compile_rack(&[[1., 0., 0., 1.2, -0.8]]).is_err());
        assert!(compile_rack(&[[1., 0., 0., 0., 0.]; 17]).is_err());
    }
}
