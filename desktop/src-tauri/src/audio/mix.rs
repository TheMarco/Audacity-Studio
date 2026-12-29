// Long sessions run on the read-ahead producer, small ones in the callback.
// The UI only publishes parameter targets and reads the meters.
#[path = "routing.rs"]
mod routing;
use super::storage::{Channel, Reader};
use super::{Plan, RATE};
pub(super) use routing::BusPlan;
use routing::{ChannelRoute, Matrix, Override, Route};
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
    #[serde(default)]
    route: Route,
    clips: Vec<Clip>,
    #[serde(default)]
    duck: Option<TimeCurve>,
    #[serde(default)]
    rack: Vec<[f64; 5]>,
    #[serde(default)]
    room: Option<RoomSettings>,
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
struct TimeCurve {
    points: Vec<[f64; 2]>,
    #[serde(skip)]
    next: usize,
}
impl TimeCurve {
    fn prepare(&mut self, frame: u64, lo: f64, hi: f64) -> Result<(), String> {
        if self.points.is_empty()
            || self.points.len() > 100000
            || self
                .points
                .iter()
                .any(|[time, gain]| !(0. ..=86400.).contains(time) || !(lo..=hi).contains(gain))
            || self.points.windows(2).any(|w| w[0][0] >= w[1][0])
        {
            return Err("Invalid automation lane".into());
        }
        self.next = self
            .points
            .partition_point(|p| p[0] < frame as f64 / RATE as f64);
        Ok(())
    }
    fn at(&mut self, frame: u64) -> f32 {
        let t = frame as f64 / RATE as f64;
        if self.next > 0 && self.points[self.next - 1][0] >= t {
            self.next = self.points.partition_point(|p| p[0] < t);
        }
        while self.next < self.points.len() && self.points[self.next][0] < t {
            self.next += 1
        }
        if self.next == 0 {
            return self.points[0][1] as f32;
        }
        let [x, a] = self.points[self.next - 1];
        if self.next == self.points.len() {
            return a as f32;
        }
        let [y, b] = self.points[self.next];
        (a + (b - a) * (t - x) / (y - x)) as f32
    }
}
#[derive(Deserialize)]
struct Clip {
    at: u64,
    start: usize,
    frames: usize,
    #[serde(default)]
    curve: Vec<[f64; 2]>,
    #[serde(default)]
    rack: Vec<[f64; 5]>,
    #[serde(skip)]
    filters: Vec<Shelf>,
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
    mute: Value,
    solo: Value,
    write: [Override; 3],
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
            "mute" => self.mute.set(x),
            "solo" => self.solo.set(x),
            "write-pan" => self.write[0].set(x, -1., 1.)?,
            "write-trim" => self.write[1].set(x, -36., 12.)?,
            "write-space" => self.write[2].set(x, 0., 1.)?,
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
#[derive(Deserialize, Clone, Copy)]
struct RoomSettings {
    mix: f32,
    decay: f32,
}
struct Echo {
    ring: Vec<[f32; 2]>,
    position: usize,
    damp: [f32; 2],
    feedback: f32,
}
struct Room {
    mix: f32,
    lines: Vec<Echo>,
}
impl Room {
    fn prepare(settings: Option<RoomSettings>) -> Result<Option<Self>, String> {
        let Some(RoomSettings { mix, decay }) = settings else {
            return Ok(None);
        };
        if !(0.0..=1.0).contains(&mix) || !(0.1..=20.0).contains(&decay) {
            return Err("Check the room mix and decay.".into());
        }
        if mix == 0. {
            return Ok(None);
        }
        // Audio callback only advances preallocated delay lines.
        let lines = [1117, 1277, 1429, 1601, 1747, 1867, 2003, 2137]
            .into_iter()
            .map(|n| Echo {
                ring: vec![[0.; 2]; n],
                position: 0,
                damp: [0.; 2],
                feedback: 10f32.powf(-3. * n as f32 / (RATE as f32 * decay)),
            })
            .collect();
        Ok(Some(Self { mix, lines }))
    }
    fn process(&mut self, pair: &mut [f32; 2]) {
        let mut wet = [0.; 2];
        for line in &mut self.lines {
            let cell = &mut line.ring[line.position];
            for ch in 0..2 {
                wet[ch] += cell[ch];
                line.damp[ch] = cell[ch] * 0.65 + line.damp[ch] * 0.35;
                cell[ch] = pair[ch] + line.damp[ch] * line.feedback;
            }
            line.position += 1;
            if line.position == line.ring.len() {
                line.position = 0;
            }
        }
        for ch in 0..2 {
            pair[ch] = pair[ch] * (1. - self.mix) + wet[ch] * (self.mix * 0.25);
        }
    }
}
struct Voice {
    route: ChannelRoute,
    reverse: bool,
    duck: Option<TimeCurve>,
    rack: Vec<Shelf>,
    room: Option<Room>,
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
    fn sample(&mut self, at: u64, timeline: u64, matrix: &mut Matrix) {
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
            let offset = if self.reverse {
                clip.frames - 1 - offset
            } else {
                offset
            };
            for (i, (out, ch)) in pair.iter_mut().zip(&mut self.channels).enumerate() {
                let mut sample = ch.at(clip.start + offset) * gain;
                for slot in &mut clip.filters {
                    sample = slot.process(i, sample);
                }
                *out += sample;
            }
            true
        });
        if let Some(duck) = &mut self.duck {
            let gain = duck.at(timeline);
            pair[0] *= gain;
            pair[1] *= gain;
        }
        for (i, s) in pair.iter_mut().enumerate() {
            *s = self.eq[0].process(i, *s);
            *s = self.eq[1].process(i, *s);
        }
        filter(&mut self.rack, &mut pair);
        if let Some(room) = &mut self.room {
            room.process(&mut pair)
        }
        for (x, target) in self.current.iter_mut().zip(self.target) {
            *x += (target - *x) * 0.001735;
        }
        let mono = self.channels.len() == 1;
        let [a, b, c, d] = self.route.process(
            &mut pair,
            timeline,
            &self.control,
            mono,
            self.audacity_mix,
            self.current,
        );
        let [l, r] = pair;
        let pair = [l * a + r * b, l * c + r * d];
        self.peak = self.peak.max(pair[0].abs()).max(pair[1].abs());
        self.route
            .route(matrix, [l, if mono { l } else { r }], pair);
    }
}

pub struct Mixer {
    matrix: Matrix,
    master: Vec<Shelf>,
    voices: Vec<Voice>,
    pub frame: u64,
    until: u64,
    punch: Option<super::PassClock>,
    pub controls: Vec<Arc<Control>>,
}
impl Mixer {
    pub fn new(plan: &mut Plan, sources: &Sources) -> Result<Self, String> {
        if plan.options.shuttle.unsigned_abs() > 3 || (plan.record && plan.options.shuttle != 0) {
            return Err("Stop shuttling before recording.".into());
        }
        if plan.options.punch.is_some_and(|p| !p.valid(plan)) {
            return Err("The punch range must fit the recording.".into());
        }
        let mut mixer = Self {
            punch: plan.options.punch,
            voices: vec![],
            matrix: Matrix::prepare(std::mem::take(&mut plan.buses))?,
            master: compile_rack(&plan.master)?,
            frame: plan.frame,
            until: plan.until,
            controls: vec![],
        };
        let solo = plan.tracks.iter().any(|t| t.solo);
        for mut t in plan.tracks.drain(..) {
            let control = Arc::new(Control::default());
            mixer.controls.push(control.clone());
            let route = ChannelRoute::compile(t.route, &mixer.matrix, plan.frame)?;
            if t.clips.is_empty() || t.mute || solo && !t.solo {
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
            for clip in &mut t.clips {
                clip.validate(channels[0].len())?;
                clip.filters = compile_rack(&clip.rack)?;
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
            if let Some(lane) = &mut t.duck {
                lane.prepare(plan.frame, 0., 1.)?;
            }
            mixer.voices.push(Voice {
                route,
                reverse: plan.options.shuttle < 0,
                duck: t.duck,
                audacity_mix: t.audacity_mix,
                rack: compile_rack(&t.rack)?,
                room: Room::prepare(t.room)?,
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
        mixer.matrix.register(&mut mixer.controls);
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
        self.matrix.begin();
        for v in &mut self.voices {
            v.begin()
        }
    }
    pub fn next(&mut self) -> [f32; 2] {
        let mut out = [0.; 2];
        if self.frame < self.until {
            let timeline = self.punch.map_or(self.frame, |p| p.position(self.frame));
            for v in &mut self.voices {
                v.sample(self.frame, timeline, &mut self.matrix);
            }
            out = self.matrix.finish();
            filter(&mut self.master, &mut out);
        }
        self.frame += 1;
        out
    }
    pub fn end(&self) {
        self.matrix.end();
        for v in &self.voices {
            v.control.peak.peak(v.peak)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn dialogue_sums_pre_post_solo_parent_bus_and_room_are_sample_aligned() {
        use serde_json::json;
        let voice = json!({
            "channels":[1],"clips":[{"at":0,"start":0,"frames":48000}],
            "gain":-6.0206,"pan":0,"audacityMix":true,"low":0,"high":0,"mute":false,"solo":false,
            "route":{"output":1,"sends":[{"bus":2,"pre":true,"gain":-6.0206}],
                     "pan":[],"trim":[],"space":[]}
        });
        let mut data = json!({"frame":0,"until":48000,"tracks":[voice,voice],
            "buses":[{"id":3,"output":0,"gain":0,"mute":false,"solo":false},
              {"id":1,"output":3,"gain":-6.0206,"mute":false,"solo":false},
              {"id":2,"output":0,"gain":0,"mute":true,"solo":false}]});
        let samples = Sources::from([(1, Arc::new(Channel::Memory(vec![0.25; 48000])))]);
        let make = |v: &serde_json::Value| {
            let mut plan: Plan = serde_json::from_value(v.clone()).unwrap();
            Mixer::new(&mut plan, &samples)
        };
        let mut m = make(&data).unwrap();
        m.begin();
        assert!((m.next()[1] - 0.125).abs() < 1e-5);
        m.end();
        assert!((m.controls[3].peak.take() - 0.125).abs() < 1e-5);
        m.controls[4].set("mute", 0.).unwrap();
        m.begin();
        assert!((m.next()[1] - 0.375).abs() < 1e-5);
        m.controls[4].set("solo", 1.).unwrap();
        m.begin();
        assert!((m.next()[1] - 0.25).abs() < 1e-5);
        for t in data["tracks"].as_array_mut().unwrap() {
            t["route"]["sends"][0]["pre"] = json!(false);
            t["route"]["pan"] = json!([[0, -1], [0.5, 1]]);
            t["route"]["trim"] = json!([[0, 0], [0.5, -6.0206]]);
        }
        data["buses"][2]["mute"] = json!(false);
        let mut m = make(&data).unwrap();
        m.begin();
        let start = m.next();
        assert!((start[0] - 0.25).abs() < 1e-5 && start[1] == 0.);
        for _ in 1..24000 {
            m.next();
        }
        let end = m.next();
        assert!(end[0] == 0. && (end[1] - 0.125).abs() < 1e-5);
        m.controls[0].set("write-pan", -1.).unwrap();
        assert!((m.next()[0] - 0.0625).abs() < 1e-5);
        m.controls[0].set("write-pan", -1000.).unwrap();
        for _ in 0..3841 {
            m.next();
        }
        assert!(m.next()[0] < 1e-5);
        data["buses"][2]["solo"] = json!(true);
        data["buses"][2]["room"] = json!({"mix":1,"decay":1.5});
        let mut m = make(&data).unwrap();
        m.begin();
        for _ in 0..1117 {
            assert_eq!(m.next(), [0., 0.]);
        }
        assert!((m.next()[0] - 0.03125).abs() < 1e-5);
        data["buses"][0]["output"] = json!(1);
        assert!(make(&data).is_err());
    }

    #[test]
    fn repeated_passes_follow_original_pan_trim_and_duck_curves() {
        use serde_json::json;
        let mut data = json!({
            "frame":0, "until":98400, "record":true,
            "options":{"captureLimit":98400,"punch":{"from":12000,"frames":19200,"passes":3}},
            "tracks":[{"channels":[1],"clips":[{"at":0,"start":0,"frames":98400}],
                "gain":0,"pan":0,"audacityMix":true,"low":0,"high":0,"mute":false,"solo":false,
                "duck":{"points":[[0,1],[0.25,0.5],[0.5,1],[0.65,0.75]]},
                "route":{"output":0,"sends":[],"pan":[[0.25,-1],[0.5,1],[0.65,0]],
                         "trim":[[0.25,0],[0.5,-6.0206],[0.65,0]],"space":[]}}]
        });
        let src = Sources::from([(1, Arc::new(Channel::Memory(vec![0.5; 98400])))]);
        let mut plan = serde_json::from_value(data.clone()).unwrap();
        let mut mixer = Mixer::new(&mut plan, &src).unwrap();
        mixer.begin();
        let pcm: Vec<_> = (0..98400).map(|_| mixer.next()).collect();
        let first = &pcm[12000..31200];
        assert_eq!(first, &pcm[31200..50400]);
        assert_eq!(first, &pcm[50400..69600]);
        assert_eq!(first[0], [0.25, 0.]);
        assert!((first[12000][1] - 0.25).abs() < 1e-5 && first[12000][0] == 0.);
        assert_eq!(pcm[69600], [0.375, 0.375]);
        for value in [0, 17] {
            data["options"]["punch"]["passes"] = json!(value);
            let mut bad = serde_json::from_value(data.clone()).unwrap();
            assert!(Mixer::new(&mut bad, &src).is_err());
        }
    }

    #[test]
    fn reverse_shuttle_reads_only_the_trimmed_source_and_respects_gaps() {
        let mut plan: Plan = serde_json::from_value(serde_json::json!({
          "frame":0,"until":4,"options":{"shuttle":-2},
          "tracks":[{"channels":[1,1],"clips":[{"at":1,"start":1,"frames":3}],
            "gain":0,"pan":0,"low":0,"high":0,"mute":false,"solo":false}]
        }))
        .unwrap();
        let mut m = Mixer::new(
            &mut plan,
            &Sources::from([(1, Arc::new(Channel::Memory(vec![0.6, 0.1, 0.2, 0.3, 0.7])))]),
        )
        .unwrap();
        m.begin();
        for v in [0., 0.3, 0.2, 0.1, 0.] {
            assert_eq!(m.next(), [v, v]);
        }
        plan.record = true;
        assert!(Mixer::new(&mut plan, &Sources::new()).is_err());
    }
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
