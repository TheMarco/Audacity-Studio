mod mix;
use cpal::{
    traits::{DeviceTrait, HostTrait, StreamTrait},
    Device, FromSample, Sample, SampleFormat, SizedSample, Stream, StreamConfig,
};
use mix::{Control, Mixer, Sources, Strip, Value};
use rtrb::{Consumer, Producer, RingBuffer};
use serde::Deserialize;
use std::{
    io::{BufWriter, Read, Seek, Write},
    sync::{
        atomic::{
            AtomicBool, AtomicI64, AtomicU64,
            Ordering::{Acquire, Relaxed, Release},
        },
        mpsc, Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
use tauri::ipc::{InvokeBody, Request, Response};
const RATE: u32 = 48000;
const SCOPE: usize = 1024;
type Pair = [f32; 2];
type Result<T> = std::result::Result<T, String>;
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

#[derive(Deserialize)]
pub struct Plan {
    frame: u64,
    until: u64,
    tracks: Vec<Strip>,
    #[serde(default)]
    master: Vec<[f64; 5]>,
    #[serde(default)]
    options: Options,
    #[serde(default)]
    record: bool,
}
#[derive(Deserialize, Default)]
#[serde(default)]
struct Options {
    input: String,
    output: String,
    buffer: u32,
    stereo: bool,
    monitor: bool,
    correction: i32,
}
#[derive(Default)]
struct Timing {
    // Both devices may expose unrelated epochs. Measure first sample times
    // relative to the same monotonic clock using each driver's own latency.
    output: AtomicI64,
    input: AtomicI64,
    frames: AtomicU64,
}
fn frames(d: Duration) -> i64 {
    (d.as_secs_f64() * RATE as f64).round() as i64
}
struct State {
    timing: Timing,
    strips: Vec<Arc<Control>>,
    samples: Vec<[Value; 2]>,
    input_peak: Value,
    stop: AtomicBool,
    failed: AtomicBool,
}
impl State {
    fn new(strips: Vec<Arc<Control>>) -> Self {
        Self {
            timing: Default::default(),
            strips,
            samples: (0..SCOPE).map(|_| Default::default()).collect(),
            input_peak: Default::default(),
            stop: AtomicBool::new(false),
            failed: AtomicBool::new(false),
        }
    }
    fn snapshot(&self) -> Response {
        let end = self.timing.frames.load(Acquire);
        let mut b = Vec::with_capacity((4 + SCOPE * 2 + self.strips.len()) * 4);
        b.extend(end.to_le_bytes());
        b.extend(self.input_peak.take().to_le_bytes());
        b.extend((self.failed.load(Relaxed) as u32).to_le_bytes());
        for i in 0..SCOPE {
            let pair = &self.samples[(end as usize + i) % SCOPE];
            for v in pair {
                b.extend(v.get().to_le_bytes())
            }
        }
        for c in &self.strips {
            b.extend(c.peak.take().to_le_bytes())
        }
        Response::new(b)
    }
}

#[tauri::command]
pub async fn audio_devices() -> Result<serde_json::Value> {
    tauri::async_runtime::spawn_blocking(|| {
        let host = cpal::default_host();
        let inputs = host
            .input_devices()
            .map_err(err)?
            .filter_map(|d| d.name().ok())
            .collect::<Vec<_>>();
        let outputs = host
            .output_devices()
            .map_err(err)?
            .filter_map(|d| d.name().ok())
            .collect::<Vec<_>>();
        Ok(serde_json::json!({"inputs":inputs,"outputs":outputs,"host":host.id().name()}))
    })
    .await
    .map_err(err)?
}

fn device(input: bool, p: &Options) -> Result<(Device, StreamConfig, SampleFormat)> {
    let host = cpal::default_host();
    let name = if input { &p.input } else { &p.output };
    let kind = if input { "input" } else { "output" };
    let dev = if name.is_empty() {
        if input {
            host.default_input_device()
        } else {
            host.default_output_device()
        }
    } else if input {
        host.input_devices()
            .map_err(err)?
            .find(|d| d.name().ok().as_ref() == Some(name))
    } else {
        host.output_devices()
            .map_err(err)?
            .find(|d| d.name().ok().as_ref() == Some(name))
    }
    .ok_or_else(|| format!("No {kind} device. Check Audio Settings."))?;
    let configs: Vec<_> = if input {
        dev.supported_input_configs().map_err(err)?.collect()
    } else {
        dev.supported_output_configs().map_err(err)?.collect()
    };
    let min_ch = if input && !p.stereo { 1 } else { 2 };
    let chosen=configs.into_iter()
        .filter(|c|c.channels()>=min_ch && c.min_sample_rate().0<=RATE && c.max_sample_rate().0>=RATE)
        .filter(|c|matches!(c.sample_format(), SampleFormat::F32|SampleFormat::I16|SampleFormat::I32|SampleFormat::U16))
        .min_by_key(|c|(c.sample_format()!=SampleFormat::F32,c.channels()))
        .ok_or_else(||format!("Choose a 48 kHz {kind} device with at least {min_ch} channel(s) in Audio Settings."))?
        .with_sample_rate(cpal::SampleRate(RATE));
    let mut cfg = chosen.config();
    if p.buffer != 0 {
        if ![64, 128, 256, 512, 1024, 2048].contains(&p.buffer) {
            return Err("Invalid audio buffer".into());
        }
        if let cpal::SupportedBufferSize::Range { min, max } = chosen.buffer_size() {
            if p.buffer < *min || p.buffer > *max {
                return Err(format!(
                    "Select Auto or a buffer of {min}–{max} frames for this {kind}."
                ));
            }
        }
        cfg.buffer_size = cpal::BufferSize::Fixed(p.buffer);
    }
    Ok((dev, cfg, chosen.sample_format()))
}
struct Output {
    state: Arc<State>,
    epoch: Instant,
    mixer: Mixer,
    monitoring: Option<Consumer<Pair>>,
    cursor: u64,
}
impl Output {
    fn callback<T: Sample + FromSample<f32>>(&mut self, out: &mut [T], n: usize, delay: Duration) {
        let state = &self.state;
        if self.cursor == 0 {
            state
                .timing
                .output
                .store(frames(self.epoch.elapsed() + delay), Release)
        }
        self.mixer.begin();
        for data in out.chunks_exact_mut(n) {
            let mut pair = self.mixer.next();
            if let Some(sample) = self.monitoring.as_mut().and_then(|c| c.pop().ok()) {
                pair[0] += sample[0];
                pair[1] += sample[1];
            }
            for i in 0..2 {
                let x = if pair[i].is_finite() { pair[i] } else { 0. };
                state.samples[self.cursor as usize % SCOPE][i].set(x);
                data[i] = T::from_sample(x.clamp(-1., 1.));
            }
            data[2..].fill(T::EQUILIBRIUM);
            self.cursor += 1;
        }
        self.mixer.end();
        state.timing.frames.store(self.cursor, Release);
    }
    fn stream<T: SizedSample + FromSample<f32>>(
        mut self,
        d: &Device,
        c: &StreamConfig,
    ) -> Result<Stream> {
        let n = c.channels as usize;
        let state = self.state.clone();
        d.build_output_stream(
            c,
            move |out: &mut [T], info| {
                let ts = info.timestamp();
                self.callback(
                    out,
                    n,
                    ts.playback.duration_since(&ts.callback).unwrap_or_default(),
                );
            },
            move |_| state.failed.store(true, Release),
            None,
        )
        .map_err(err)
    }
}
struct Input {
    state: Arc<State>,
    epoch: Instant,
    recording: Producer<Pair>,
    monitoring: Option<Producer<Pair>>,
    first: bool,
    stereo: bool,
}
impl Input {
    fn callback<T: Sample>(&mut self, data: &[T], n: usize, delay: Duration)
    where
        f32: FromSample<T>,
    {
        if self.first && !data.is_empty() {
            self.first = false;
            self.state
                .timing
                .input
                .store(frames(self.epoch.elapsed()) - frames(delay), Release);
        }
        let mut peak: f32 = 0.;
        for s in data.chunks_exact(n) {
            let l = s[0].to_sample::<f32>();
            let r = if self.stereo {
                s[1].to_sample::<f32>()
            } else {
                l
            };
            peak = peak.max(l.abs()).max(r.abs());
            if self.recording.push([l, r]).is_err() {
                self.state.failed.store(true, Release);
                break;
            }
            if let Some(tx) = &mut self.monitoring {
                let _ = tx.push([l, r]);
            }
        }
        self.state.input_peak.peak(peak);
    }
    fn stream<T: SizedSample>(mut self, d: &Device, c: &StreamConfig) -> Result<Stream>
    where
        f32: FromSample<T>,
    {
        let n = c.channels as usize;
        let state = self.state.clone();
        d.build_input_stream(
            c,
            move |data: &[T], info| {
                let ts = info.timestamp();
                self.callback(
                    data,
                    n,
                    ts.callback.duration_since(&ts.capture).unwrap_or_default(),
                )
            },
            move |_| state.failed.store(true, Release),
            None,
        )
        .map_err(err)
    }
}
macro_rules! open_stream {
    ($io:ident,$spec:expr) => {{
        let (dev, cfg, fmt) = $spec?;
        match fmt {
            SampleFormat::F32 => $io.stream::<f32>(&dev, &cfg),
            SampleFormat::I16 => $io.stream::<i16>(&dev, &cfg),
            SampleFormat::I32 => $io.stream::<i32>(&dev, &cfg),
            SampleFormat::U16 => $io.stream::<u16>(&dev, &cfg),
            _ => Err("Unsupported device sample format".into()),
        }?
    }};
}

// A bounded lock-free queue feeds a temporary file on the owner thread.
// The driver callbacks never wait for disk or the webview.
struct Take {
    rx: Consumer<Pair>,
    file: BufWriter<std::fs::File>,
    channels: usize,
    frame_count: usize,
}
impl Take {
    fn new(stereo: bool) -> Result<(Self, Producer<Pair>)> {
        let (tx, rx) = RingBuffer::new(RATE as usize * 3);
        Ok((
            Self {
                rx,
                file: BufWriter::with_capacity(65536, tempfile::tempfile().map_err(err)?),
                channels: if stereo { 2 } else { 1 },
                frame_count: 0,
            },
            tx,
        ))
    }
    fn drain(&mut self) -> Result<()> {
        while let Ok(pair) = self.rx.pop() {
            for x in &pair[..self.channels] {
                self.file.write_all(&x.to_le_bytes()).map_err(err)?
            }
            self.frame_count += 1;
        }
        Ok(())
    }
    fn finish(mut self, state: &State, correction: i32) -> Result<Vec<u8>> {
        self.drain()?;
        let t = &state.timing;
        let offset = t.input.load(Acquire) - t.output.load(Acquire) - i64::from(correction) * 48;
        if self.frame_count == 0 || t.frames.load(Acquire) == 0 {
            return Err("No input received. Check the microphone and audio device.".into());
        }
        let skip = (-offset).max(0) as usize;
        if skip >= self.frame_count {
            return Err("Recording shorter than the input latency. Try a longer take.".into());
        }
        let mut f = self.file.into_inner().map_err(err)?;
        f.seek(std::io::SeekFrom::Start((skip * self.channels * 4) as u64))
            .map_err(err)?;
        let mut data = Vec::new();
        data.extend((self.channels as u32).to_le_bytes());
        data.extend((offset.max(0) as u32).to_le_bytes());
        data.extend((state.failed.load(Acquire) as u32).to_le_bytes());
        f.read_to_end(&mut data).map_err(err)?;
        Ok(data)
    }
}
fn stream(plan: Plan, mixer: Mixer, state: Arc<State>, ready: mpsc::Sender<()>) -> Result<Vec<u8>> {
    let epoch = Instant::now();
    let (mut tx, rx) = if plan.record && plan.options.monitor {
        let (tx, rx) = RingBuffer::new(4096);
        (Some(tx), Some(rx))
    } else {
        (None, None)
    };
    let output = Output {
        mixer,
        state: state.clone(),
        epoch,
        monitoring: rx,
        cursor: 0,
    };
    let out = open_stream!(output, device(false, &plan.options));
    let mut capture = None;
    if plan.record {
        let (take, recording) = Take::new(plan.options.stereo)?;
        let input = Input {
            recording,
            state: state.clone(),
            epoch,
            monitoring: tx.take(),
            first: true,
            stereo: plan.options.stereo,
        };
        let source = open_stream!(input, device(true, &plan.options));
        source.play().map_err(err)?;
        capture = Some((source, take));
    }
    out.play().map_err(err)?;
    ready.send(()).map_err(err)?;
    while !state.stop.load(Acquire) && !state.failed.load(Acquire) {
        if let Some((_, take)) = &mut capture {
            take.drain()?
        }
        thread::park_timeout(Duration::from_millis(if capture.is_some() {
            10
        } else {
            100
        }));
    }
    drop(out);
    if let Some((source, take)) = capture {
        drop(source);
        take.finish(&state, plan.options.correction)
    } else {
        Ok(vec![])
    }
}
struct Active {
    state: Arc<State>,
    worker: thread::JoinHandle<Result<Vec<u8>>>,
}
impl Active {
    fn finish(self) -> Result<Vec<u8>> {
        self.state.stop.store(true, Release);
        self.worker.thread().unpark();
        self.worker
            .join()
            .map_err(|_| "The audio thread stopped unexpectedly")?
    }
}
#[derive(Default)]
struct Backend {
    sources: Sources,
    active: Option<Active>,
}
impl Drop for Backend {
    fn drop(&mut self) {
        if let Some(a) = self.active.take() {
            let _ = a.finish();
        }
    }
}
#[derive(Default)]
pub struct Audio(Mutex<Backend>);
#[tauri::command]
pub async fn audio_source(audio: tauri::State<'_, Audio>, request: Request<'_>) -> Result<()> {
    let InvokeBody::Raw(bytes) = request.body() else {
        return Err("Expected a PCM buffer".into());
    };
    if bytes.len() < 8 || bytes.len() % 4 != 0 {
        return Err("Incomplete audio samples".into());
    }
    let id = u32::from_le_bytes(bytes[..4].try_into().unwrap());
    let pcm = bytes[4..]
        .chunks_exact(4)
        .map(|s| f32::from_le_bytes(s.try_into().unwrap()))
        .collect::<Vec<_>>();
    if pcm.iter().any(|s| !s.is_finite()) {
        return Err("Invalid audio samples".into());
    }
    audio
        .0
        .lock()
        .map_err(err)?
        .sources
        .insert(id, Arc::new(pcm));
    Ok(())
}
#[tauri::command]
pub async fn audio_release(audio: tauri::State<'_, Audio>, keep: Vec<u32>) -> Result<()> {
    let live = keep.into_iter().collect::<std::collections::HashSet<_>>();
    audio
        .0
        .lock()
        .map_err(err)?
        .sources
        .retain(|k, _| live.contains(k));
    Ok(())
}
#[tauri::command]
pub async fn audio_start(audio: tauri::State<'_, Audio>, mut plan: Plan) -> Result<()> {
    let mut b = audio.0.lock().map_err(err)?;
    if b.active.is_some() {
        return Err("Audio already running".into());
    }
    let mixer = Mixer::new(&mut plan, &b.sources)?;
    let state = Arc::new(State::new(mixer.controls.clone()));
    let shared = state.clone();
    let (tx, rx) = mpsc::channel();
    let worker = thread::Builder::new()
        .name("Studio audio".into())
        .spawn(move || {
            let r = stream(plan, mixer, shared.clone(), tx);
            if r.is_err() {
                shared.failed.store(true, Release);
            }
            r
        })
        .map_err(err)?;
    if rx.recv().is_err() {
        return worker
            .join()
            .map_err(|_| "Audio thread stopped")?
            .map(|_| ());
    }
    b.active = Some(Active { state, worker });
    Ok(())
}
#[tauri::command]
pub async fn audio_status(audio: tauri::State<'_, Audio>) -> Result<Response> {
    let b = audio.0.lock().map_err(err)?;
    let active = b.active.as_ref().ok_or("Audio stopped")?;
    Ok(active.state.snapshot())
}
#[tauri::command]
pub fn audio_adjust(
    audio: tauri::State<'_, Audio>,
    index: usize,
    key: String,
    value: f32,
) -> Result<()> {
    let b = audio.0.lock().map_err(err)?;
    if let Some(a) = &b.active {
        if let Some(c) = a.state.strips.get(index) {
            c.set(&key, value)?;
        }
    }
    Ok(())
}
#[tauri::command]
pub async fn audio_stop(audio: tauri::State<'_, Audio>) -> Result<Response> {
    let active = audio.0.lock().map_err(err)?.active.take();
    if let Some(a) = active {
        a.finish().map(Response::new)
    } else {
        Ok(Response::new(vec![]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn track(ids: &[u32]) -> serde_json::Value {
        json!({"channels":ids,"clips":[{"at":0,"start":0,"frames":8}],"gain":0,"pan":0,"low":0,"high":0,"solo":false,"mute":false})
    }
    fn setup(tracks: serde_json::Value, start: u64, end: u64, pcm: Vec<f32>) -> (Plan, Mixer) {
        let mut p: Plan =
            serde_json::from_value(json!({"tracks":tracks,"frame":start,"until":end})).unwrap();
        let sources = Sources::from([(1, Arc::new(pcm)), (2, Arc::new(vec![-0.2; 8]))]);
        let m = Mixer::new(&mut p, &sources).unwrap();
        (p, m)
    }
    #[test]
    fn seek_into_fade_overlap_solo_and_exclusive_range_end() {
        let mut a = track(&[1, 2]);
        a["solo"] = json!(true);
        a["clips"] = json!([{"at":4,"start":0,"frames":8,"curve":[[0,0],[0.5,1],[1,0]]},{"at":9,"start":2,"frames":2}]);
        let (_, mut m) = setup(json!([a, track(&[1])]), 6, 11, vec![0.4; 8]);
        m.begin();
        for level in [0.5, 0.75, 1.0, 1.75, 1.5, 0., 0.] {
            let [l, r] = m.next();
            assert!((l - 0.4 * level).abs() < 1e-6 && (r + 0.2 * level).abs() < 1e-6);
        }
        m.end();
        assert!((m.controls[0].peak.take() - 0.7).abs() < 1e-6);
        assert_eq!(m.controls[1].peak.take(), 0.);
    }
    #[test]
    fn mono_pan_gap_eq_and_live_fader() {
        let mut a = track(&[1]);
        a["clips"] = json!([{"at":5,"start":0,"frames":8192}]);
        a["low"] = json!(6.0);
        let (_, mut m) = setup(json!([a]), 0, 8200, vec![0.25; 8192]);
        m.begin();
        for _ in 0..5 {
            assert_eq!(m.next(), [0., 0.])
        }
        for _ in 0..3000 {
            m.next();
        }
        let [l, r] = m.next();
        assert!((l - 0.352716).abs() < 0.0001 && l == r);
        m.controls[0].set("pan", -1.).unwrap();
        m.controls[0].set("gain", -6.).unwrap();
        m.begin();
        for _ in 0..5000 {
            m.next();
        }
        let [l, r] = m.next();
        assert!((l - 0.25).abs() < 0.001 && r.abs() < 0.001);
    }
    #[test]
    fn timed_stereo_capture_and_monitor_are_independent_of_playback() {
        let (_, mixer) = setup(json!([track(&[1, 2])]), 3, 8, vec![0.4; 8]);
        let state = Arc::new(State::new(mixer.controls.clone()));
        let (take, recording) = Take::new(true).unwrap();
        let (tx, rx) = RingBuffer::new(10);
        let epoch = Instant::now();
        let mut input = Input {
            state: state.clone(),
            epoch,
            recording,
            monitoring: Some(tx),
            first: true,
            stereo: true,
        };
        let mut out = Output {
            state: state.clone(),
            epoch,
            mixer,
            monitoring: Some(rx),
            cursor: 0,
        };
        input.callback(&[0i16, 0, 8192, -8192, 16384, -16384], 2, Duration::ZERO);
        let mut buf = [0f32; 6];
        out.callback(&mut buf, 2, Duration::ZERO);
        assert!((buf[2] - 0.65).abs() < 1e-5 && (buf[3] + 0.45).abs() < 1e-5);
        state.timing.input.store(500, Release);
        state.timing.output.store(501, Release);
        let bytes = take.finish(&state, 0).unwrap();
        assert_eq!(bytes.len(), 12 + 16);
        assert_eq!(bytes[12..16], 0.25f32.to_le_bytes());
        assert_eq!(bytes[16..20], (-0.25f32).to_le_bytes());
        assert_eq!(state.input_peak.get(), 0.5);
    }
    #[test]
    fn late_mono_input_and_manual_correction() {
        let state = State::new(vec![]);
        let (take, mut tx) = Take::new(false).unwrap();
        tx.push([0.5, 0.75]).unwrap();
        state.timing.frames.store(100, Release);
        state.timing.input.store(120, Release);
        state.timing.output.store(10, Release);
        let bytes = take.finish(&state, 2).unwrap();
        assert_eq!(bytes[4..8], 14u32.to_le_bytes());
        assert_eq!(bytes.len(), 16);
    }
    // Only invoked explicitly by the Linux workflow with its isolated virtual
    // PulseAudio sink and monitor. Normal tests never open the microphone.
    #[cfg(target_os = "linux")]
    #[test]
    #[ignore]
    fn virtual_duplex() {
        assert_eq!(
            std::env::var("PULSE_SOURCE").as_deref(),
            Ok("studio_ci.monitor")
        );
        let mut t = track(&[1]);
        t["clips"][0]["frames"] = json!(RATE * 4);
        let pcm = (0..RATE * 4)
            .map(|i| 0.4 * (i as f32 * 440. * std::f32::consts::TAU / RATE as f32).sin())
            .collect();
        let (mut plan, mixer) = setup(json!([t]), 0, (RATE * 4).into(), pcm);
        plan.record = true;
        let state = Arc::new(State::new(mixer.controls.clone()));
        let shared = state.clone();
        let (tx, rx) = mpsc::channel();
        let handle = thread::spawn(move || stream(plan, mixer, shared, tx));
        if rx.recv().is_ok() {
            thread::sleep(Duration::from_secs(3));
        }
        let bytes = Active {
            worker: handle,
            state,
        }
        .finish()
        .unwrap();
        let take = bytes[12..]
            .chunks_exact(4)
            .map(|s| f32::from_le_bytes(s.try_into().unwrap()))
            .collect::<Vec<_>>();
        let crossings = take.windows(2).filter(|w| w[0] <= 0. && w[1] > 0.).count();
        assert!(
            take.len() > 24000 && crossings > 160,
            "Loopback has {} samples, {} crossings",
            take.len(),
            crossings
        );
    }
}
