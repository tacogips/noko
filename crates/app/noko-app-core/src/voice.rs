//! Pure speech segmentation and private WAV inbox storage.
use std::{collections::VecDeque, io, time::Duration};

mod inbox;
mod listen;
pub use inbox::{Inbox, Retention, wav_bytes};
pub use listen::{ListenError, listen};

/// PCM capture adapter. Samples must be 16 kHz, mono, signed 16-bit PCM.
pub trait CaptureSource {
    /// Enumerate available input devices.
    fn devices(&self) -> io::Result<Vec<String>>;
    /// Read a block of PCM, returning zero at end of stream.
    fn read(&mut self, samples: &mut [i16]) -> io::Result<usize>;
}

/// Timing settings for the detector.
#[derive(Debug, Clone, Copy)]
pub struct VadConfig {
    /// Speech onset threshold in dBFS; release is six dB lower.
    pub threshold_dbfs: f64,
    pub pre_roll: Duration,
    pub min_speech: Duration,
    pub hangover: Duration,
    pub max_segment: Duration,
}
impl Default for VadConfig {
    fn default() -> Self {
        Self {
            threshold_dbfs: -45.0,
            pre_roll: Duration::from_millis(200),
            min_speech: Duration::from_millis(100),
            hangover: Duration::from_millis(500),
            max_segment: Duration::from_secs(30),
        }
    }
}
const FRAME: usize = 160;
fn samples(d: Duration) -> usize {
    usize::try_from(d.as_millis().saturating_mul(16)).unwrap_or(usize::MAX)
}
/// Stateful VAD using 10 ms RMS windows and 6 dB hysteresis.
pub struct Vad {
    config: VadConfig,
    pending: Vec<i16>,
    pre: VecDeque<i16>,
    segment: Vec<i16>,
    voiced: usize,
    silence: usize,
    active: bool,
}
impl Vad {
    pub fn new(config: VadConfig) -> Self {
        Self {
            config,
            pending: Vec::new(),
            pre: VecDeque::new(),
            segment: Vec::new(),
            voiced: 0,
            silence: 0,
            active: false,
        }
    }
    /// Push arbitrary-sized PCM blocks and return completed utterances.
    pub fn push(&mut self, pcm: &[i16]) -> Vec<Vec<i16>> {
        self.pending.extend_from_slice(pcm);
        let mut completed = Vec::new();
        while self.pending.len() >= FRAME {
            let frame: Vec<_> = self.pending.drain(..FRAME).collect();
            self.frame(&frame, &mut completed);
        }
        completed
    }
    fn frame(&mut self, frame: &[i16], completed: &mut Vec<Vec<i16>>) {
        let rms = (frame.iter().map(|&s| f64::from(s).powi(2)).sum::<f64>() / frame.len() as f64)
            .sqrt()
            / 32768.0;
        let threshold = if self.active {
            10_f64.powf((self.config.threshold_dbfs - 6.0) / 20.0)
        } else {
            10_f64.powf(self.config.threshold_dbfs / 20.0)
        };
        let speech = rms >= threshold;
        let limit = samples(self.config.max_segment).max(1);
        if !self.active && speech {
            self.active = true;
            let keep = limit.saturating_sub(1);
            while self.pre.len() > keep {
                self.pre.pop_front();
            }
            self.segment.extend(self.pre.drain(..));
        }
        if self.active {
            let mut remaining = frame;
            while !remaining.is_empty() && self.active {
                let take = remaining.len().min(limit - self.segment.len());
                self.segment.extend_from_slice(&remaining[..take]);
                remaining = &remaining[take..];
                if speech {
                    self.voiced += take;
                    self.silence = 0;
                } else {
                    self.silence += take;
                }
                if self.segment.len() == limit
                    || (!speech && self.silence >= samples(self.config.hangover))
                {
                    self.finish(completed);
                    if speech && !remaining.is_empty() {
                        self.active = true;
                    }
                }
            }
        } else {
            self.pre.extend(frame);
            let max = samples(self.config.pre_roll).min(limit.saturating_sub(1));
            while self.pre.len() > max {
                self.pre.pop_front();
            }
        }
    }

    fn finish(&mut self, completed: &mut Vec<Vec<i16>>) {
        if self.voiced >= samples(self.config.min_speech) {
            completed.push(std::mem::take(&mut self.segment));
        } else {
            self.segment.clear();
        }
        self.active = false;
        self.voiced = 0;
        self.silence = 0;
    }
    /// Flush pending samples and the current utterance.
    pub fn flush(&mut self) -> Vec<Vec<i16>> {
        let mut completed = Vec::new();
        if !self.pending.is_empty() {
            let frame = std::mem::take(&mut self.pending);
            self.frame(&frame, &mut completed);
        }
        if self.active {
            self.finish(&mut completed);
        }
        completed
    }
}
