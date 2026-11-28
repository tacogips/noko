use crate::{CommandSpec, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;
pub(crate) async fn run(
    _spec: CommandSpec,
    _cancel: CancellationToken,
) -> Result<RunResult, ProcrunError> {
    Err(ProcrunError::Unsupported)
}
