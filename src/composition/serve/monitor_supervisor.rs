//! Lifecycle-owned monitor tasks. Target discovery must supply opted-in targets.
use std::{collections::HashMap, sync::Arc};

use noko_clock::Clock;
use noko_orchestrator::monitor::instance::{
    MonitorConfig, MonitorMode, MonitorTarget, monitor_instance,
};
use noko_redact::Redactor;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;

struct Attachment {
    cancel: CancellationToken,
    task: JoinHandle<Result<(), String>>,
}

pub(super) struct MonitorSupervisor {
    cancel: CancellationToken,
    clock: Arc<dyn Clock>,
    redactor: Redactor,
    attachments: HashMap<String, Attachment>,
    owner: Option<Arc<noko_flock::LockFile>>,
}

impl MonitorSupervisor {
    pub(super) fn new(
        cancel: CancellationToken,
        clock: Arc<dyn Clock>,
        redactor: Redactor,
    ) -> Self {
        Self {
            cancel: cancel.child_token(),
            clock,
            redactor,
            attachments: HashMap::new(),
            owner: None,
        }
    }

    pub(super) fn retain_owner(&mut self, owner: Arc<noko_flock::LockFile>) {
        self.owner = Some(owner);
    }

    // Await the old attachment before allocating a new epoch.
    pub(super) async fn on_forced_resume(
        &mut self,
        id: String,
        enabled: bool,
        target: Arc<dyn MonitorTarget>,
        config: MonitorConfig,
    ) -> Result<(), String> {
        if let Some(old) = self.attachments.remove(&id) {
            old.cancel.cancel();
            let failure = match old.task.await {
                Ok(Ok(())) => None,
                Ok(Err(error)) => Some(error),
                Err(error) => Some(error.to_string()),
            };
            if let Some(error) = failure {
                eprintln!(
                    "monitor {id} previous attachment failed: {}",
                    self.redactor.redact_str(&error)
                );
            }
        }
        if !enabled || self.cancel.is_cancelled() {
            return Ok(());
        }
        let cancel = self.cancel.child_token();
        let future = monitor_instance(
            MonitorMode::Serve,
            true,
            target,
            self.clock.clone(),
            self.redactor.clone(),
            config,
            cancel.clone(),
        );
        let owner = self.owner.clone();
        let task = tokio::spawn(async move {
            let _owner = owner;
            future.await
        });
        self.attachments.insert(id, Attachment { cancel, task });
        Ok(())
    }

    pub(super) fn attachment_finished(&self, id: &str) -> bool {
        self.attachments
            .get(id)
            .is_none_or(|attachment| attachment.task.is_finished())
    }

    pub(super) async fn shutdown(&mut self) -> Result<(), String> {
        self.cancel.cancel();
        let mut errors = Vec::new();
        for (id, attachment) in self.attachments.drain() {
            match attachment.task.await {
                Ok(Ok(())) => {}
                Ok(Err(error)) => errors.push(format!(
                    "monitor {id} failed: {}",
                    self.redactor.redact_str(&error)
                )),
                Err(error) => errors.push(format!(
                    "monitor {id} task failed: {}",
                    self.redactor.redact_str(&error.to_string())
                )),
            }
        }
        if errors.is_empty() {
            Ok(())
        } else {
            Err(errors.join(", "))
        }
    }
}

impl Drop for MonitorSupervisor {
    fn drop(&mut self) {
        self.cancel.cancel();
        for attachment in self.attachments.values() {
            attachment.task.abort();
        }
    }
}

#[cfg(test)]
#[path = "monitor_supervisor_tests.rs"]
mod tests;
