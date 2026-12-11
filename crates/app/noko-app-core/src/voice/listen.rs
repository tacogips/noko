use super::{CaptureSource, Inbox, Vad};
use std::{io, time::SystemTime};

/// A capture or private inbox failure during listening.
#[derive(Debug, thiserror::Error)]
pub enum ListenError {
    #[error("capture failed: {0}")]
    Capture(#[from] io::Error),
    #[error("inbox failed: {0}")]
    Inbox(#[from] noko_fsafe::FsafeError),
}

/// Consume PCM until cancellation or EOF, flushing any partial utterance.
/// The caller supplies unique names and the clock to make the driver deterministic.
/// Cancellation is checked before each capture read; a blocking source must provide
/// its own mechanism for interrupting an in-flight read.
pub fn listen(
    source: &mut dyn CaptureSource,
    vad: &mut Vad,
    inbox: &Inbox,
    mut cancelled: impl FnMut() -> bool,
    mut next_segment: impl FnMut() -> (String, SystemTime),
) -> Result<usize, ListenError> {
    let mut count = 0;
    let mut buffer = [0_i16; 1600];
    while !cancelled() {
        let n = source.read(&mut buffer)?;
        if n > buffer.len() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "capture returned an invalid sample count",
            )
            .into());
        }
        if n == 0 {
            break;
        }
        for segment in vad.push(&buffer[..n]) {
            let (name, now) = next_segment();
            inbox.write(&name, &segment, now)?;
            count += 1;
        }
    }
    for segment in vad.flush() {
        let (name, now) = next_segment();
        inbox.write(&name, &segment, now)?;
        count += 1;
    }
    Ok(count)
}
