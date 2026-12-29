// Render the same mixer used for native playback, without opening an audio
// device. Keep filter and resampler state between requests from the writer.
use super::{Converter, Mixer, Pair, Result, RATE};

pub(super) struct Bounce {
    mixer: Mixer,
    converter: Option<Converter>,
    left: u64,
    bits: u16,
    header: Option<Vec<u8>>,
    peak: f32,
}
// These are file rates, independent of the connected audio device.
// Keep in sync with rates in ui/delivery.js.
pub(super) const WAV_RATES: [u32; 12] = [
    8000, 11025, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000, 176400, 192000,
];

impl Bounce {
    pub(super) fn new(mut mixer: Mixer, length: u64, rate: u32, bits: u16) -> Result<Self> {
        if !WAV_RATES.contains(&rate)
            || ![16, 24, 32].contains(&bits)
            || length == 0
            || length > 86400 * RATE as u64
        {
            return Err("Invalid WAV settings".into());
        }
        let samples = ((length * rate as u64 + RATE as u64 / 2) / RATE as u64).max(1);
        let stride = 2 * bits / 8;
        let size = samples * stride as u64;
        if size > u32::MAX as u64 - 36 {
            return Err("WAV exceeds 4 GB. Choose a shorter range or lower resolution.".into());
        }
        let size = size as u32;
        let mut header = b"RIFF".to_vec();
        header.extend((size + 36).to_le_bytes());
        header.extend(b"WAVEfmt ");
        header.extend(16u32.to_le_bytes());
        header.extend(if bits == 32 { 3u16 } else { 1u16 }.to_le_bytes());
        header.extend(2u16.to_le_bytes());
        header.extend(rate.to_le_bytes());
        header.extend((rate * stride as u32).to_le_bytes());
        header.extend(stride.to_le_bytes());
        header.extend(bits.to_le_bytes());
        header.extend(b"data");
        header.extend(size.to_le_bytes());
        mixer.begin();
        Ok(Self {
            mixer,
            converter: Converter::new(RATE, rate),
            left: samples,
            bits,
            header: Some(header),
            peak: 0.,
        })
    }
    fn next(&mut self) -> Pair {
        let Some(src) = &mut self.converter else {
            return self.mixer.next();
        };
        loop {
            if let Some(x) = src.take() {
                return x;
            }
            src.put(self.mixer.next());
        }
    }
    pub(super) fn block(&mut self) -> Result<Vec<u8>> {
        // Prefix each packet with the running peak. Only the payload after
        // those four bytes belongs in the file.
        let n = self.left.min(65536);
        let mut out = Vec::with_capacity(48 + 8 * n as usize);
        out.extend([0u8; 4]);
        if let Some(header) = self.header.take() {
            out.extend(header)
        }
        for _ in 0..n {
            for x in self.next() {
                if !x.is_finite() {
                    return Err("Non-finite mix. Check effect levels.".into());
                }
                self.peak = self.peak.max(x.abs());
                if self.bits == 32 {
                    out.extend(x.to_le_bytes())
                } else {
                    let scale = 1i32 << (self.bits - 1);
                    let pcm = (f64::from(x) * scale as f64 + 0.5).floor() as i32;
                    let bytes = pcm.clamp(-scale, scale - 1).to_le_bytes();
                    out.extend_from_slice(&bytes[..self.bits as usize / 8]);
                }
            }
        }
        if self.mixer.failed() {
            return Err("Could not read cached audio. Export cancelled.".into());
        }
        self.left -= n;
        out[..4].copy_from_slice(&self.peak.to_le_bytes());
        Ok(out)
    }
}
