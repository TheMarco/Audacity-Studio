// Small sources are cheap to mix directly. Long channels live in unnamed
// temporary files and use a few cached blocks per voice. Only the producer
// thread can touch a file. The CPAL callback consumes pre-mixed stereo pairs.
use super::{err, Result};
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    sync::{Arc, Mutex},
};

pub(super) enum Channel {
    Memory(Vec<f32>),
    Disk { file: Mutex<File>, len: usize },
}
impl Channel {
    pub(super) fn len(&self) -> usize {
        match self {
            Self::Memory(pcm) => pcm.len(),
            Self::Disk { len, .. } => *len,
        }
    }
}
pub(super) struct Upload {
    id: u32,
    file: File,
    len: usize,
    next: usize,
}
impl Upload {
    pub(super) fn append(
        slot: &mut Option<Self>,
        id: u32,
        pos: usize,
        len: usize,
        bytes: &[u8],
    ) -> Result<Option<Channel>> {
        if bytes.is_empty() || bytes.len() % 4 != 0 || pos + bytes.len() / 4 > len {
            return Err("Invalid audio block size".into());
        }
        if pos == 0 {
            *slot = Some(Upload {
                id,
                file: tempfile::tempfile().map_err(err)?,
                len,
                next: 0,
            });
        }
        let pending = slot.as_mut().ok_or("No pending transfer")?;
        if pending.id != id || pending.len != len || pending.next != pos {
            return Err("Unexpected audio block".into());
        }
        if bytes
            .chunks_exact(4)
            .any(|s| !f32::from_le_bytes(s.try_into().unwrap()).is_finite())
        {
            return Err("Invalid audio samples".into());
        }
        pending.file.write_all(bytes).map_err(err)?;
        pending.next += bytes.len() / 4;
        if pending.next == len {
            let file = slot.take().unwrap().file;
            return Ok(Some(Channel::Disk {
                file: Mutex::new(file),
                len,
            }));
        }
        Ok(None)
    }
}
const FRAMES: usize = 8192;
struct Block {
    number: usize,
    data: Vec<u8>,
}
pub(super) struct Reader {
    source: Arc<Channel>,
    blocks: Vec<Block>,
    failed: bool,
}
impl Reader {
    pub(super) fn new(source: Arc<Channel>) -> Self {
        Self {
            source,
            blocks: Vec::new(),
            failed: false,
        }
    }
    pub(super) fn needs_io(&self) -> bool {
        matches!(self.source.as_ref(), Channel::Disk { .. })
    }
    pub(super) fn failed(&self) -> bool {
        self.failed
    }
    pub(super) fn at(&mut self, i: usize) -> f32 {
        match self.source.as_ref() {
            Channel::Memory(pcm) => pcm[i],
            Channel::Disk { file, len } => {
                if self.failed {
                    return 0.;
                }
                let number = i / FRAMES;
                let index = if let Some(index) = self.blocks.iter().position(|b| b.number == number)
                {
                    index
                } else {
                    if self.blocks.len() < 4 {
                        self.blocks.push(Block {
                            number,
                            data: vec![0; FRAMES * 4],
                        });
                    }
                    let j = self.blocks.len() - 1;
                    let block = &mut self.blocks[j];
                    let start = number * FRAMES;
                    let count = (len - start).min(FRAMES) * 4;
                    let Ok(mut f) = file.lock() else {
                        self.failed = true;
                        return 0.;
                    };
                    if f.seek(SeekFrom::Start((start * 4) as u64))
                        .and_then(|_| f.read_exact(&mut block.data[..count]))
                        .is_err()
                    {
                        self.failed = true;
                        return 0.;
                    }
                    block.number = number;
                    j
                };
                if index > 0 {
                    self.blocks[..=index].rotate_right(1)
                }
                let off = (i % FRAMES) * 4;
                f32::from_le_bytes(self.blocks[0].data[off..off + 4].try_into().unwrap())
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn seeks_across_channel_blocks_and_rejects_incomplete_upload() {
        let n = FRAMES * 13 + 28;
        let bytes = (0..n)
            .flat_map(|i| (i as f32).to_le_bytes())
            .collect::<Vec<_>>();
        let mut pending = None;
        assert!(Upload::append(&mut pending, 1, 0, n, &bytes[..28])
            .unwrap()
            .is_none());
        assert!(Upload::append(&mut pending, 1, 8, n, &bytes[32..]).is_err());
        assert!(Upload::append(&mut pending, 2, 7, n, &bytes[28..]).is_err());
        let ch = Upload::append(&mut pending, 1, 7, n, &bytes[28..])
            .unwrap()
            .unwrap();
        let mut reader = Reader::new(Arc::new(ch));
        for i in (0..n).step_by(7).chain((0..n).rev().step_by(89)) {
            assert_eq!(reader.at(i), i as f32);
        }
        assert_eq!(reader.blocks.len(), 4);
        assert!(!reader.failed());
        assert!(pending.is_none());
        assert!(Upload::append(&mut pending, 2, 0, 1, &f32::NAN.to_le_bytes()).is_err());
    }
}
