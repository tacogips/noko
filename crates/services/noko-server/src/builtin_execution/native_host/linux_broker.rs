//! Host-owned one-shot Linux broker provisions, scoped to a single node.
use noko_adapter::{
    LinuxBroker, LinuxBrokerExecution, LinuxBrokerPort, LinuxBrokerReport, OwnedLinuxBrokerPort,
};
use noko_graphql::execution::ExecutionRejection;
use noko_procrun::ShutdownProof;
use noko_sandbox::{
    ContainerRuntime, ResolvedContainer,
    mount_broker::{HostEngineConfig, HostNativeGrant},
};
use std::{
    collections::VecDeque,
    future::Future,
    os::unix::net::UnixStream,
    path::PathBuf,
    pin::Pin,
    sync::{Arc, Mutex},
};

struct Provision {
    target: ResolvedContainer,
    port: OwnedLinuxBrokerPort,
}

/// A trusted host authority for one node, with an explicit provision for each run.
/// Enqueued grants retain custody even if the server or route is dropped.
pub struct LinuxNodeBroker {
    engine: Arc<HostEngineConfig>,
    runtime: ContainerRuntime,
    runner: PathBuf,
    provisions: Mutex<VecDeque<Provision>>,
}

impl LinuxNodeBroker {
    /// Configure an exact engine and runtime authority for the node.
    pub fn new(
        engine: Arc<HostEngineConfig>,
        runtime: ContainerRuntime,
        runner: PathBuf,
    ) -> Result<Arc<Self>, &'static str> {
        let broker = Arc::new(Self {
            engine,
            runtime,
            runner,
            provisions: Mutex::new(VecDeque::new()),
        });
        LinuxBroker::new(
            broker.engine.clone(),
            runtime,
            broker.runner.clone(),
            broker.clone(),
        )?;
        Ok(broker)
    }

    /// Supply a fresh one-shot grant and authenticated principal for a future run.
    /// The target is host authority; the grant independently verifies it at execution.
    pub fn provision(
        &self,
        target: ResolvedContainer,
        grant: HostNativeGrant,
        principal: UnixStream,
    ) -> Result<(), &'static str> {
        let port = OwnedLinuxBrokerPort::new(grant, principal);
        if target.runtime() != self.runtime || target.runner_path() != self.runner {
            return Err("target differs from broker authority");
        }
        let mut queue = self
            .provisions
            .lock()
            .map_err(|_| "broker provision queue unavailable")?;
        queue.push_back(Provision { target, port });
        Ok(())
    }

    pub(super) fn bind(self: &Arc<Self>) -> Result<Arc<LinuxBroker>, ExecutionRejection> {
        LinuxBroker::new(
            self.engine.clone(),
            self.runtime,
            self.runner.clone(),
            self.clone(),
        )
        .map(Arc::new)
        .map_err(|_| super::invalid())
    }
}

impl LinuxBrokerPort for LinuxNodeBroker {
    fn execute<'a>(
        &'a self,
        request: LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = LinuxBrokerReport> + Send + 'a>> {
        let provision = take_matching(&self.provisions, |item| item.target == *request.target);
        Box::pin(async move {
            match provision {
                Some(provision) => provision.port.execute(request).await,
                None => LinuxBrokerReport {
                    result: Err("no matching host broker provision".into()),
                    shutdown: ShutdownProof::Unverified,
                },
            }
        })
    }
}

// A mismatch leaves the first authority in place; a match removes it atomically.
fn take_matching<T>(queue: &Mutex<VecDeque<T>>, matches: impl FnOnce(&T) -> bool) -> Option<T> {
    let mut queue = queue.lock().ok()?;
    if queue.front().is_some_and(matches) {
        queue.pop_front()
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mismatches_do_not_consume_and_matching_authority_is_one_shot() {
        let queue = Mutex::new(VecDeque::from(["approved-a", "approved-b"]));
        assert_eq!(take_matching(&queue, |item| *item == "other"), None);
        assert_eq!(take_matching(&queue, |item| *item == "approved-b"), None);
        assert_eq!(
            take_matching(&queue, |item| *item == "approved-a"),
            Some("approved-a")
        );
        assert_eq!(take_matching(&queue, |item| *item == "approved-a"), None);
        assert_eq!(
            take_matching(&queue, |item| *item == "approved-b"),
            Some("approved-b")
        );
        assert_eq!(take_matching(&queue, |_| true), None);
    }
}
