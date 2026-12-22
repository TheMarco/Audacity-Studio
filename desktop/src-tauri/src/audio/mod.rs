mod bounce;
use bounce::Bounce;
mod mix;
mod resample;
mod storage;
use cpal::{
    traits::{DeviceTrait, HostTrait, StreamTrait},
    Device, FromSample, Sample, SampleFormat, SizedSample, Stream, StreamConfig,
};
use mix::{Control, Mixer, Sources, Strip, Value};
use resample::{Converter, RATES};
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
use storage::{Channel, Upload};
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
    rate: u32,
    #[serde(rename = "inputChannel")]
    input_channel: u16,
    #[serde(rename = "outputChannel")]
    output_channel: u16,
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
        let describe=|d:Device,input:bool| {
            let name=d.name().ok()?;
            let ranges:Vec<_>=if input{d.supported_input_configs().ok().map(|it|it.collect())}
                else {d.supported_output_configs().ok().map(|it|it.collect())}.unwrap_or_default();
            let mut channels=std::collections::BTreeMap::new();
            for rate in RATES {
                if let Some(n)=ranges.iter().filter(|c|supports(c,rate)).map(|c|c.channels()).max(){
                    channels.insert(rate,n);
                }
            }
            Some(serde_json::json!({"name":name,"channels":channels}))
        };
        let inputs=host.input_devices().map_err(err)?.filter_map(|d|describe(d,true)).collect::<Vec<_>>();
        let outputs=host.output_devices().map_err(err)?.filter_map(|d|describe(d,false)).collect::<Vec<_>>();
        let default_in=host.default_input_device().and_then(|d|d.name().ok());
        let default_out=host.default_output_device().and_then(|d|d.name().ok());
        Ok(serde_json::json!({"inputs":inputs,"outputs":outputs,"host":host.id().name(),"input":default_in,"output":default_out}))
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
    let default = if input {
        dev.default_input_config()
    } else {
        dev.default_output_config()
    }
    .ok()
    .map(|c| c.sample_rate().0);
    let chosen = choose(&configs, input, p, default).ok_or_else(|| {
        let rate = if p.rate == 0 {
            "a supported sample rate".into()
        } else {
            format!("{} Hz", p.rate)
        };
        format!("No {kind} with the selected channels at {rate}. Check Audio Settings.")
    })?;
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
fn supports(c: &cpal::SupportedStreamConfigRange, rate: u32) -> bool {
    c.min_sample_rate().0 <= rate
        && c.max_sample_rate().0 >= rate
        && matches!(
            c.sample_format(),
            SampleFormat::F32 | SampleFormat::I16 | SampleFormat::I32 | SampleFormat::U16
        )
}
fn choose(
    configs: &[cpal::SupportedStreamConfigRange],
    input: bool,
    p: &Options,
    default: Option<u32>,
) -> Option<cpal::SupportedStreamConfig> {
    let offset = if input {
        p.input_channel
    } else {
        p.output_channel
    };
    let min_ch = offset.checked_add(if input && !p.stereo { 1 } else { 2 })?;
    let mut rates = RATES;
    rates.sort_by_key(|&r| Some(r) != default);
    for rate in rates {
        if p.rate != 0 && p.rate != rate {
            continue;
        }
        if let Some(c) = configs
            .iter()
            .filter(|c| c.channels() >= min_ch && supports(c, rate))
            .min_by_key(|c| (c.sample_format() != SampleFormat::F32, c.channels()))
        {
            return Some(c.with_sample_rate(cpal::SampleRate(rate)));
        }
    }
    None
}
enum Feed {
    Live(Mixer),
    Buffered(Consumer<Pair>),
}
struct Ahead {
    mixer: Mixer,
    queue: Producer<Pair>,
}
impl Ahead {
    fn fill(&mut self) -> Result<()> {
        let n = self.queue.slots();
        if n == 0 {
            return Ok(());
        }
        self.mixer.begin();
        for _ in 0..n {
            if self.queue.push(self.mixer.next()).is_err() {
                break;
            }
        }
        self.mixer.end();
        if self.mixer.failed() {
            return Err("Unable to read playback cache".into());
        }
        Ok(())
    }
    fn prepare(mixer: Mixer, capacity: usize) -> Result<(Feed, Option<Self>)> {
        if !mixer.needs_io() {
            return Ok((Feed::Live(mixer), None));
        }
        let (queue, rx) = RingBuffer::new(capacity);
        let mut producer = Self { queue, mixer };
        producer.fill()?;
        Ok((Feed::Buffered(rx), Some(producer)))
    }
}
struct Output {
    converter: Option<Converter>,
    offset: usize,
    hardware_rate: u32,
    hardware_frames: u64,

    state: Arc<State>,
    epoch: Instant,
    feed: Feed,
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
        if let Feed::Live(m) = &mut self.feed {
            m.begin()
        }
        for data in out.chunks_exact_mut(n) {
            let converted = loop {
                if let Some(src) = &mut self.converter {
                    if let Some(sample) = src.take() {
                        break sample;
                    }
                }
                let mut pair = match &mut self.feed {
                    Feed::Live(m) => m.next(),
                    Feed::Buffered(rx) => rx.pop().unwrap_or_else(|_| {
                        state.failed.store(true, Release);
                        [0.; 2]
                    }),
                };
                if let Some(sample) = self.monitoring.as_mut().and_then(|c| c.pop().ok()) {
                    pair[0] += sample[0];
                    pair[1] += sample[1];
                }
                for (i, x) in pair.iter_mut().enumerate() {
                    if !x.is_finite() {
                        *x = 0.
                    }
                    state.samples[self.cursor as usize % SCOPE][i].set(*x);
                }
                self.cursor += 1;
                if let Some(src) = &mut self.converter {
                    src.put(pair)
                } else {
                    break pair;
                }
            };
            if n > 2 {
                data.fill(T::EQUILIBRIUM)
            }
            for i in 0..2 {
                data[self.offset + i] = T::from_sample(converted[i].clamp(-1., 1.))
            }
            self.hardware_frames += 1;
        }
        if let Feed::Live(m) = &mut self.feed {
            m.end()
        }
        // The resampler looks ahead. Transport follows consumed hardware time.
        state.timing.frames.store(
            self.hardware_frames * RATE as u64 / self.hardware_rate as u64,
            Release,
        );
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
    converter: Option<Converter>,
    offset: usize,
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
        'input: for s in data.chunks_exact(n) {
            let l = s[self.offset].to_sample::<f32>();
            let r = if self.stereo {
                s[self.offset + 1].to_sample::<f32>()
            } else {
                l
            };
            peak = peak.max(l.abs()).max(r.abs());
            let mut direct = Some([l, r]);
            if let Some(src) = &mut self.converter {
                src.put([l, r])
            }
            while let Some(pair) = match &mut self.converter {
                Some(src) => src.take(),
                None => direct.take(),
            } {
                if self.recording.push(pair).is_err() {
                    self.state.failed.store(true, Release);
                    break 'input;
                }
                if let Some(tx) = &mut self.monitoring {
                    let _ = tx.push(pair);
                }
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
        let (dev, cfg, fmt) = $spec;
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
fn stream(
    plan: Plan,
    mixer: Mixer,
    state: Arc<State>,
    ready: mpsc::Sender<[u32; 2]>,
) -> Result<Vec<u8>> {
    let epoch = Instant::now();
    let (mut tx, rx) = if plan.record && plan.options.monitor {
        let (tx, rx) = RingBuffer::new(4096);
        (Some(tx), Some(rx))
    } else {
        (None, None)
    };
    let output_spec = device(false, &plan.options)?;
    let hardware_rate = output_spec.1.sample_rate.0;
    let mut input_rate = 0;
    let ahead_frames = match plan.options.buffer {
        0 => 8192,
        size => (size as usize * 4 * RATE as usize / hardware_rate as usize).max(2048),
    };
    let (feed, mut ahead) = Ahead::prepare(mixer, ahead_frames)?;
    let output = Output {
        converter: Converter::new(RATE, hardware_rate),
        hardware_rate,
        hardware_frames: 0,
        offset: plan.options.output_channel as usize,
        feed,
        state: state.clone(),
        epoch,
        monitoring: rx,
        cursor: 0,
    };
    let out = open_stream!(output, output_spec);
    let mut capture = None;
    if plan.record {
        let (take, recording) = Take::new(plan.options.stereo)?;
        let input_spec = device(true, &plan.options)?;
        input_rate = input_spec.1.sample_rate.0;
        let input = Input {
            converter: Converter::new(input_rate, RATE),
            offset: plan.options.input_channel as usize,
            recording,
            state: state.clone(),
            epoch,
            monitoring: tx.take(),
            first: true,
            stereo: plan.options.stereo,
        };
        let source = open_stream!(input, input_spec);
        source.play().map_err(err)?;
        capture = Some((source, take));
    }
    out.play().map_err(err)?;
    ready.send([hardware_rate, input_rate]).map_err(err)?;
    while !state.stop.load(Acquire) && !state.failed.load(Acquire) {
        if let Some(a) = &mut ahead {
            if a.fill().is_err() {
                state.failed.store(true, Release);
                break;
            }
        }
        if let Some((_, take)) = &mut capture {
            take.drain()?
        }
        thread::park_timeout(Duration::from_millis(if ahead.is_some() {
            4
        } else if capture.is_some() {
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
    upload: Option<Upload>,
    bounce: Option<Bounce>,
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
        .insert(id, Arc::new(Channel::Memory(pcm)));
    Ok(())
}
#[tauri::command]
pub async fn audio_part(audio: tauri::State<'_, Audio>, request: Request<'_>) -> Result<()> {
    let InvokeBody::Raw(bytes) = request.body() else {
        return Err("Expected audio bytes".into());
    };
    if bytes.len() < 16 {
        return Err("Incomplete audio block".into());
    }
    let read = |i: usize| u32::from_le_bytes(bytes[i..i + 4].try_into().unwrap());
    let id = read(0);
    let mut state = audio.0.lock().map_err(err)?;
    if let Some(channel) = Upload::append(
        &mut state.upload,
        id,
        read(4) as usize,
        read(8) as usize,
        &bytes[12..],
    )? {
        state.sources.insert(id, Arc::new(channel));
    }
    Ok(())
}
#[tauri::command]
pub async fn audio_release(audio: tauri::State<'_, Audio>, keep: Vec<u32>) -> Result<()> {
    let live = keep.into_iter().collect::<std::collections::HashSet<_>>();
    let mut b = audio.0.lock().map_err(err)?;
    b.upload = None;
    b.sources.retain(|k, _| live.contains(k));
    Ok(())
}
#[tauri::command]
pub async fn audio_mix_begin(
    audio: tauri::State<'_, Audio>,
    mut plan: Plan,
    rate: u32,
    bits: u16,
) -> Result<()> {
    let mut b = audio.0.lock().map_err(err)?;
    let length = plan
        .until
        .checked_sub(plan.frame)
        .ok_or("Invalid render range")?;
    let mixer = Mixer::new(&mut plan, &b.sources)?;
    b.bounce = Some(Bounce::new(mixer, length, rate, bits)?);
    Ok(())
}
#[tauri::command]
pub async fn audio_mix_read(audio: tauri::State<'_, Audio>) -> Result<Response> {
    let mut b = audio.0.lock().map_err(err)?;
    b.bounce
        .as_mut()
        .ok_or("Start a render first")?
        .block()
        .map(Response::new)
}
#[tauri::command]
pub async fn audio_mix_end(audio: tauri::State<'_, Audio>) -> Result<()> {
    audio.0.lock().map_err(err)?.bounce = None;
    Ok(())
}
#[tauri::command]
pub async fn audio_start(audio: tauri::State<'_, Audio>, mut plan: Plan) -> Result<[u32; 2]> {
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
    let Ok(rates) = rx.recv() else {
        return worker
            .join()
            .map_err(|_| "Audio thread stopped")?
            .and_then(|_| Err("Audio stopped before startup".into()));
    };
    b.active = Some(Active { state, worker });
    Ok(rates)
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
        let sources = Sources::from([
            (1, Arc::new(Channel::Memory(pcm))),
            (2, Arc::new(Channel::Memory(vec![-0.2; 8]))),
        ]);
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
            converter: None,
            offset: 0,
            state: state.clone(),
            epoch,
            recording,
            monitoring: Some(tx),
            first: true,
            stereo: true,
        };
        let mut out = Output {
            converter: None,
            offset: 0,
            hardware_rate: RATE,
            hardware_frames: 0,
            state: state.clone(),
            epoch,
            feed: Feed::Live(mixer),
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
    #[test]
    fn device_selection_prefers_default_and_honors_routing() {
        let range = |n, min, max| {
            cpal::SupportedStreamConfigRange::new(
                n,
                cpal::SampleRate(min),
                cpal::SampleRate(max),
                cpal::SupportedBufferSize::Unknown,
                SampleFormat::F32,
            )
        };
        let devices = [range(2, 44100, 96000), range(4, 44100, 44100)];
        let mut p = Options::default();
        assert_eq!(
            choose(&devices, false, &p, Some(96000))
                .unwrap()
                .sample_rate()
                .0,
            96000
        );
        p.output_channel = 2;
        let cfg = choose(&devices, false, &p, None).unwrap();
        assert_eq!((cfg.channels(), cfg.sample_rate().0), (4, 44100));
        p.rate = 96000;
        assert!(choose(&devices, false, &p, None).is_none());
        p.input_channel = 1;
        assert!(choose(&devices, true, &p, None).is_some());
        p.stereo = true;
        assert!(choose(&devices, true, &p, None).is_none());
    }
    #[test]
    fn routes_input_three_and_live_output_three_four_with_different_rates() {
        let (_, mixer) = setup(json!([]), 0, 0, vec![0.; 8]);
        let state = Arc::new(State::new(vec![]));
        let (take, recording) = Take::new(false).unwrap();
        let (tx, rx) = RingBuffer::new(8192);
        let epoch = Instant::now();
        let mut input = Input {
            state: state.clone(),
            epoch,
            recording,
            monitoring: Some(tx),
            first: true,
            stereo: false,
            converter: Converter::new(44100, RATE),
            offset: 2,
        };
        let mut out = Output {
            state: state.clone(),
            epoch,
            feed: Feed::Live(mixer),
            monitoring: Some(rx),
            cursor: 0,
            hardware_frames: 0,
            hardware_rate: 96000,
            converter: Converter::new(RATE, 96000),
            offset: 2,
        };
        for _ in 0..10 {
            input.callback(&[0.1f32, -0.2, 0.5, -0.7].repeat(441), 4, Duration::ZERO)
        }
        let mut buf = vec![1f32; 4 * 8000];
        for chunk in buf.chunks_mut(4 * 317) {
            out.callback(chunk, 4, Duration::ZERO)
        }
        assert_eq!(state.timing.frames.load(Acquire), 4000);
        for frame in buf.chunks_exact(4).skip(1000) {
            assert_eq!(frame[0..2], [0., 0.]);
            assert!((frame[2] - 0.5).abs() < 1e-5 && frame[2] == frame[3]);
        }
        state.timing.input.store(0, Release);
        state.timing.output.store(0, Release);
        let buf = take.finish(&state, 0).unwrap();
        assert!((4700..=4800).contains(&((buf.len() - 12) / 4)));
    }
    fn disk_mixer(n: usize) -> Mixer {
        let mut t = track(&[1, 1]);
        t["clips"] =
            json!([{"at":1500,"start":200,"frames":n-1500},{"at":4000,"start":0,"frames":1800}]);
        t["rack"] = json!([[0.5, 0., 0., 0., 0.]]);
        let mut p: Plan = serde_json::from_value(
            json!({"tracks":[t],"frame":0,"until":n,"master":[[0.5,0.,0.,0.,0.]]}),
        )
        .unwrap();
        let bytes = vec![0.5f32.to_le_bytes(); n].concat();
        let disk = Upload::append(&mut None, 1, 0, n, &bytes).unwrap().unwrap();
        Mixer::new(&mut p, &Sources::from([(1, Arc::new(disk))])).unwrap()
    }
    #[test]
    fn read_ahead_handles_seeks_overlap_and_both_racks() {
        let mixer = disk_mixer(180000);
        let (Feed::Buffered(mut rx), Some(mut producer)) = Ahead::prepare(mixer, 2048).unwrap()
        else {
            panic!("Expected a disk source")
        };
        for n in 0..180010 {
            if n % 311 == 0 {
                producer.fill().unwrap()
            }
            let expected = match n {
                0..1500 | 180000.. => 0.,
                4000..5800 => 0.25,
                _ => 0.125,
            };
            assert_eq!(rx.pop().unwrap(), [expected; 2]);
        }
    }
    #[test]
    fn disk_bounce_preserves_gaps_headers_and_samples_across_blocks() {
        for rate in [44100, 48000, 88200, 96000] {
            for bits in [16, 24, 32] {
                let frames = rate as usize * 3;
                let stride = bits as usize / 4;
                let mut wave = Bounce::new(disk_mixer(144000), 144000, rate, bits).unwrap();
                let mut bytes = Vec::new();
                loop {
                    let block = wave.block().unwrap();
                    if block.len() == 4 {
                        break;
                    }
                    bytes.extend_from_slice(&block[4..]);
                }
                assert_eq!(bytes.len(), 44 + frames * stride);
                assert_eq!(&bytes[24..28], &rate.to_le_bytes());
                assert_eq!(&bytes[34..36], &bits.to_le_bytes());
                assert_eq!(&bytes[40..44], &((frames * stride) as u32).to_le_bytes());
                let value = |i: usize| {
                    let off = 44 + stride * i;
                    let mut b = [0u8; 4];
                    b[..stride / 2].copy_from_slice(&bytes[off..off + stride / 2]);
                    if bits == 32 {
                        f32::from_le_bytes(b)
                    } else {
                        u32::from_le_bytes(b) as f32 / (1u32 << (bits - 1)) as f32
                    }
                };
                assert_eq!(value(128), 0.);
                for i in [65535, 65536, 65537, 131072] {
                    assert!((value(i) - 0.125).abs() < 1e-5)
                }
            }
        }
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
        // Request a non-project device rate for both directions on the CI
        // interface. The isolated Pulse sink itself runs at 48 kHz.
        plan.options.rate = 44100;
        let state = Arc::new(State::new(mixer.controls.clone()));
        let shared = state.clone();
        let (tx, rx) = mpsc::channel();
        let handle = thread::spawn(move || stream(plan, mixer, shared, tx));
        if let Ok(rates) = rx.recv() {
            assert_eq!(rates, [44100, 44100]);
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
