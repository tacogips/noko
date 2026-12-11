//! Adapter from configured LLM transports to strategy extraction.
use noko_plugin_web_core::llm_config::{LlmConfig, LlmMode};
use noko_plugin_web_strategy::{Item, LlmExtractor, StrategyError};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;

/// LLM execution failed or its response could not be safely redacted.
#[derive(Debug, thiserror::Error)]
pub enum LlmAdapterError {
    #[error("LLM execution failed")]
    Execution,
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
}

/// An LLM adapter whose environment is provided by the application.
#[derive(Clone)]
pub struct LlmAdapter {
    config: LlmConfig,
    env: BTreeMap<String, String>,
}

impl LlmAdapter {
    /// Build an optional adapter from the configuration document.
    pub fn from_config(
        document: &Value,
        env: &BTreeMap<String, String>,
    ) -> Result<Option<Self>, String> {
        let config = LlmConfig::from_document(document).map_err(str::to_owned)?;
        Ok(config.map(|config| Self {
            config,
            env: env.clone(),
        }))
    }

    /// Request and parse a JSON completion on an owned runtime thread.
    pub fn complete_json(&self, prompt: &str) -> Result<Value, LlmAdapterError> {
        let this = self.clone();
        let prompt = prompt.to_owned();
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| LlmAdapterError::Execution)?;
            let value = runtime.block_on(this.request(&prompt)).map_err(|error| {
                if error
                    .downcast_ref::<noko_redact::RedactionFailure>()
                    .is_some()
                {
                    LlmAdapterError::Redaction(noko_redact::RedactionFailure)
                } else {
                    LlmAdapterError::Execution
                }
            })?;
            let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
            if let Some(secret) = this
                .config
                .api_key_env
                .as_ref()
                .and_then(|name| this.env.get(name))
            {
                redactor.register_exact_secret(secret);
            }
            let input = serde_json::to_string(&value).map_err(|_| LlmAdapterError::Execution)?;
            let output = redactor.scrub_json_response(&input)?;
            serde_json::from_str(&output).map_err(|_| LlmAdapterError::Execution)
        })
        .join()
        .map_err(|_| LlmAdapterError::Execution)?
    }

    async fn request(
        &self,
        prompt: &str,
    ) -> Result<Value, Box<dyn std::error::Error + Send + Sync>> {
        let secret = match &self.config.api_key_env {
            Some(name) => Some(
                self.env
                    .get(name)
                    .filter(|v| !v.is_empty())
                    .ok_or("LLM secret unavailable")?,
            ),
            None => None,
        };
        if self.config.mode == LlmMode::Http {
            let endpoint = url::Url::parse(
                self.config
                    .endpoint
                    .as_deref()
                    .ok_or("LLM endpoint unavailable")?,
            )?;
            let body =
                json!({"model":self.config.model,"messages":[{"role":"user","content":prompt}]});
            return noko_plugin_web_llm::http_authorized(
                &endpoint,
                &body,
                secret.map(String::as_str),
            )
            .await;
        }
        let argv = self
            .config
            .command
            .clone()
            .unwrap_or_else(|| vec!["noko-ai-agents".to_owned()]);
        let executable =
            resolve_executable(&argv[0], &self.env).ok_or("LLM executable unavailable")?;
        let mut environment = Vec::new();
        for key in ["PATH", "HOME", "TMPDIR"] {
            if let Some(value) = self.env.get(key) {
                environment.push((key.to_owned(), value.clone()));
            }
        }
        if let (Some(name), Some(secret)) = (&self.config.api_key_env, secret) {
            environment.push((name.clone(), secret.clone()));
        }
        let mut args = argv[1..].to_vec();
        if self.config.mode == LlmMode::Acp && self.config.command.is_none() {
            args.push("server".into());
        }
        if self.config.mode == LlmMode::Command && self.config.command.is_none() {
            if self.config.model.is_some() {
                return Err(
                    "the default command transport does not support model selection".into(),
                );
            }
            args.extend(["client".into(), "--prompt".into(), "-".into()]);
            if let Some(vendor) = &self.config.vendor {
                args.extend(["--vendor".into(), vendor.clone()]);
            }
        }
        if self.config.mode == LlmMode::Acp {
            if let Some(vendor) = &self.config.vendor {
                args.extend(["--vendor".into(), vendor.clone()]);
            }
            noko_plugin_web_llm::acp::run_with_model(
                &executable,
                &args,
                &environment,
                Path::new("/"),
                prompt,
                self.config.model.as_deref(),
                CancellationToken::new(),
            )
            .await
        } else if self.config.command.is_none() {
            noko_plugin_web_llm::agent_client(
                &executable,
                &args,
                &environment,
                prompt,
                CancellationToken::new(),
            )
            .await
        } else {
            noko_plugin_web_llm::command(
                &executable,
                &args,
                &environment,
                prompt,
                CancellationToken::new(),
            )
            .await
        }
    }
}

fn resolve_executable(name: &str, env: &BTreeMap<String, String>) -> Option<PathBuf> {
    let path = Path::new(name);
    if path.is_absolute() {
        return Some(path.to_owned());
    }
    if path.components().count() != 1 {
        return None;
    }
    env.get("PATH")?
        .split(':')
        .filter(|part| Path::new(part).is_absolute())
        .map(|part| Path::new(part).join(name))
        .find(|candidate| candidate.is_file())
}

impl LlmExtractor for LlmAdapter {
    fn extract(&self, input: &str) -> Result<Vec<Item>, StrategyError> {
        let value = self
            .complete_json(input)
            .map_err(|_| StrategyError::LlmFailed)?;
        let values = value.as_array().ok_or(StrategyError::LlmFailed)?;
        values
            .iter()
            .map(|v| {
                let url = v
                    .get("url")
                    .and_then(Value::as_str)
                    .ok_or(StrategyError::LlmFailed)?;
                let title = v.get("title").and_then(Value::as_str).unwrap_or("");
                let published = v
                    .get("published")
                    .and_then(Value::as_str)
                    .map(|s| {
                        chrono::DateTime::parse_from_rfc3339(s)
                            .map(|d| d.with_timezone(&chrono::Utc))
                    })
                    .transpose()
                    .map_err(|_| StrategyError::LlmFailed)?;
                Ok(Item {
                    url: url.to_owned(),
                    title: title.to_owned(),
                    published,
                })
            })
            .collect()
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    #[test]
    fn default_command_uses_client_stdin_and_vendor() {
        let dir = tempfile::tempdir().unwrap();
        let executable = dir.path().join("noko-ai-agents");
        std::fs::write(&executable, "#!/bin/sh\n[ \"$1\" = client ] && [ \"$2\" = --prompt ] && [ \"$3\" = - ] && [ \"$4\" = --vendor ] && [ \"$5\" = test-vendor ] || exit 20\nread prompt\n[ \"$prompt\" = hello ] || exit 21\nprintf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{}}' '{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"text\":\"[{\\\"url\\\":\\\"https://example.test\\\"}]\"}}}}'\n").unwrap();
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
        let config = json!({"llm":{"mode":"command","vendor":"test-vendor"}});
        let env = BTreeMap::from([("PATH".to_owned(), dir.path().to_string_lossy().into_owned())]);
        let adapter = LlmAdapter::from_config(&config, &env).unwrap().unwrap();
        assert!(adapter.complete_json("hello\n").unwrap().is_array());
    }

    #[test]
    fn command_extracts_prose_and_redacts_failure() {
        let dir = tempfile::tempdir().unwrap();
        let executable = dir.path().join("fake-llm");
        std::fs::write(
            &executable,
            "#!/bin/sh\nprintf 'answer: [{\"url\":\"https://example.com\",\"title\":\"test\"}]'\n",
        )
        .unwrap();
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
        let config = json!({"llm":{"mode":"command","command":[executable],"apiKeyEnv":"TOKEN"}});
        let env = BTreeMap::from([("TOKEN".to_owned(), "synthetic-secret".to_owned())]);
        let adapter = LlmAdapter::from_config(&config, &env).unwrap().unwrap();
        assert_eq!(adapter.extract("input").unwrap()[0].title, "test");
        std::fs::write(
            &executable,
            "#!/bin/sh\necho synthetic-secret >&2\nexit 1\n",
        )
        .unwrap();
        assert_eq!(
            adapter.complete_json("input").unwrap_err().to_string(),
            "LLM execution failed"
        );
    }

    #[test]
    fn command_output_scrubs_credentials_and_returns_typed_failure() {
        let (_dir, path) = executable(
            "#!/bin/sh\nprintf '%s' '{\"value\":\"synthetic-secretsynthetic-secret\"}'\n",
        );
        let config = json!({"llm":{"mode":"command","command":[path],"apiKeyEnv":"TOKEN"}});
        let env = BTreeMap::from([("TOKEN".to_owned(), "synthetic-secret".to_owned())]);
        let adapter = LlmAdapter::from_config(&config, &env).unwrap().unwrap();
        let result = adapter.complete_json("input").unwrap().to_string();
        assert!(!result.contains("synthetic-secret"));
        assert!(result.contains("[REDACTED]"));

        std::fs::write(&path, "#!/bin/sh\nprintf null\n").unwrap();
        let env = BTreeMap::from([("TOKEN".to_owned(), "null".to_owned())]);
        let adapter = LlmAdapter::from_config(&config, &env).unwrap().unwrap();
        assert!(matches!(
            adapter.complete_json("input"),
            Err(LlmAdapterError::Redaction(_))
        ));
    }

    fn executable(script: &str) -> (tempfile::TempDir, std::path::PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("fake-agent");
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
        (dir, path)
    }

    #[test]
    fn acp_adapter_sets_model_and_vendor_and_extracts_items() {
        let (_dir, path) = executable(
            r##"#!/bin/sh
[ "$1" = "--vendor" ] && [ "$2" = "test-vendor" ] || exit 20
read request
printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":1}}'
read request
printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"sessionId":"s"}}'
read request
case "$request" in *'"method":"session/set_model"'*'"modelId":"test-model"'*) ;; *) exit 21 ;; esac
printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{}}'
read request
printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Result: ```json\n[{\"url\":\"https://example.com/item\",\"title\":\"ACP item synthetic-secret\"}]\n```"}}}}'
printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
"##,
        );
        let config = json!({"llm":{"mode":"acp","command":[path],"vendor":"test-vendor","model":"test-model","apiKeyEnv":"TOKEN"}});
        let env = BTreeMap::from([("TOKEN".to_owned(), "synthetic-secret".to_owned())]);
        let adapter = LlmAdapter::from_config(&config, &env).unwrap().unwrap();
        let items = adapter.extract("input").unwrap();
        assert_eq!(items[0].title, "ACP item [REDACTED]");
        assert_eq!(items[0].url, "https://example.com/item");
    }

    #[test]
    fn configured_command_extracts_and_validates_learning_proposal() {
        let (_dir, path) = executable(
            r##"#!/bin/sh
read prompt
case "$prompt" in
  propose*) printf '%s\n' '{"kind":"llm"}' ;;
  *) printf '%s\n' 'Here are items: [{"url":"https://example.com/item","title":"command item"}]' ;;
esac
"##,
        );
        let config = json!({"llm":{"mode":"command","command":[path]}});
        let adapter = LlmAdapter::from_config(&config, &BTreeMap::new())
            .unwrap()
            .unwrap();
        let rules = json!({"kind":"llm"});
        let source = url::Url::parse("https://example.com/").unwrap();
        let items =
            crate::strategy_extract::extract(&rules, "page", source.as_str(), 5, Some(&adapter))
                .unwrap();
        assert_eq!(items[0]["title"], "command item");
        struct Provider<'a>(&'a LlmAdapter);
        impl noko_plugin_web_learn::ProposalProvider for Provider<'_> {
            fn propose(&self, prompt: &str) -> Result<Value, String> {
                self.0
                    .complete_json(prompt)
                    .map_err(|error| error.to_string())
            }
        }
        let mut sample_count = 0;
        let proposal = noko_plugin_web_learn::learn_with_provider(
            &Provider(&adapter),
            "propose",
            1,
            |proposal| {
                let items = crate::learn_validate::sample(proposal, "page", &source, 5, &adapter)?;
                sample_count = items.len();
                if items.is_empty() {
                    return Err("no items".into());
                }
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(proposal["kind"], "llm");
        assert!(sample_count > 0);
    }

    #[test]
    fn command_receives_extraction_prompt() {
        let (_dir, path) = executable(
            r##"#!/bin/sh
prompt=$(/bin/cat)
case "$prompt" in *'Extract the latest 3 items'* ) ;; *) exit 21 ;; esac
case "$prompt" in *'Page URL: https://example.com/news'* ) ;; *) exit 22 ;; esac
case "$prompt" in *'Instructions: Find the headlines'* ) ;; *) exit 23 ;; esac
case "$prompt" in *'"required":["url"]'* ) ;; *) exit 24 ;; esac
case "$prompt" in *'ONLY a JSON array'* ) ;; *) exit 25 ;; esac
printf '%s\n' '[{"url":"https://example.com/item","title":"found"}]'
"##,
        );
        let config = json!({"llm":{"mode":"command","command":[path]}});
        let adapter = LlmAdapter::from_config(&config, &BTreeMap::new())
            .unwrap()
            .unwrap();
        let rules = json!({"kind":"llm", "instructions":"Find the headlines", "schema":{"required":["url"]}});
        let items = crate::strategy_extract::extract(
            &rules,
            "page",
            "https://example.com/news",
            3,
            Some(&adapter),
        )
        .unwrap();
        assert_eq!(items[0]["title"], "found");
    }
}
