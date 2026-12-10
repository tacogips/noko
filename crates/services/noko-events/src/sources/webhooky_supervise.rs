//! Pure restart policy for Webhooky streams.
use noko_plugin::launcher::{PluginLaunchError, StreamEnd, StreamExit};
use std::time::Duration;

#[derive(Debug, PartialEq, Eq)]
pub enum NextStep {
    Stop,
    RestartNow,
    RestartAfter(Duration),
    FailClosed(&'static str),
}

pub fn next_step(
    outcome: &Result<StreamExit, PluginLaunchError>,
    productive: bool,
    backoff: &mut Duration,
) -> NextStep {
    match outcome {
        Err(PluginLaunchError::Cancelled) => NextStep::Stop,
        Ok(exit) if exit.end == StreamEnd::Deadline || (!exit.signaled && exit.exit_code == 0) => {
            *backoff = Duration::from_secs(1);
            NextStep::RestartNow
        }
        Ok(exit) if !exit.signaled && matches!(exit.exit_code, 2 | 4) => {
            NextStep::FailClosed("webhooky configuration rejected")
        }
        Err(PluginLaunchError::GrantDenied | PluginLaunchError::HostScopesRequireIpc) => {
            NextStep::FailClosed("webhooky grant rejected")
        }
        _ => {
            if productive {
                *backoff = Duration::from_secs(1);
            }
            let delay = *backoff;
            *backoff = backoff.saturating_mul(2).min(Duration::from_secs(60));
            NextStep::RestartAfter(delay)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn exit(code: i32, end: StreamEnd) -> Result<StreamExit, PluginLaunchError> {
        Ok(StreamExit {
            exit_code: code,
            signaled: false,
            records: 0,
            discarded_oversized: 0,
            end,
        })
    }
    #[test]
    fn restart_policy_covers_exits_grants_and_productivity() {
        let mut delay = Duration::from_secs(1);
        for code in [2, 4] {
            assert!(matches!(
                next_step(&exit(code, StreamEnd::Exited), false, &mut delay),
                NextStep::FailClosed(_)
            ));
        }
        for error in [
            PluginLaunchError::GrantDenied,
            PluginLaunchError::HostScopesRequireIpc,
        ] {
            assert!(matches!(
                next_step(&Err(error), false, &mut delay),
                NextStep::FailClosed(_)
            ));
        }
        for seconds in [1, 2, 4] {
            assert_eq!(
                next_step(&exit(5, StreamEnd::Exited), false, &mut delay),
                NextStep::RestartAfter(Duration::from_secs(seconds))
            );
        }
        assert_eq!(
            next_step(&exit(5, StreamEnd::Exited), true, &mut delay),
            NextStep::RestartAfter(Duration::from_secs(1))
        );
        assert_eq!(
            next_step(&exit(5, StreamEnd::Deadline), false, &mut delay),
            NextStep::RestartNow
        );
        assert_eq!(delay, Duration::from_secs(1));
        assert_eq!(
            next_step(&Err(PluginLaunchError::Cancelled), false, &mut delay),
            NextStep::Stop
        );
    }
}
