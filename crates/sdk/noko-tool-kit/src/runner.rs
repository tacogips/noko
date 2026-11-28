use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio::io::AsyncRead;
use tokio_util::sync::CancellationToken;

pub type EnvMap = BTreeMap<String, String>;
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunResult {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
}
pub trait ProgressWriter: Send + Sync {
    fn write_progress(&self, message: &str);
}
pub trait Runner: Send + Sync {
    fn run<'a>(
        &'a self,
        cancel: CancellationToken,
        args: &'a [String],
        env: &'a EnvMap,
        stdin: Option<&'a mut (dyn AsyncRead + Unpin + Send)>,
    ) -> Pin<Box<dyn Future<Output = RunResult> + Send + 'a>>;
}
