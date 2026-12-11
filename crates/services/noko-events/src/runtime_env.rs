//! Bounded runtime environment generation frames.
//!
//! The channel carries newline-delimited JSON objects with `generation` and
//! `values` fields. The keys of the first frame define the immutable managed set.
use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Read};
use std::os::fd::AsRawFd;

use serde::Deserialize;
use thiserror::Error;

/// Maximum encoded frame size, including the terminating newline.
pub const MAX_FRAME_BYTES: usize = 1024 * 1024;
/// Maximum number of names managed by a channel.
pub const MAX_MANAGED_NAMES: usize = 4096;

/// An environment update. Values must never be logged.
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EnvironmentFrame {
    pub generation: u64,
    pub values: BTreeMap<String, Option<String>>,
}

impl std::fmt::Debug for EnvironmentFrame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("EnvironmentFrame")
            .field("generation", &self.generation)
            .field("managed_name_count", &self.values.len())
            .finish()
    }
}

#[derive(Debug, Error)]
pub enum FrameError {
    #[error("runtime environment channel must use a descriptor of at least 3")]
    InvalidDescriptor,
    #[error("runtime environment frame exceeds its size limit")]
    FrameTooLarge,
    #[error("runtime environment frame is not newline terminated")]
    Unterminated,
    #[error("runtime environment frame contains too many managed names")]
    TooManyNames,
    #[error("runtime environment generation must strictly increase")]
    NonIncreasingGeneration,
    #[error("runtime environment managed names changed")]
    ManagedNamesChanged,
    #[error("invalid runtime environment frame")]
    InvalidFrame,
    #[error("runtime environment channel I/O error")]
    Io(#[source] io::Error),
}

/// Stateful frame validator. Rejected frames never modify the accepted state.
#[derive(Default)]
pub struct FrameValidator {
    current: Option<EnvironmentFrame>,
}

impl FrameValidator {
    pub fn accept(&mut self, frame: EnvironmentFrame) -> Result<&EnvironmentFrame, FrameError> {
        if frame.values.len() > MAX_MANAGED_NAMES {
            return Err(FrameError::TooManyNames);
        }
        if frame.values.iter().any(|(name, value)| {
            name.is_empty()
                || name.contains(['=', '\0'])
                || value.as_ref().is_some_and(|v| v.contains('\0'))
        }) {
            return Err(FrameError::InvalidFrame);
        }
        if let Some(previous) = &self.current {
            if frame.generation <= previous.generation {
                return Err(FrameError::NonIncreasingGeneration);
            }
            if !frame.values.keys().eq(previous.values.keys()) {
                return Err(FrameError::ManagedNamesChanged);
            }
        }
        self.current = Some(frame);
        // The frame was just assigned above.
        self.current.as_ref().ok_or(FrameError::InvalidFrame)
    }
}

/// Reads bounded newline-delimited generation frames from an owned channel.
pub struct FrameReader<R> {
    reader: BufReader<R>,
    validator: FrameValidator,
    poisoned: bool,
}

impl<R: Read + AsRawFd> FrameReader<R> {
    /// Construct a reader only for a non-standard descriptor.
    pub fn new(reader: R) -> Result<Self, FrameError> {
        if reader.as_raw_fd() < 3 {
            return Err(FrameError::InvalidDescriptor);
        }
        Ok(Self {
            reader: BufReader::new(reader),
            validator: FrameValidator::default(),
            poisoned: false,
        })
    }

    /// Read and validate one frame; a clean EOF returns `None`.
    pub fn next_frame(&mut self) -> Result<Option<EnvironmentFrame>, FrameError> {
        if self.poisoned {
            return Err(FrameError::InvalidFrame);
        }
        let result = self.read_frame();
        if result.is_err() {
            self.poisoned = true;
        }
        result
    }

    fn read_frame(&mut self) -> Result<Option<EnvironmentFrame>, FrameError> {
        let mut bytes = Vec::new();
        let read = self
            .reader
            .by_ref()
            .take((MAX_FRAME_BYTES + 1) as u64)
            .read_until(b'\n', &mut bytes)
            .map_err(FrameError::Io)?;
        if read == 0 {
            return Ok(None);
        }
        if read > MAX_FRAME_BYTES {
            return Err(FrameError::FrameTooLarge);
        }
        if bytes.last() != Some(&b'\n') {
            return Err(FrameError::Unterminated);
        }
        let frame = serde_json::from_slice(&bytes).map_err(|_| FrameError::InvalidFrame)?;
        Ok(Some(self.validator.accept(frame)?.clone()))
    }
}

/// Forward a bounded async channel until EOF, cancellation, or a framing error.
pub async fn forward_frames<R: tokio::io::AsyncRead + Unpin>(
    reader: R,
    sender: tokio::sync::mpsc::Sender<EnvironmentFrame>,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<(), FrameError> {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt};
    let mut reader = tokio::io::BufReader::new(reader);
    let mut validator = FrameValidator::default();
    loop {
        let mut bytes = Vec::new();
        let mut bounded = (&mut reader).take((MAX_FRAME_BYTES + 1) as u64);
        let count = tokio::select! {
            () = cancel.cancelled() => return Ok(()),
            result = bounded.read_until(b'\n', &mut bytes) => result.map_err(FrameError::Io)?,
        };
        if count == 0 {
            return Ok(());
        }
        if count > MAX_FRAME_BYTES {
            return Err(FrameError::FrameTooLarge);
        }
        if bytes.last() != Some(&b'\n') {
            return Err(FrameError::Unterminated);
        }
        let frame = serde_json::from_slice(&bytes).map_err(|_| FrameError::InvalidFrame)?;
        let frame = validator.accept(frame)?.clone();
        tokio::select! {
            () = cancel.cancelled() => return Ok(()),
            result = sender.send(frame) => if result.is_err() { return Ok(()); },
        }
    }
}
