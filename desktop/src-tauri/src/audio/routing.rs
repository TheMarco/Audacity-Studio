//! Preallocated stereo submixes. Inputs arrive after clip/track processing,
//! aligned to the same timeline frame. Render from children to parents.
use super::{balance, Control, Room, RoomSettings, TimeCurve, Value};
use serde::Deserialize;
use std::sync::Arc;

const LIMIT: usize = 32;
const RELEASE: f32 = -1000.;

#[derive(Deserialize)]
pub(crate) struct BusPlan {
    id: usize,
    output: usize,
    gain: f32,
    mute: bool,
    solo: bool,
    room: Option<RoomSettings>,
}

#[derive(Deserialize)]
struct Send {
    bus: usize,
    pre: bool,
    gain: f32,
}

#[derive(Deserialize, Default)]
pub(super) struct Route {
    output: usize,
    sends: Vec<Send>,
    pan: Vec<[f64; 2]>,
    trim: Vec<[f64; 2]>,
    space: Vec<[f64; 2]>,
}

struct Bus {
    id: usize,
    output: usize,
    control: Arc<Control>,
    level: f32,
    peak: f32,
    room: Option<Room>,
}

pub(super) struct Matrix {
    buses: Vec<Bus>,
    order: Vec<usize>,
    sums: [[f32; 2]; LIMIT + 1],
    admitted: [bool; LIMIT + 1],
}

impl Matrix {
    pub fn prepare(config: Vec<BusPlan>) -> Result<Self, String> {
        if config.len() > LIMIT {
            return Err("Too many buses.".into());
        }
        let mut m = Self {
            buses: vec![],
            order: vec![],
            sums: [[0.; 2]; LIMIT + 1],
            admitted: [false; LIMIT + 1],
        };
        let mut parent = [usize::MAX; LIMIT + 1];
        parent[0] = 0;
        for b in config {
            if b.id == 0
                || b.id > LIMIT
                || parent[b.id] != usize::MAX
                || b.output > LIMIT
                || !(-60.0..=12.0).contains(&b.gain)
            {
                return Err("Invalid bus output or level.".into());
            }
            parent[b.id] = b.output;
            let c = Arc::new(Control::default());
            c.set("gain", b.gain)?;
            c.set("mute", b.mute as u8 as f32)?;
            c.set("solo", b.solo as u8 as f32)?;
            m.buses.push(Bus {
                id: b.id,
                output: b.output,
                control: c,
                level: 0.,
                peak: 0.,
                room: Room::prepare(b.room)?,
            });
        }
        let mut depth = [0usize; LIMIT + 1];
        for (index, bus) in m.buses.iter().enumerate() {
            let mut at = bus.id;
            while at > 0 {
                if at > LIMIT || depth[index] >= LIMIT {
                    return Err("Every bus must reach Main without a loop.".into());
                }
                at = parent[at];
                depth[index] += 1;
            }
            m.order.push(index);
        }
        m.order.sort_by_key(|&i| std::cmp::Reverse(depth[i]));
        m.begin();
        Ok(m)
    }
    pub fn register(&self, controls: &mut Vec<Arc<Control>>) {
        controls.extend(self.buses.iter().map(|b| b.control.clone()));
    }
    fn exists(&self, id: usize) -> bool {
        id == 0 || self.buses.iter().any(|b| b.id == id)
    }
    pub fn begin(&mut self) {
        self.admitted[0] = !self.buses.iter().any(|b| b.control.solo.get() > 0.);
        for &index in self.order.iter().rev() {
            let b = &mut self.buses[index];
            self.admitted[b.id] = self.admitted[b.output] || b.control.solo.get() > 0.;
            b.level = if b.control.mute.get() > 0. {
                0.
            } else {
                b.control.gain.get()
            };
            b.peak = 0.;
        }
    }
    fn send(&mut self, id: usize, frame: [f32; 2], gain: f32) {
        if self.admitted[id] {
            self.sums[id][0] += frame[0] * gain;
            self.sums[id][1] += frame[1] * gain;
        }
    }
    pub fn finish(&mut self) -> [f32; 2] {
        for &index in &self.order {
            let b = &mut self.buses[index];
            let mut samples = std::mem::take(&mut self.sums[b.id]);
            if let Some(room) = &mut b.room {
                room.process(&mut samples);
            }
            for (to, v) in self.sums[b.output].iter_mut().zip(samples) {
                let s = v * b.level;
                *to += s;
                b.peak = b.peak.max(s.abs());
            }
        }
        std::mem::take(&mut self.sums[0])
    }
    pub fn end(&self) {
        for b in &self.buses {
            b.control.peak.peak(b.peak);
        }
    }
}

pub(super) struct Override(Value);
impl Default for Override {
    fn default() -> Self {
        let v = Value::default();
        v.set(RELEASE);
        Self(v)
    }
}
impl Override {
    pub fn set(&self, x: f32, lo: f32, hi: f32) -> Result<(), String> {
        if x != RELEASE && !(lo..=hi).contains(&x) {
            return Err("Value outside automation lane.".into());
        }
        self.0.set(x);
        Ok(())
    }
}
struct Lane {
    points: TimeCurve,
    held: f32,
    fade: f32,
}
impl Lane {
    fn prepare(
        points: Vec<[f64; 2]>,
        frame: u64,
        lo: f64,
        hi: f64,
    ) -> Result<Option<Self>, String> {
        if points.is_empty() {
            return Ok(None);
        }
        let mut lane = TimeCurve { points, next: 0 };
        lane.prepare(frame, lo, hi)?;
        Ok(Some(Self {
            points: lane,
            held: 0.,
            fade: 0.,
        }))
    }
    fn at(&mut self, time: u64, control: &Override) -> f32 {
        let value = control.0.get();
        let curve = self.points.at(time);
        if value != RELEASE {
            self.held = value;
            self.fade = 1.;
        } else if self.fade > 0. {
            self.fade = (self.fade - 1. / 3840.).max(0.);
        }
        curve + (self.held - curve) * self.fade
    }
}

pub(super) struct ChannelRoute {
    output: usize,
    sends: Vec<Send>,
    pan: Option<Lane>,
    trim: Option<Lane>,
    space: Option<Lane>,
    room: Option<Room>,
}
impl ChannelRoute {
    pub fn compile(route: Route, matrix: &Matrix, frame: u64) -> Result<Self, String> {
        let Route {
            output,
            mut sends,
            pan,
            trim,
            space,
        } = route;
        if !matrix.exists(output) || sends.len() > LIMIT {
            return Err("Invalid track output.".into());
        }
        let mut seen = [false; LIMIT + 1];
        seen[output] = true;
        for send in &mut sends {
            if send.bus == 0
                || !matrix.exists(send.bus)
                || seen[send.bus]
                || !(-60.0..=12.0).contains(&send.gain)
            {
                return Err("Invalid or duplicate send.".into());
            }
            seen[send.bus] = true;
            send.gain = 10f32.powf(send.gain / 20.);
        }
        let room = if space.is_empty() {
            None
        } else {
            Room::prepare(Some(RoomSettings {
                mix: 1.,
                decay: 1.5,
            }))?
        };
        Ok(Self {
            output,
            sends,
            room,
            pan: Lane::prepare(pan, frame, -1., 1.)?,
            trim: Lane::prepare(trim, frame, -36., 12.)?,
            space: Lane::prepare(space, frame, 0., 1.)?,
        })
    }
    pub fn process(
        &mut self,
        pair: &mut [f32; 2],
        frame: u64,
        control: &Control,
        mono: bool,
        audacity: bool,
        fader: [f32; 4],
    ) -> [f32; 4] {
        if let (Some(space), Some(room)) = (&mut self.space, &mut self.room) {
            room.mix = space.at(frame, &control.write[2]);
            room.process(pair);
        }
        if let Some(trim) = &mut self.trim {
            let gain = 10f32.powf(trim.at(frame, &control.write[1]) / 20.);
            pair[0] *= gain;
            pair[1] *= gain;
        }
        if let Some(pan) = &mut self.pan {
            balance(
                mono,
                pan.at(frame, &control.write[0]),
                control.gain.get(),
                audacity,
            )
        } else {
            fader
        }
    }
    pub fn route(&self, matrix: &mut Matrix, pre: [f32; 2], post: [f32; 2]) {
        matrix.send(self.output, post, 1.);
        for s in &self.sends {
            matrix.send(s.bus, if s.pre { pre } else { post }, s.gain);
        }
    }
}
