//! Non-repeating manager-link orchestration.
use crate::{LinkProgress, LinkStep};
use noko_plugin_gmarketing_core::{Action, PolicyError};
use std::{future::Future, pin::Pin};

/// Executes one manager-link operation. Implementations must not retry steps.
pub trait LinkExecutor {
    type Error;
    fn manager(&self) -> &str;
    fn client(&self) -> &str;
    fn execute<'a>(
        &'a self,
        step: LinkStep,
        validate_only: bool,
    ) -> Pin<Box<dyn Future<Output = Result<(), Self::Error>> + Send + 'a>>;
}

#[derive(Debug, thiserror::Error)]
pub enum LinkError<E: std::error::Error + 'static> {
    #[error(transparent)]
    Policy(#[from] PolicyError),
    #[error("manager link step failed: {0}")]
    Step(E),
    #[error("manager link execution is halted")]
    Halted,
}

/// Run each remaining step once; plan never calls the executor.
pub async fn link<E: LinkExecutor>(
    executor: &E,
    action: Action,
    manager: &str,
    client: &str,
    confirm_manager: Option<&str>,
    confirm_client: Option<&str>,
    progress: &mut LinkProgress,
) -> Result<(), LinkError<E::Error>>
where
    E::Error: std::error::Error + 'static,
{
    if executor.manager() != manager || executor.client() != client {
        return Err(PolicyError::CustomerConfirmation.into());
    }
    if manager.is_empty()
        || client.is_empty()
        || !manager.bytes().all(|b| b.is_ascii_digit())
        || !client.bytes().all(|b| b.is_ascii_digit())
    {
        return Err(PolicyError::InvalidResource.into());
    }
    if action == Action::Apply
        && (confirm_manager != Some(manager) || confirm_client != Some(client))
    {
        return Err(PolicyError::CustomerConfirmation.into());
    }
    if action == Action::Plan {
        return Ok(());
    }
    let mut validation_progress = LinkProgress::default();
    let active = if action == Action::Validate {
        &mut validation_progress
    } else {
        progress
    };
    if active.halted {
        return Err(LinkError::Halted);
    }
    while let Some(step) = active.next_step() {
        match executor.execute(step, action == Action::Validate).await {
            Ok(()) => {
                active.record(step, true);
            }
            Err(error) => {
                active.record(step, false);
                return Err(LinkError::Step(error));
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    struct Mock(Mutex<Vec<LinkStep>>, LinkStep);
    impl LinkExecutor for Mock {
        type Error = std::io::Error;
        fn manager(&self) -> &str {
            "1"
        }
        fn client(&self) -> &str {
            "2"
        }
        fn execute<'a>(
            &'a self,
            step: LinkStep,
            _: bool,
        ) -> Pin<Box<dyn Future<Output = Result<(), Self::Error>> + Send + 'a>> {
            Box::pin(async move {
                self.0.lock().unwrap().push(step);
                if step == self.1 {
                    Err(std::io::Error::other("failed"))
                } else {
                    Ok(())
                }
            })
        }
    }
    #[tokio::test]
    async fn failures_halt_without_repeating_invite() {
        for failed in [LinkStep::Lookup, LinkStep::Accept] {
            let mock = Mock(Mutex::new(vec![]), failed);
            let mut progress = LinkProgress::default();
            assert!(
                link(
                    &mock,
                    Action::Apply,
                    "1",
                    "2",
                    Some("1"),
                    Some("2"),
                    &mut progress
                )
                .await
                .is_err()
            );
            assert_eq!(progress.next_step(), None);
            assert_eq!(
                mock.0
                    .lock()
                    .unwrap()
                    .iter()
                    .filter(|s| **s == LinkStep::Invite)
                    .count(),
                1
            );
        }
    }
}
