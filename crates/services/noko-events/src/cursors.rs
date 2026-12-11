//! Root-confined durable offsets.
use crate::EventError;
use std::{future::Future, path::Path};
const MAX_CURSOR_BYTES: usize = 8 * 1024 * 1024;

pub struct CursorStore {
    root: noko_fsafe::Root,
}
impl CursorStore {
    pub fn open(root: &Path) -> Result<Self, EventError> {
        Ok(Self {
            root: noko_fsafe::Root::open(root, true, None)?,
        })
    }
    pub fn read(&self, path: &str) -> Result<Vec<u8>, EventError> {
        Ok(self.root.read_file(path, MAX_CURSOR_BYTES as u64)?)
    }
    pub fn write(&self, path: &str, value: &[u8]) -> Result<(), EventError> {
        if value.len() > MAX_CURSOR_BYTES {
            return Err(EventError::Invalid("cursor exceeds size limit".into()));
        }
        self.root.write_atomic(path, value, 0o600)?;
        Ok(())
    }
    pub async fn commit_after_settle<F>(
        &self,
        path: &str,
        value: &[u8],
        dispatches: Vec<F>,
    ) -> Result<(), EventError>
    where
        F: Future<Output = Result<(), EventError>>,
    {
        let mut pending: Vec<_> = dispatches
            .into_iter()
            .map(|future| Some(Box::pin(future)))
            .collect();
        let mut error = None;
        std::future::poll_fn(|cx| {
            let mut all_settled = true;
            for future in &mut pending {
                if let Some(current) = future {
                    match current.as_mut().poll(cx) {
                        std::task::Poll::Ready(result) => {
                            if let Err(e) = result {
                                error = Some(e);
                            }
                            *future = None;
                        }
                        std::task::Poll::Pending => all_settled = false,
                    }
                }
            }
            if all_settled {
                std::task::Poll::Ready(())
            } else {
                std::task::Poll::Pending
            }
        })
        .await;
        if let Some(error) = error {
            return Err(error);
        }
        self.write(path, value)
    }
}
