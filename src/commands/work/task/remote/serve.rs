use super::{
    FailureKind,
    client::{GraphqlTransport, payload},
    do_takeover, local_task,
};
use crate::{cli::exit::ExitStatus, composition::Composition};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;
const QUERY: &str = "query($traits:[String!]){tasksAwaitingHandover(traits:$traits){tasks{taskId handoverId needsAnswer createdAt} errors{code}}}";
pub(super) async fn execute(
    ctx: &Composition,
    root: &Path,
    values: &BTreeMap<String, String>,
    flags: &BTreeSet<String>,
    cancel: CancellationToken,
    client: Arc<dyn GraphqlTransport>,
    traits: Option<Vec<String>>,
) -> ExitStatus {
    let interval = match values.get("poll-interval-ms").map(|v| v.parse::<u64>()) {
        None => 5000,
        Some(Ok(v)) if v > 0 => v,
        _ => {
            eprintln!("--poll-interval-ms must be a positive integer");
            return ExitStatus::Usage;
        }
    };
    loop {
        if cancel.is_cancelled() {
            return ExitStatus::Success;
        }
        let request = client.post(QUERY, json!({"traits":traits}));
        let result = tokio::select! {
            _ = cancel.cancelled() => return ExitStatus::Success,
            result = request => result,
        };
        let data = match result {
            Ok(v) => v,
            Err(e) => {
                eprintln!("{e}");
                return ExitStatus::Failure;
            }
        };
        let response = match payload(&data, "tasksAwaitingHandover") {
            Ok(v) => v,
            Err(e) => {
                eprintln!("{e}");
                return ExitStatus::Failure;
            }
        };
        let Some(tasks) = response.get("tasks").and_then(Value::as_array) else {
            eprintln!("invalid GraphQL response");
            return ExitStatus::Failure;
        };
        let mut candidates: Vec<_> = tasks
            .iter()
            .filter(|v| v.get("needsAnswer").and_then(Value::as_bool) == Some(false))
            .filter_map(|v| {
                Some((
                    v.get("createdAt")?.as_str()?,
                    v.get("taskId")?.as_str()?,
                    v.get("handoverId")?.as_str()?,
                ))
            })
            .filter(|(_, id, _)| local_task(root, id).is_ok())
            .collect();
        candidates.sort();
        if let Some((_, id, handover)) = candidates.first() {
            let status = match do_takeover(
                ctx,
                root,
                id,
                values,
                flags,
                cancel.child_token(),
                client.clone(),
                traits.clone(),
                Some((*handover).to_owned()),
            )
            .await
            {
                Ok(result) => result,
                Err(error) => {
                    eprintln!("{}", error.message);
                    if error.kind == FailureKind::Fatal {
                        return error.status;
                    }
                    super::TakeoverResult {
                        status: error.status,
                        handover_id: None,
                    }
                }
            };
            let mut output = json!({"taskId": id, "handoverId": status.handover_id.as_deref().unwrap_or(handover), "status": status.status.code()});
            output.sort_all_objects();
            println!("{output}");
            if flags.contains("once") {
                return status.status;
            }
        } else if flags.contains("once") {
            return ExitStatus::Success;
        }
        tokio::select! { _ = cancel.cancelled() => return ExitStatus::Success, _ = tokio::time::sleep(Duration::from_millis(interval)) => {} }
    }
}
