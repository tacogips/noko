//! Codex executor for platforms without the Unix app-server runtime.
//!
//! The Codex driver depends on Unix process groups, descriptor-based
//! credential checks and a private `CODEX_HOME`, so on other platforms the
//! driver keeps the same constructor and `Executor` surface but refuses to
//! open sessions with a typed error.
use std::sync::Arc;

use noko_clock::Clock;

use crate::{
    core::{AgentError, SessionConfig},
    executor::{BoxFuture, ClientHandle, Executor, Session},
};

/// Message returned when a Codex session is requested on this platform.
const UNSUPPORTED_PLATFORM_MESSAGE: &str = "Codex is not supported on this platform";

/// Codex executor that rejects every session on unsupported platforms.
pub struct CodexDriver {
    _private: (),
}

impl CodexDriver {
    /// Accepts the shared clock for signature parity with the Unix driver.
    pub fn new(_clock: Arc<dyn Clock>) -> Self {
        Self { _private: () }
    }
}

impl Executor for CodexDriver {
    fn open_session(
        &self,
        _config: SessionConfig,
        _client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async {
            Err(AgentError::InvalidParams(
                UNSUPPORTED_PLATFORM_MESSAGE.into(),
            ))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::{
        AuthCoordinationPolicy, ChildEnvironment, EnvMap, PermissionDecision, PermissionMode,
        PermissionPrompt, RetryPolicy, Vendor,
    };
    use tokio_util::sync::CancellationToken;

    struct DenyClient;
    impl ClientHandle for DenyClient {
        fn request_permission(
            &self,
            _: CancellationToken,
            _: PermissionPrompt,
        ) -> BoxFuture<'_, PermissionDecision> {
            Box::pin(async { PermissionDecision::Cancelled })
        }
    }

    fn codex_config() -> SessionConfig {
        SessionConfig {
            vendor: Vendor::Codex,
            protocol_version: "1.0".into(),
            model: None,
            system_prompt: None,
            working_dir: None,
            executable: None,
            arguments: vec![],
            env: EnvMap::new(),
            extra_env: ChildEnvironment::new(),
            base_url: None,
            provider_name: None,
            api_key_env: None,
            effort: None,
            web_search: false,
            tool_policy_preset: None,
            permissions: PermissionMode::None,
            mcp_servers: vec![],
            vendor_session_id: None,
            session_reuse: false,
            retry: RetryPolicy {
                max_attempts: 1,
                initial_delay_ms: 0,
                max_delay_ms: 0,
            },
            cursor_api: None,
            codex_auth_coordination: AuthCoordinationPolicy::default(),
        }
    }

    #[tokio::test]
    async fn unsupported_codex_driver_rejects_sessions_with_typed_error() {
        let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
        let result = driver
            .open_session(codex_config(), Arc::new(DenyClient))
            .await;
        match result {
            Err(AgentError::InvalidParams(message)) => {
                assert_eq!(message, UNSUPPORTED_PLATFORM_MESSAGE);
            }
            Err(other) => panic!("unexpected error: {other}"),
            Ok(_) => panic!("unsupported Codex driver opened a session"),
        }
    }
}
