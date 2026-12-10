use serde::{Deserialize, Serialize};

/// Relative location of a playback session under the configured cache.
pub const PHONE_AUDIO_SESSION_PATH: &str = "phone-audio/session.json";
/// Relative location of a listener session under the configured cache.
pub const LISTENER_SESSION_PATH: &str = "phone-listener/session.json";
pub const AUDIO_INPUT_EVENTS_PATH: &str = "phone-listener/audio-input-events.jsonl";
pub const AUDIO_CHUNKS_PATH: &str = "phone-listener/chunks";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PhoneAudioSession {
    pub device_id: String,
    pub device_name: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ListenerSession {
    pub device_id: String,
    pub device_name: String,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioInputEventKind {
    Speech,
    Silence,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioInputEvent {
    pub seq: u64,
    pub kind: AudioInputEventKind,
}
/// Produce a stable, sortable chunk file name.
#[must_use]
pub fn chunk_name(seq: u64) -> String {
    format!("chunk-{seq:020}.wav")
}

/// Detect speech transitions using an RMS threshold and consecutive quiet frames.
#[derive(Debug, Clone)]
pub struct RmsDetector {
    threshold: f32,
    hangover_frames: usize,
    quiet: usize,
    speaking: bool,
    seq: u64,
}
impl RmsDetector {
    #[must_use]
    pub fn new(threshold: f32, hangover_frames: usize) -> Self {
        Self {
            threshold,
            hangover_frames,
            quiet: 0,
            speaking: false,
            seq: 0,
        }
    }
    pub fn process(&mut self, samples: &[f32]) -> Option<AudioInputEvent> {
        let rms = if samples.is_empty() {
            0.0
        } else {
            (samples.iter().map(|x| x * x).sum::<f32>() / samples.len() as f32).sqrt()
        };
        let kind = if rms >= self.threshold && !samples.is_empty() {
            self.quiet = 0;
            if self.speaking {
                return None;
            }
            self.speaking = true;
            AudioInputEventKind::Speech
        } else {
            if !self.speaking {
                return None;
            }
            self.quiet = self.quiet.saturating_add(1);
            if self.quiet < self.hangover_frames.max(1) {
                return None;
            }
            self.speaking = false;
            AudioInputEventKind::Silence
        };
        self.seq = self.seq.checked_add(1)?;
        Some(AudioInputEvent {
            seq: self.seq,
            kind,
        })
    }
}
