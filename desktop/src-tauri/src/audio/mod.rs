mod bounce;
mod click;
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
    buses: Vec<mix::BusPlan>,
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
    #[serde(rename = "captureSources")]
    capture_sources: Vec<u16>,
    #[serde(rename = "captureLimit")]
    capture_limit: u64,
    punch: Option<PassClock>,
    #[serde(rename = "outputChannel")]
    output_channel: u16,
    stereo: bool,
    monitor: bool,
    fold: bool,
    dim: bool,
    correction: i32,
    shuttle: i8,
    click: Option<click::Plan>,
}
// The backing audio has already been repeated in the guide. Read its
// automation and the headphone click at the original project positions.
#[derive(Clone, Copy, Deserialize)]
struct PassClock {
    from: u64,
    frames: u64,
    passes: u64,
}
impl PassClock {
    fn valid(self, plan: &Plan) -> bool {
        let max = u64::from(RATE) * 86400;
        plan.record
            && (1..=16).contains(&self.passes)
            && (1..=max).contains(&self.frames)
            && self.from >= plan.frame
            && self.from <= max
            && self.from + self.frames * self.passes <= plan.until
            && plan.until <= max
    }
    fn position(self, frame: u64) -> u64 {
        let pass = (frame.saturating_sub(self.from) / self.frames).min(self.passes - 1);
        frame - pass * self.frames
    }
}

#[derive(Default)]
struct Timing {
    waiting_for_input: AtomicBool,
    estimated: AtomicBool,
    // Both devices may expose unrelated epochs. Measure first sample times
    // relative to the same monotonic clock using each driver's own latency.
    output: AtomicI64,
    input: AtomicI64,
    frames: AtomicU64,
    // Nonzero only after output stalls while a separate input is still
    // capturing. Never resume a backing track several seconds out of sync.
    input_only: AtomicU64,
}
impl Timing {
    fn follow_input(&self, captured: u64) {
        let played = self.frames.load(Acquire);
        let offset = if played == 0 {
            0
        } else {
            self.input.load(Acquire) - self.output.load(Acquire)
        };
        self.input_only.store(
            captured.saturating_add_signed(offset).max(played).max(1),
            Release,
        );
    }
    // On Linux an ALSA/Pulse monitor waking from idle can count time spent
    // asleep as queued input. Trimming by that delay can remove the first
    // beat of an overdub. CPAL 0.15 requests a 100 ms ALSA buffer on Auto.
    fn alsa_input_delay(&self, reported: Duration, block: Duration, buffer: Duration) -> Duration {
        // A nonempty capture block cannot have zero elapsed time. Some
        // Pulse monitors return zero for both clocks on the first callback.
        if reported.is_zero() || reported > block + buffer.max(Duration::from_millis(50)) {
            self.estimated.store(true, Release);
            block
        } else {
            reported
        }
    }
    fn alsa_output_delay(&self, reported: Duration, block: Duration, buffer: Duration) -> Duration {
        if self.estimated.load(Acquire) {
            // The new callback's frames aren't already in the playback queue.
            let queued = buffer.saturating_sub(block);
            if reported.is_zero() {
                queued
            } else {
                reported.min(queued)
            }
        } else {
            reported
        }
    }
}
fn buffer_duration(c: &StreamConfig) -> Duration {
    match c.buffer_size {
        cpal::BufferSize::Default => Duration::from_millis(100),
        cpal::BufferSize::Fixed(size) => {
            Duration::from_secs_f64(size as f64 / c.sample_rate.0 as f64)
        }
    }
}
fn frames(d: Duration) -> i64 {
    (d.as_secs_f64() * RATE as f64).round() as i64
}
struct State {
    timing: Timing,
    click: Option<click::Click>,
    capture_limit: u64,
    completed: AtomicBool,
    strips: Vec<Arc<Control>>,
    samples: Vec<[Value; 2]>,
    input_peak: Value,
    input_meters: Vec<Value>,
    stop: AtomicBool,
    failed: AtomicBool,
    fold: AtomicBool,
    dim: AtomicBool,
}
impl State {
    fn new(strips: Vec<Arc<Control>>) -> Self {
        Self {
            timing: Default::default(),
            click: None,
            capture_limit: 0,
            completed: AtomicBool::new(false),
            strips,
            samples: (0..SCOPE).map(|_| Default::default()).collect(),
            input_peak: Default::default(),
            input_meters: vec![],
            stop: AtomicBool::new(false),
            failed: AtomicBool::new(false),
            fold: AtomicBool::new(false),
            dim: AtomicBool::new(false),
        }
    }
    fn count_frames(&self) -> u64 {
        self.click.as_ref().map_or(0, |click| click.count)
    }
    fn input_offset(&self, correction: i32) -> i64 {
        self.timing.input.load(Acquire)
            - self.timing.output.load(Acquire)
            - i64::from(correction) * 48
            - self.count_frames() as i64
    }
    fn capture_complete(&self, received: u64, correction: i32) -> bool {
        self.capture_limit != 0
            && self
                .timing
                .frames
                .load(Acquire)
                .max(self.timing.input_only.load(Acquire))
                >= self.capture_limit + self.count_frames()
            && received.saturating_add_signed(self.input_offset(correction)) >= self.capture_limit
    }
    fn snapshot(&self) -> Response {
        let input_only = self.timing.input_only.load(Acquire);
        let end = input_only.max(self.timing.frames.load(Acquire));
        let mut b = Vec::with_capacity((4 + SCOPE * 2 + self.strips.len()) * 4);
        b.extend(end.to_le_bytes());
        b.extend(self.input_peak.take().to_le_bytes());
        let flags = self.failed.load(Relaxed) as u32
            | (u32::from(input_only != 0) << 1)
            | (u32::from(self.completed.load(Acquire)) << 2);
        b.extend(flags.to_le_bytes());
        for i in 0..SCOPE {
            let pair = &self.samples[(end as usize + i) % SCOPE];
            for v in pair {
                b.extend(v.get().to_le_bytes())
            }
        }
        for c in &self.strips {
            b.extend(c.peak.take().to_le_bytes())
        }
        for input in &self.input_meters {
            b.extend(input.take().to_le_bytes());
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
    let min_ch = if input && !p.capture_sources.is_empty() {
        p.capture_sources.iter().max()?.checked_add(1)?
    } else {
        offset.checked_add(if input && !p.stereo { 1 } else { 2 })?
    };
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
        if state.timing.input_only.load(Acquire) != 0 {
            out.fill(T::EQUILIBRIUM);
            return;
        }
        if self.cursor == 0 {
            // A duplex device can need running output to wake its input. Feed
            // silence until the first capture buffer, keeping the backing
            // track, meters and transport at the recording cursor.
            if state.timing.waiting_for_input.load(Acquire) {
                out.fill(T::EQUILIBRIUM);
                return;
            }
            state
                .timing
                .output
                .store(frames(self.epoch.elapsed() + delay), Release)
        }
        if let Feed::Live(m) = &mut self.feed {
            m.begin()
        }
        let fold = state.fold.load(Acquire);
        let dim = state.dim.load(Acquire);
        for data in out.chunks_exact_mut(n) {
            let converted = loop {
                if let Some(src) = &mut self.converter {
                    if let Some(sample) = src.take() {
                        break sample;
                    }
                }
                let mut pair = if self.cursor < state.count_frames() {
                    [0.; 2]
                } else {
                    match &mut self.feed {
                        Feed::Live(m) => m.next(),
                        Feed::Buffered(rx) => rx.pop().unwrap_or_else(|_| {
                            state.failed.store(true, Release);
                            [0.; 2]
                        }),
                    }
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
                // Monitor the post-meter output. Offline renders and the
                // input queue never pass through this transform.
                if let Some(click) = &state.click {
                    let pulse = click.sample(self.cursor);
                    pair[0] += pulse;
                    pair[1] += pulse;
                }
                if fold {
                    pair = [0.5 * pair[0] + 0.5 * pair[1]; 2];
                }
                if dim {
                    pair[0] *= 0.1;
                    pair[1] *= 0.1;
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
        let buffer = buffer_duration(c);
        let state = self.state.clone();
        d.build_output_stream(
            c,
            move |out: &mut [T], info| {
                let ts = info.timestamp();
                let mut delay = ts.playback.duration_since(&ts.callback).unwrap_or_default();
                if cfg!(target_os = "linux") && self.cursor == 0 {
                    let block =
                        Duration::from_secs_f64((out.len() / n) as f64 / self.hardware_rate as f64);
                    delay = self.state.timing.alsa_output_delay(delay, block, buffer);
                }
                self.callback(out, n, delay);
            },
            move |_| state.failed.store(true, Release),
            None,
        )
        .map_err(err)
    }
}
fn validate_inputs(options: &Options) -> Result<Vec<usize>> {
    if options.capture_sources.is_empty() {
        let from = options.input_channel as usize;
        return Ok((from..from + if options.stereo { 2 } else { 1 }).collect());
    }
    let mut sources = vec![];
    for &channel in &options.capture_sources {
        let ch = usize::from(channel);
        if ch >= 32 || sources.contains(&ch) {
            return Err("Choose each input only once, within channels 1 to 32.".into());
        }
        sources.push(ch);
    }
    Ok(sources)
}
fn input_converters(rate: u32, channels: usize) -> Vec<Converter> {
    // Same phase, kernel and source clock for every pair in a callback.
    (0..channels.div_ceil(2))
        .filter_map(|_| Converter::new(rate, RATE))
        .collect()
}
struct Input {
    converters: Vec<Converter>,
    sources: Vec<usize>,
    state: Arc<State>,
    epoch: Instant,
    recording: Producer<Pair>,
    monitoring: Option<Producer<Pair>>,
    first: bool,
}
impl Drop for Input {
    fn drop(&mut self) {
        let count = self
            .converters
            .first()
            .map(Converter::tail_frames)
            .unwrap_or(0);
        let mut row = [[0.; 2]; 16];
        for _ in 0..count {
            for (src, out) in self.converters.iter_mut().zip(&mut row) {
                *out = src.take_tail();
            }
            if self
                .recording
                .push_entire_slice(&row[..self.converters.len()])
                .is_err()
            {
                self.state.failed.store(true, Release);
                break;
            }
        }
    }
}
impl Input {
    fn send(&mut self, row: &[Pair]) -> bool {
        // Publish complete frames atomically, including the last odd input.
        if self.recording.push_entire_slice(row).is_err() {
            self.state.failed.store(true, Release);
            return false;
        }
        if let Some(tx) = &mut self.monitoring {
            let mut pair = [0.; 2];
            for sample in row {
                pair[0] += sample[0] / row.len() as f32;
                pair[1] += sample[1] / row.len() as f32;
            }
            let _ = tx.push(pair);
        }
        true
    }
    fn callback<T: Sample>(&mut self, data: &[T], n: usize, delay: Duration)
    where
        f32: FromSample<T>,
    {
        if self.first && data.len() >= n {
            self.first = false;
            self.state
                .timing
                .input
                .store(frames(self.epoch.elapsed()) - frames(delay), Release);
            self.state.timing.waiting_for_input.store(false, Release);
        }
        let mut peaks = [0f32; 32];
        let width = self.sources.len().div_ceil(2);
        let mut row = [[0.; 2]; 16];
        'input: for s in data.chunks_exact(n) {
            for (i, &ch) in self.sources.iter().enumerate() {
                let sample = s[ch].to_sample::<f32>();
                peaks[i] = peaks[i].max(sample.abs());
                row[i / 2][i % 2] = sample;
            }
            if self.sources.len() % 2 == 1 {
                row[width - 1][1] = row[width - 1][0];
            }
            if self.converters.is_empty() {
                if !self.send(&row[..width]) {
                    break;
                }
                continue;
            }
            for (src, &pair) in self.converters.iter_mut().zip(&row) {
                src.put(pair);
            }
            while let Some(first) = self.converters[0].take() {
                row[0] = first;
                for (src, sample) in self.converters[1..].iter_mut().zip(&mut row[1..]) {
                    let Some(value) = src.take() else {
                        self.state.failed.store(true, Release);
                        break 'input;
                    };
                    *sample = value;
                }
                if !self.send(&row[..width]) {
                    break 'input;
                }
            }
        }
        for (i, &peak) in peaks[..self.sources.len()].iter().enumerate() {
            self.state.input_peak.peak(peak);
            if let Some(target) = self.state.input_meters.get(i) {
                target.peak(peak);
            }
        }
    }
    fn stream<T: SizedSample>(mut self, d: &Device, c: &StreamConfig) -> Result<Stream>
    where
        f32: FromSample<T>,
    {
        let n = c.channels as usize;
        let rate = c.sample_rate.0;
        let buffer = buffer_duration(c);
        let state = self.state.clone();
        d.build_input_stream(
            c,
            move |data: &[T], info| {
                let ts = info.timestamp();
                let mut delay = ts.callback.duration_since(&ts.capture).unwrap_or_default();
                if cfg!(target_os = "linux") && self.first && data.len() >= n {
                    let block = Duration::from_secs_f64((data.len() / n) as f64 / rate as f64);
                    delay = self.state.timing.alsa_input_delay(delay, block, buffer);
                }
                self.callback(data, n, delay)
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
    write_failed: bool,
}
impl Take {
    #[cfg(test)]
    fn new(stereo: bool) -> Result<(Self, Producer<Pair>)> {
        Self::with_channels(if stereo { 2 } else { 1 })
    }
    fn with_channels(channels: usize) -> Result<(Self, Producer<Pair>)> {
        if !(1..=32).contains(&channels) {
            return Err("Choose 1 to 32 inputs.".into());
        }
        let (tx, rx) = RingBuffer::new(RATE as usize * 3 * channels.div_ceil(2));
        Ok((
            Self {
                rx,
                file: BufWriter::with_capacity(65536, tempfile::tempfile().map_err(err)?),
                channels,
                frame_count: 0,
                write_failed: false,
            },
            tx,
        ))
    }
    fn drain(&mut self, state: &State) {
        // A partially written flush leaves its suffix in BufWriter.
        // Do not pop any input of the next frame until all inputs fit.
        let width = self.channels.div_ceil(2);
        let mut frame = [0u8; 128];
        while let Ok(chunk) = self.rx.read_chunk(width) {
            let (a, b) = chunk.as_slices();
            for (pair, bytes) in a.iter().chain(b).zip(frame.chunks_exact_mut(8)) {
                bytes.copy_from_slice(pair.map(f32::to_le_bytes).as_flattened());
            }
            if self.file.write_all(&frame[..4 * self.channels]).is_err() {
                self.write_failed = true;
                state.failed.store(true, Release);
                break;
            }
            chunk.commit_all();
            self.frame_count += 1;
        }
    }
    fn finish(mut self, state: &State, correction: i32) -> Result<Recording> {
        // Leave the prefix in its temporary file. Only the unflushed bytes
        // and final callbacks need RAM, even when the disk has filled up.
        let width = self.channels.div_ceil(2);
        let queued = self.rx.slots() / width;
        let frames = self.frame_count + queued;
        if frames == 0 {
            return Err("No input received. Check the microphone and audio device.".into());
        }
        let t = &state.timing;
        let offset = state.input_offset(correction);
        // An interrupted output clock or a correction longer than the take
        // must not discard every input sample.
        let unaligned = t.frames.load(Acquire) == 0 || (-offset).max(0) as usize >= frames;
        if unaligned
            && state.count_frames() > 0
            && t.input_only.load(Acquire) == 0
            && !state.failed.load(Acquire)
        {
            return Err("Recording stopped during the count-in.".into());
        }
        let offset = if unaligned { 0 } else { offset };
        let skip = (-offset).max(0) as usize;
        let stride = self.channels * 4;
        let (file, tail) = self.file.into_parts();
        let mut tail = tail.map_err(err)?;
        let disk = self.frame_count * stride - tail.len();
        let flags = state.failed.load(Acquire) as u32
            | ((self.write_failed as u32) << 1)
            | ((unaligned as u32) << 2)
            | ((t.estimated.load(Acquire) as u32) << 3)
            | (u32::from(t.input_only.load(Acquire) != 0) << 4);
        tail.reserve(queued * stride);
        for _ in 0..queued {
            for i in 0..width {
                let pair = self.rx.pop().map_err(err)?;
                tail.extend_from_slice(
                    &pair.map(f32::to_le_bytes).as_flattened()[..(stride - 8 * i).min(8)],
                );
            }
        }
        Ok(Recording {
            info: RecordingInfo {
                channels: self.channels,
                delay: offset.max(0) as u32,
                frames: if state.capture_limit != 0
                    && !unaligned
                    && offset < state.capture_limit as i64
                {
                    // Keep a complete final frame even when the device period
                    // straddles the end. Exclude any following device blocks.
                    (frames - skip).min(state.capture_limit as usize - offset.max(0) as usize)
                } else {
                    frames - skip
                },
                flags,
            },
            file,
            disk,
            tail,
            skip,
        })
    }
}

#[derive(Clone, Copy, serde::Serialize)]
pub struct RecordingInfo {
    channels: usize,
    delay: u32,
    frames: usize,
    flags: u32,
}

struct Recording {
    info: RecordingInfo,
    file: std::fs::File,
    disk: usize,
    tail: Vec<u8>,
    skip: usize,
}
impl Recording {
    // Reads are repeatable. A partial write can put the disk/tail boundary
    // inside a sample, so split the requested frame range in bytes.
    fn read(&mut self, start: usize, frames: usize) -> Result<Vec<u8>> {
        let stride = self.info.channels * 4;
        if frames == 0
            || frames > (1 << 21) / stride
            || start.saturating_add(frames) > self.info.frames
        {
            return Err("Invalid recording range".into());
        }
        let offset = (self.skip + start) * stride;
        let count = frames * stride;
        let prefix = self.disk.saturating_sub(offset).min(count);
        let mut data = vec![0; count];
        if prefix > 0 {
            self.file
                .seek(std::io::SeekFrom::Start(offset as u64))
                .map_err(err)?;
            self.file.read_exact(&mut data[..prefix]).map_err(err)?;
        }
        if prefix < count {
            let from = offset.saturating_sub(self.disk);
            data[prefix..].copy_from_slice(&self.tail[from..from + count - prefix]);
        }
        Ok(data)
    }
}
fn stream(
    plan: Plan,
    mixer: Mixer,
    state: Arc<State>,
    ready: mpsc::Sender<[u32; 2]>,
) -> Result<Option<Recording>> {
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
    let speed = u32::from(plan.options.shuttle.unsigned_abs()).max(1);
    let ahead_frames = match plan.options.buffer {
        0 => 8192,
        size => (size as usize * 4 * RATE as usize / hardware_rate as usize).max(2048),
    };
    let (feed, mut ahead) = Ahead::prepare(mixer, ahead_frames * speed as usize)?;
    let output = Output {
        converter: Converter::new(RATE * speed, hardware_rate),
        hardware_rate,
        hardware_frames: 0,
        offset: plan.options.output_channel as usize,
        feed,
        state: state.clone(),
        epoch,
        monitoring: rx,
        cursor: 0,
    };
    // Some backends begin callbacks as soon as the stream is constructed.
    state.timing.waiting_for_input.store(plan.record, Release);
    let out = open_stream!(output, output_spec);
    let mut capture = None;
    if plan.record {
        let sources = validate_inputs(&plan.options)?;
        let (take, recording) = Take::with_channels(sources.len())?;
        let input_spec = device(true, &plan.options)?;
        input_rate = input_spec.1.sample_rate.0;
        let input = Input {
            converters: input_converters(input_rate, sources.len()),
            sources,
            recording,
            state: state.clone(),
            epoch,
            monitoring: tx.take(),
            first: true,
        };
        let source = open_stream!(input, input_spec);
        source.play().map_err(err)?;
        capture = Some((source, take));
    }
    out.play().map_err(err)?;
    ready.send([hardware_rate, input_rate]).map_err(err)?;
    let mut last_capture = Instant::now();
    let mut last_output = last_capture;
    let mut played = 0;
    while !state.stop.load(Acquire) && !state.failed.load(Acquire) {
        let now_playing = state.timing.frames.load(Acquire);
        if played != now_playing || state.timing.waiting_for_input.load(Acquire) {
            played = now_playing;
            last_output = Instant::now();
        } else if last_output.elapsed() >= Duration::from_secs(if played == 0 { 10 } else { 3 }) {
            // Some drivers stop calling back without delivering an error.
            // Preserve a working input even if the output device is gone.
            if let Some((_, take)) = &capture {
                state.timing.follow_input(take.frame_count as u64);
            } else {
                state.failed.store(true, Release);
                break;
            }
        }
        if let Some(a) = &mut ahead {
            if a.fill().is_err() {
                state.failed.store(true, Release);
                break;
            }
        }
        if let Some((_, take)) = &mut capture {
            let before = take.frame_count;
            take.drain(&state);
            if take.write_failed {
                break;
            }
            if state.capture_complete(take.frame_count as u64, plan.options.correction) {
                state.completed.store(true, Release);
                break;
            }
            // The output clock can keep ticking after an input driver stops
            // calling us without reporting an error. Count delivered frames,
            // including silence. Allow extra time for the first callback.
            if take.frame_count != before {
                last_capture = Instant::now();
            } else if last_capture.elapsed()
                >= Duration::from_secs(if before == 0 { 10 } else { 3 })
            {
                state.failed.store(true, Release);
                break;
            }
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
        let t = &state.timing;
        if t.frames.load(Acquire) < state.count_frames()
            && t.input_only.load(Acquire) == 0
            && !state.failed.load(Acquire)
        {
            return Ok(None);
        }
        take.finish(&state, plan.options.correction).map(Some)
    } else {
        Ok(None)
    }
}
struct Active {
    state: Arc<State>,
    worker: thread::JoinHandle<Result<Option<Recording>>>,
}
impl Active {
    fn finish(self) -> Result<Option<Recording>> {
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
    recording: Option<Recording>,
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
    if b.recording.is_some() {
        return Err("Finish opening the last recording first".into());
    }
    let mixer = Mixer::new(&mut plan, &b.sources)?;
    let mut shared_state = State::new(mixer.controls.clone());
    if plan.options.shuttle == 0 {
        shared_state.click = plan
            .options
            .click
            .as_ref()
            .map(|p| p.prepare(plan.frame, plan.record, plan.options.punch))
            .transpose()?;
    }
    if plan.record {
        if plan.options.capture_limit > u64::from(RATE) * 86400 {
            return Err("Keep the recording within 24 hours.".into());
        }
        shared_state.capture_limit = plan.options.capture_limit;
        validate_inputs(&plan.options)?;
        shared_state.input_meters = (0..plan.options.capture_sources.len())
            .map(|_| Value::default())
            .collect();
    }
    let state = Arc::new(shared_state);
    state.fold.store(plan.options.fold, Release);
    state.dim.store(plan.options.dim, Release);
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
        match key.as_str() {
            "fold" => a.state.fold.store(value > 0., Release),
            "dim" => a.state.dim.store(value > 0., Release),
            _ => {
                if let Some(c) = a.state.strips.get(index) {
                    c.set(&key, value)?;
                }
            }
        }
    }
    Ok(())
}
#[tauri::command]
pub async fn audio_stop(audio: tauri::State<'_, Audio>) -> Result<Option<RecordingInfo>> {
    let mut backend = audio.0.lock().map_err(err)?;
    if let Some(active) = backend.active.take() {
        backend.recording = active.finish()?;
    }
    Ok(backend.recording.as_ref().map(|r| r.info))
}
#[tauri::command]
pub async fn audio_take_read(
    audio: tauri::State<'_, Audio>,
    start: usize,
    frames: usize,
) -> Result<Response> {
    let mut backend = audio.0.lock().map_err(err)?;
    backend
        .recording
        .as_mut()
        .ok_or("No pending recording")?
        .read(start, frames)
        .map(Response::new)
}
#[tauri::command]
pub async fn audio_take_release(audio: tauri::State<'_, Audio>) -> Result<()> {
    audio.0.lock().map_err(err)?.recording = None;
    Ok(())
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
    fn room_reflections_survive_past_the_source() {
        let mut a = track(&[1, 2]);
        a["room"] = json!({"mix":0.5,"decay":1.5});
        let (_, mut m) = setup(json!([a]), 0, 48000, vec![0.4; 8]);
        m.begin();
        let samples: Vec<_> = (0..48000).map(|_| m.next()).collect();
        assert_eq!(samples[0], [0.2, -0.1]);
        assert_eq!(samples[1116], [0., 0.]);
        assert_eq!(samples[1117], [0.05, -0.025]);
        assert!(samples[2234][0] > 0.);
    }

    #[test]
    fn clip_inserts_end_at_the_split_and_precede_track_effects() {
        let mut a = track(&[1, 2]);
        a["rack"] = json!([[2., 0., 0., 0., 0.]]);
        a["clips"] = json!([
            {"at":0,"start":0,"frames":4,"rack":[[0.25,0.,0.,0.,0.]]},
            {"at":4,"start":4,"frames":4}
        ]);
        let (_, mut m) = setup(json!([a]), 2, 8, vec![0.4; 8]);
        m.begin();
        for i in 2..8 {
            let [l, r] = m.next();
            let gain = if i < 4 { 0.5 } else { 2.0 };
            assert!((l - 0.4 * gain).abs() < 1e-6 && (r + 0.2 * gain).abs() < 1e-6);
        }
    }

    #[test]
    fn duck_is_a_separate_timeline_multiplier_and_seeks_into_the_ramp() {
        let mut a = track(&[1, 2]);
        a["clips"][0]["curve"] = json!([[0, 1], [1, 0]]);
        a["duck"] = json!({"points":[[0,1],[4./48000.,0.2],[6./48000.,1]]});
        let (_, mut m) = setup(json!([a]), 2, 8, vec![0.4; 8]);
        m.begin();
        for (i, level) in [0.6, 0.4, 0.2, 0.6, 1., 1.].iter().enumerate() {
            let [l, r] = m.next();
            let gain = (6 - i) as f32 / 8. * level;
            assert!((l - 0.4 * gain).abs() < 1e-6 && (r + 0.2 * gain).abs() < 1e-6);
        }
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
    fn audacity_balance_preserves_mono_level_and_stereo_separation() {
        for pan in [-1_f32, -0.33, 0., 0.6, 1.] {
            for ids in [&[1][..], &[1, 2][..]] {
                let mut a = track(ids);
                a["pan"] = json!(pan);
                a["audacityMix"] = json!(true);
                let (_, mut m) = setup(json!([a]), 0, 8, vec![0.4; 8]);
                m.begin();
                let right = if ids.len() == 1 { 0.4 } else { -0.2 };
                for _ in 0..8 {
                    let [l, r] = m.next();
                    assert!((l - 0.4 * (1. - pan.max(0.))).abs() < 1e-6);
                    assert!((r - right * (1. + pan.min(0.))).abs() < 1e-6);
                }
            }
        }
    }
    #[test]
    fn audacity_extended_faders_silence_and_boost_without_changing_source() {
        for gain in [-120_f32, 24.] {
            let mut t = track(&[1]);
            t["audacityMix"] = json!(true);
            t["gain"] = json!(gain);
            let (_, mut m) = setup(json!([t]), 0, 8, vec![0.01; 8]);
            m.begin();
            let [l, r] = m.next();
            assert_eq!(l, r);
            if gain < 0. {
                assert_eq!(l, 0.);
            } else {
                assert!((l - 0.15848932).abs() < 1e-6);
            }
        }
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
    fn missing_alsa_clocks_account_for_both_buffers() {
        let t = Timing::default();
        let ms = Duration::from_millis;
        assert_eq!(t.alsa_output_delay(ms(0), ms(25), ms(100)), ms(0));
        assert_eq!(t.alsa_input_delay(ms(0), ms(52), ms(100)), ms(52));
        assert!(t.estimated.load(Acquire));
        assert_eq!(t.alsa_output_delay(ms(0), ms(25), ms(100)), ms(75));
        assert_eq!(t.alsa_output_delay(ms(0), ms(100), ms(100)), ms(0));
    }
    #[test]
    fn stale_alsa_queue_does_not_cut_a_cold_overdub() {
        let t = Timing::default();
        let ms = Duration::from_millis;
        // With a plausible driver timestamp, leave both directions alone.
        assert_eq!(t.alsa_input_delay(ms(61), ms(50), ms(100)), ms(61));
        assert_eq!(t.alsa_output_delay(ms(75), ms(50), ms(100)), ms(75));
        // A suspended Pulse monitor reported ~670 ms of input, but its
        // first block contained 50 ms and its ALSA buffer held only 100.
        assert_eq!(t.alsa_input_delay(ms(670), ms(50), ms(100)), ms(50));
        assert_eq!(t.alsa_output_delay(ms(75), ms(50), ms(100)), ms(50));
        assert_eq!(t.alsa_output_delay(ms(4), ms(8), ms(10)), ms(2));
        assert_eq!(t.alsa_output_delay(ms(2), ms(11), ms(10)), ms(0));
        assert!(t.estimated.load(Acquire));
    }
    #[test]
    fn count_in_skips_only_the_prefix_and_never_reaches_the_mix() {
        let (_, mixer) = setup(json!([track(&[1, 2])]), 0, 32, vec![0.2; 8]);
        let mut state = State::new(mixer.controls.clone());
        let config: click::Plan = serde_json::from_value(json!({
            "beats":4, "unit":4,"bpm":120., "bars":1,"level":-12., "continuous":true
        }))
        .unwrap();
        let playback = config.prepare(12, false, None).unwrap();
        assert_eq!(playback.count, 0);
        assert_eq!(playback.sample(0), 0.);
        assert!(playback.sample(24000) > 0.15);
        let plan = PassClock {
            from: 12000,
            frames: 19200,
            passes: 3,
        };
        let repeat = config.prepare(0, true, Some(plan)).unwrap();
        let pulse = |frame| repeat.sample(repeat.count + frame);
        assert!(pulse(24012) > 0.15);
        assert_eq!(pulse(43212), pulse(24012));
        assert_eq!(pulse(62412), pulse(24012));
        assert_eq!(pulse(48012), 0.);
        assert_eq!(pulse(81612), 0.);
        assert_eq!(pulse(86412), pulse(24012));
        state.click = Some(config.prepare(0, true, None).unwrap());
        assert_eq!(state.count_frames(), 96000);
        let state = Arc::new(state);
        let mut out = Output {
            converter: None,
            offset: 0,
            hardware_rate: RATE,
            hardware_frames: 0,
            state: state.clone(),
            epoch: Instant::now(),
            feed: Feed::Live(mixer),
            monitoring: None,
            cursor: 0,
        };
        let mut samples = vec![0f32; 2 * 96032];
        for block in samples.chunks_mut(254) {
            out.callback(block, 2, Duration::ZERO);
        }
        assert!(samples[16] > 0.24 && samples[16] == samples[17]);
        assert!(samples[48024] > 0.15 && samples[48024] < 0.16);
        assert_eq!(samples[2 * 95999], 0.);
        assert_eq!(samples[192000], 0.2);
        assert_eq!(samples[192001], -0.2);
        assert_eq!(samples[192008], 0.2 + samples[8]);
        assert_eq!(samples[192016], samples[16]);
        for i in 0..8 {
            let measured = &state.samples[(96000 + i) % SCOPE];
            assert_eq!(measured[0].get(), 0.2);
            assert_eq!(measured[1].get(), -0.2);
        }
        // The ADC begins 220 frames before the DAC. Compensation must not
        // cut any additional frames off a count-in plus silent input.
        state.timing.input.store(120, Release);
        state.timing.output.store(340, Release);
        let (mut take, mut tx) = Take::new(false).unwrap();
        for i in 0..96252 {
            tx.push([if i < 96220 { 0.8 } else { 0. }, 0.]).unwrap();
        }
        take.drain(&state);
        let mut recorded = take.finish(&state, 0).unwrap();
        assert_eq!(recorded.info.frames, 32);
        assert_eq!(recorded.info.delay, 0);
        assert_eq!(recorded.read(0, 32).unwrap(), vec![0u8; 128]);
    }
    #[test]
    fn bounded_capture_waits_for_both_clocks_and_trims_the_device_block() {
        let mut state = State::new(vec![]);
        state.capture_limit = 3261;
        state.timing.input.store(120, Release);
        state.timing.output.store(300, Release);
        state.timing.frames.store(3260, Release);
        assert!(!state.capture_complete(3441, 0));
        state.timing.frames.store(3261, Release);
        assert!(!state.capture_complete(3440, 0));
        assert!(state.capture_complete(3441, 0));
        let (mut take, mut tx) = Take::new(true).unwrap();
        for i in 0..4096 {
            tx.push([i as f32, -(i as f32)]).unwrap();
        }
        take.drain(&state);
        let mut result = take.finish(&state, 0).unwrap();
        assert_eq!(result.info.frames, 3261);
        assert_eq!(
            result.read(0, 1).unwrap(),
            [180f32, -180.].map(f32::to_le_bytes).as_flattened()
        );
        assert_eq!(
            result.read(3260, 1).unwrap(),
            [3440f32, -3440.].map(f32::to_le_bytes).as_flattened()
        );
    }
    #[test]
    fn device_fold_and_dim_leave_meters_and_render_unchanged() {
        let (plan, mixer) = setup(json!([track(&[1, 2])]), 0, 8, vec![0.2; 8]);
        let state = Arc::new(State::new(mixer.controls.clone()));
        let mut out = Output {
            converter: None,
            offset: 0,
            hardware_rate: RATE,
            hardware_frames: 0,
            state: state.clone(),
            epoch: Instant::now(),
            feed: Feed::Live(mixer),
            monitoring: None,
            cursor: 0,
        };
        let mut buf = [0f32; 4];
        state.fold.store(true, Release);
        out.callback(&mut buf, 2, Duration::ZERO);
        assert_eq!(buf, [0.; 4]);
        assert_eq!(state.samples[0][0].get(), 0.2);
        assert_eq!(state.samples[0][1].get(), -0.2);
        state.fold.store(false, Release);
        state.dim.store(true, Release);
        out.callback(&mut buf, 2, Duration::ZERO);
        assert!((buf[0] - 0.02).abs() < 1e-6 && (buf[1] + 0.02).abs() < 1e-6);
        assert!(!plan.options.dim && !plan.options.fold);
    }

    #[test]
    fn timed_stereo_capture_and_monitor_are_independent_of_playback() {
        let (_, mixer) = setup(json!([track(&[1, 2])]), 3, 8, vec![0.4; 8]);
        let state = Arc::new(State::new(mixer.controls.clone()));
        let (take, recording) = Take::new(true).unwrap();
        let (tx, rx) = RingBuffer::new(10);
        let epoch = Instant::now();
        let mut input = Input {
            converters: vec![],
            sources: vec![0, 1],
            state: state.clone(),
            epoch,
            recording,
            monitoring: Some(tx),
            first: true,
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
        state.timing.waiting_for_input.store(true, Release);
        input.callback(&[] as &[i16], 2, Duration::ZERO);
        let mut waiting = [0u16; 512];
        out.callback(&mut waiting, 2, Duration::ZERO);
        assert!(waiting.iter().all(|s| *s == u16::EQUILIBRIUM));
        assert_eq!(out.cursor, 0);
        assert_eq!(state.timing.frames.load(Acquire), 0);
        input.callback(&[0i16, 0, 8192, -8192, 16384, -16384], 2, Duration::ZERO);
        let mut buf = [0f32; 6];
        out.callback(&mut buf, 2, Duration::ZERO);
        assert!((buf[2] - 0.65).abs() < 1e-5 && (buf[3] + 0.45).abs() < 1e-5);
        state.timing.input.store(500, Release);
        state.timing.output.store(501, Release);
        let mut recording = take.finish(&state, 0).unwrap();
        let bytes = recording.read(0, recording.info.frames).unwrap();
        assert_eq!(bytes.len(), 16);
        assert_eq!(bytes[..4], 0.25f32.to_le_bytes());
        assert_eq!(bytes[4..8], (-0.25f32).to_le_bytes());
        assert_eq!(state.input_peak.get(), 0.5);
    }
    #[test]
    fn lost_output_follows_capture_and_never_restarts_stale_audio() {
        let (_, mixer) = setup(json!([track(&[1])]), 0, 8, vec![0.4; 8]);
        let state = Arc::new(State::new(mixer.controls.clone()));
        let mut out = Output {
            converter: None,
            offset: 0,
            hardware_rate: RATE,
            hardware_frames: 0,
            state: state.clone(),
            epoch: Instant::now(),
            feed: Feed::Live(mixer),
            monitoring: None,
            cursor: 0,
        };
        let mut buf = [0f32; 4];
        out.callback(&mut buf, 2, Duration::ZERO);
        assert_ne!(buf[0], 0.);
        let timing = &state.timing;
        timing.input.store(150, Release);
        timing.output.store(152, Release);
        timing.follow_input(200);
        assert_eq!(timing.input_only.load(Acquire), 198);
        out.callback(&mut buf, 2, Duration::ZERO);
        assert_eq!(buf, [0.; 4]);
        assert_eq!(out.cursor, 2);
        let (take, mut tx) = Take::new(false).unwrap();
        for _ in 0..200 {
            tx.push([0.3, 0.3]).unwrap();
        }
        let recording = take.finish(&state, 0).unwrap();
        assert_eq!(recording.info.frames, 198);
        assert_eq!(recording.info.flags, 16);
    }
    #[test]
    fn recording_keeps_disk_buffer_and_queued_frames_on_write_failure() {
        let state = State::new(vec![]);
        state.timing.frames.store(12, Release);
        let (mut take, mut tx) = Take::new(true).unwrap();
        // A read-only file simulates a failed flush without filling the real disk.
        let mut file = tempfile::NamedTempFile::new().unwrap();
        file.write_all(&0.125f32.to_le_bytes()).unwrap();
        file.write_all(&(-0.125f32).to_le_bytes()).unwrap();
        take.frame_count = 1;
        take.file = BufWriter::with_capacity(16, std::fs::File::open(file.path()).unwrap());
        for i in 2..=6 {
            tx.push([i as f32 / 8., -(i as f32) / 8.]).unwrap();
        }
        drop(tx);
        take.drain(&state);
        assert!(state.failed.load(Acquire));
        let mut recording = take.finish(&state, 0).unwrap();
        assert_eq!(recording.info.flags, 3);
        let bytes = recording.read(0, recording.info.frames).unwrap();
        assert_eq!(bytes.len(), 6 * 8);
        for (i, pair) in bytes.chunks_exact(8).enumerate() {
            let sample = (i + 1) as f32 / 8.;
            assert_eq!(pair[..4], sample.to_le_bytes());
            assert_eq!(pair[4..], (-sample).to_le_bytes());
        }
    }
    #[test]
    fn latency_trim_spans_file_buffer_and_last_input_callback() {
        for stereo in [false, true] {
            for skip in [0usize, 1, 8, 9, 10, 11, 12, 13] {
                let state = State::new(vec![]);
                state.timing.frames.store(13, Release);
                state.timing.output.store(skip as i64, Release);
                let (mut take, mut tx) = Take::new(stereo).unwrap();
                let channels = take.channels;
                take.file =
                    BufWriter::with_capacity(channels * 4 * 4, tempfile::tempfile().unwrap());
                let mut pcm = vec![];
                for i in 0..13 {
                    let pair = [i as f32 / 16., -(i as f32) / 16.];
                    tx.push(pair).unwrap();
                    for sample in &pair[..channels] {
                        pcm.extend(sample.to_le_bytes());
                    }
                    if i == 9 {
                        take.drain(&state);
                    }
                }
                drop(tx);
                let mut recording = take.finish(&state, 0).unwrap();
                let unaligned = skip == 13;
                assert_eq!(recording.info.flags, if unaligned { 4 } else { 0 });
                let offset = if unaligned { 0 } else { skip * channels * 4 };
                let frames = recording.info.frames;
                assert!(recording.read(frames, 1).is_err());
                for start in (0..frames).rev() {
                    assert_eq!(
                        recording.read(start, frames - start).unwrap(),
                        pcm[offset + start * channels * 4..]
                    );
                }
            }
        }
    }
    #[test]
    fn input_without_output_clock_is_recovered_at_the_cursor() {
        let state = State::new(vec![]);
        let (take, mut tx) = Take::new(false).unwrap();
        tx.push([0.375, 0.]).unwrap();
        let mut recording = take.finish(&state, 7).unwrap();
        assert_eq!(recording.info.delay, 0);
        assert_eq!(recording.info.flags, 4);
        assert_eq!(recording.read(0, 1).unwrap(), 0.375f32.to_le_bytes());
        let (empty, _) = Take::new(false).unwrap();
        assert!(empty.finish(&state, 0).is_err());
    }
    #[test]
    fn late_mono_input_and_manual_correction() {
        let state = State::new(vec![]);
        let (take, mut tx) = Take::new(false).unwrap();
        tx.push([0.5, 0.75]).unwrap();
        state.timing.frames.store(100, Release);
        state.timing.input.store(120, Release);
        state.timing.output.store(10, Release);
        let recording = take.finish(&state, 2).unwrap();
        assert_eq!(recording.info.delay, 14);
        assert_eq!(recording.info.frames, 1);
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
    fn capture_group_reorders_every_input_and_recovers_all_frames_together() {
        for failed in [false, true] {
            let mut raw = State::new(vec![]);
            raw.input_meters = (0..4).map(|_| Value::default()).collect();
            raw.timing.frames.store(1, Release);
            let state = Arc::new(raw);
            let (mut take, recording) = Take::with_channels(4).unwrap();
            let sources = validate_inputs(&Options {
                capture_sources: vec![2, 0, 3, 1],
                ..Default::default()
            })
            .unwrap();
            let mut input = Input {
                state: state.clone(),
                sources: sources.clone(),
                converters: vec![],
                recording,
                epoch: Instant::now(),
                monitoring: None,
                first: true,
            };
            let n = if failed {
                3013
            } else if std::env::var_os("STUDIO_LONG_CAPTURE").is_some() {
                1800 * RATE as usize
            } else {
                144053
            };
            let fault = tempfile::NamedTempFile::new().unwrap();
            if failed {
                take.file =
                    BufWriter::with_capacity(128, std::fs::File::open(fault.path()).unwrap());
            }
            let signal = |at: usize, ch: usize| {
                if at == 0 || at == n - 1 || at % 48000 == ch * 127 + 3 {
                    (ch + 1) as f32 / 8.
                } else {
                    0.
                }
            };
            let mut pcm = vec![0.; 4044];
            for pos in (0..n).step_by(1011) {
                let frames = (n - pos).min(1011);
                for (i, s) in pcm[..frames * 4].iter_mut().enumerate() {
                    *s = signal(pos + i / 4, i % 4);
                }
                input.callback(&pcm[..frames * 4], 4, Duration::ZERO);
                take.drain(&state);
            }
            drop(input);
            assert_eq!(state.failed.load(Acquire), failed);
            for (i, &source) in sources.iter().enumerate() {
                assert_eq!(state.input_meters[i].take(), signal(0, source));
            }
            state.timing.input.store(0, Release);
            let mut result = take.finish(&state, 0).unwrap();
            assert_eq!(result.info.channels, 4);
            assert_eq!(result.info.frames, n);
            assert_eq!(result.info.flags, if failed { 3 } else { 0 });
            for pos in (0..n).step_by(32749) {
                let body = result.read(pos, (n - pos).min(32749)).unwrap();
                for (i, data) in body.chunks_exact(4).enumerate() {
                    assert_eq!(data, signal(pos + i / 4, sources[i % 4]).to_le_bytes());
                }
            }
            println!("Verified 4 channels of {n} frames with write failure {failed}");
        }
        assert!(validate_inputs(&Options {
            capture_sources: vec![1, 1],
            ..Default::default()
        })
        .is_err());
    }

    #[test]
    fn odd_channel_resampling_flushes_a_common_last_frame() {
        let state = Arc::new(State::new(vec![]));
        let (take, recording) = Take::with_channels(3).unwrap();
        let mut input = Input {
            state: state.clone(),
            sources: vec![2, 1, 0],
            converters: input_converters(44100, 3),
            recording,
            epoch: Instant::now(),
            monitoring: None,
            first: true,
        };
        for _ in 0..100 {
            input.callback(&[0.125f32, 0.25, 0.375].repeat(441), 3, Duration::ZERO);
        }
        drop(input);
        let mut result = take.finish(&state, 0).unwrap();
        assert_eq!(result.info.frames, RATE as usize);
        let row = result.read(24000, 1).unwrap();
        assert_eq!(row.len(), 12);
        for (v, s) in [0.375f32, 0.25, 0.125].iter().zip(row.chunks_exact(4)) {
            assert!((f32::from_le_bytes(s.try_into().unwrap()) - *v).abs() < 0.00001);
        }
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
            converters: input_converters(44100, 1),
            sources: vec![2],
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
        drop(input); // Closing the device must drain the resampler before the take.
        let recording = take.finish(&state, 0).unwrap();
        assert_eq!(recording.info.frames, 4800);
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
        for rate in super::bounce::WAV_RATES {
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
                for i in [rate as usize, 65535, 65536, 65537, 131072] {
                    if i + 256 < frames {
                        assert!((value(i) - 0.125).abs() < 1e-5, "{rate} Hz, {bits} bits at frame {i}");
                    }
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
        let lead = RATE / 5;
        let pcm = (0..RATE * 4)
            .map(|i| {
                if i < lead {
                    0.
                } else {
                    0.4 * (i as f32 * 440. * std::f32::consts::TAU / RATE as f32).sin()
                }
            })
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
            let started = Instant::now();
            while state.timing.frames.load(Acquire) < u64::from(RATE) * 2
                && !state.failed.load(Acquire)
                && started.elapsed() < Duration::from_secs(12)
            {
                thread::sleep(Duration::from_millis(20));
            }
        }
        let mut recording = Active {
            worker: handle,
            state,
        }
        .finish()
        .unwrap()
        .expect("Missing virtual input recording");
        let bytes = recording.read(0, recording.info.frames).unwrap();
        let take = bytes
            .chunks_exact(4)
            .map(|s| f32::from_le_bytes(s.try_into().unwrap()))
            .collect::<Vec<_>>();
        let crossings = take.windows(2).filter(|w| w[0] <= 0. && w[1] > 0.).count();
        let onset = take.iter().position(|s| s.abs() > 0.03).expect("No tone");
        assert!(
            (onset + recording.info.delay as usize).abs_diff(lead as usize) < RATE as usize / 10,
            "Expected 200 ms of lead-in, got {onset} frames plus {} frames of delay",
            recording.info.delay
        );
        assert!(
            take.len() > 24000 && crossings > 160,
            "Loopback has {} samples, {} crossings",
            take.len(),
            crossings
        );
    }
}
