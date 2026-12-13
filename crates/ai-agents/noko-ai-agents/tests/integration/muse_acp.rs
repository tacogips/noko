use noko_ai_agents::driver::acp_external::muse::{ModelSelection, build_launch_plan};

#[test]
fn placeholder_is_never_emitted_and_grants_are_enforced() {
    for (config, args) in [
        (Some("muse"), vec![]),
        (None, vec!["--model".into(), "muse".into()]),
        (Some("muse"), vec!["--model".into(), "muse".into()]),
    ] {
        let plan = build_launch_plan(&args, None, config, Some("meta/model"), None, false).unwrap();
        assert_eq!(plan.argv, ["acp"]);
        assert_eq!(plan.resolved_model, ModelSelection::AgentDefault);
    }
    let args = vec!["--model".into(), "meta/model".into()];
    let plan =
        build_launch_plan(&args, Some("meta"), None, Some("meta/model"), None, false).unwrap();
    assert_eq!(
        plan.argv,
        ["acp", "--provider", "meta", "--model", "meta/model"]
    );
    assert!(build_launch_plan(&args, None, None, Some("other"), None, false).is_err());
    assert!(build_launch_plan(&args, None, Some("muse"), None, None, false).is_err());
}

#[test]
fn rejects_untrusted_arguments_and_conflicting_session_options() {
    for args in [
        vec!["--disable-sandbox"],
        vec!["--trust-workspace"],
        vec!["--provider", "unknown"],
        vec!["--model", "-x"],
        vec!["--model", "a", "--model", "a"],
        vec!["--provider", "echo", "--provider", "meta"],
    ] {
        assert!(
            build_launch_plan(
                &args.into_iter().map(str::to_owned).collect::<Vec<_>>(),
                None,
                None,
                None,
                None,
                false
            )
            .is_err()
        );
    }
    let args = vec!["--no-session-log".into()];
    assert!(build_launch_plan(&args, None, None, None, Some("session"), false).is_err());
    assert!(build_launch_plan(&args, None, None, None, None, true).is_err());
}

#[cfg(unix)]
mod lifecycle {
    use noko_ai_agents::{
        core::*,
        driver::acp_external::{AcpBackend, ConfinedAcpExecutor},
        executor::{BoxFuture, ClientHandle, EventSink, Executor},
    };
    use std::{os::unix::fs::PermissionsExt, sync::Arc};
    use tokio_util::sync::CancellationToken;

    struct Client;
    impl ClientHandle for Client {
        fn request_permission(
            &self,
            _: CancellationToken,
            _: PermissionPrompt,
        ) -> BoxFuture<'_, PermissionDecision> {
            Box::pin(async { PermissionDecision::Cancelled })
        }
    }
    struct Sink;
    impl EventSink for Sink {
        fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
            Box::pin(async { Ok(()) })
        }
    }
    fn config() -> SessionConfig {
        SessionConfig {
            vendor: Vendor::MuseAcp,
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
    async fn startup_and_prompt_follow_validated_model() {
        for (config_model, args, concrete) in [
            (Some("muse"), vec![], false),
            (None, vec!["--model".into(), "muse".into()], false),
            (None, vec!["--model".into(), "meta/model".into()], true),
            (Some("meta/model"), vec![], true),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let launcher = dir.path().join("agent");
            let script = format!(
                r#"#!/usr/bin/python3
import sys,json
assert sys.argv[1:] == {argv}
model_seen=False
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1}}
 elif method=='session/new': result={{'sessionId':'s','models':{{}}}}
 elif method=='session/set_model':
  assert {concrete} and m['params']['modelId']=='meta/model'; model_seen=True; result={{}}
 elif method=='session/prompt':
  assert model_seen == {concrete}
  print(json.dumps({{'jsonrpc':'2.0','method':'session/update','params':{{'sessionId':'s','update':{{'sessionUpdate':'agent_message_chunk','content':{{'type':'text','text':'hello'}}}}}}}}),flush=True)
  result={{'stopReason':'end_turn'}}
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"#,
                argv = if concrete {
                    "['acp','--model','meta/model']"
                } else {
                    "['acp']"
                },
                concrete = if concrete { "True" } else { "False" }
            );
            std::fs::write(&launcher, script).unwrap();
            std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
            let executor = ConfinedAcpExecutor::new(
                AcpBackend::Muse,
                launcher,
                dir.path().to_path_buf(),
                Arc::new(noko_clock::SystemClock),
            )
            .unwrap()
            .with_muse_allowed_model("meta/model".into());
            let mut cfg = config();
            cfg.model = config_model.map(str::to_owned);
            cfg.arguments = args;
            let mut session = executor.open_session(cfg, Arc::new(Client)).await.unwrap();
            if config_model.is_some() {
                let rejected = if concrete {
                    vec!["muse", "other"]
                } else {
                    vec!["meta/model"]
                };
                for model in rejected {
                    assert!(matches!(
                        session
                            .prompt(
                                CancellationToken::new(),
                                TurnInput {
                                    prompt: "hello".into(),
                                    images: vec![],
                                    output_schema: None,
                                    model_override: Some(model.into()),
                                    effort_override: None,
                                },
                                &Sink
                            )
                            .await,
                        Err(AgentError::InvalidParams(_))
                    ));
                }
            }
            let result = session
                .prompt(
                    CancellationToken::new(),
                    TurnInput {
                        prompt: "hello".into(),
                        images: vec![],
                        output_schema: None,
                        model_override: config_model.map(str::to_owned),
                        effort_override: None,
                    },
                    &Sink,
                )
                .await
                .unwrap();
            assert_eq!(result.result_text, "hello");
            session.close().await.unwrap();
        }
    }
    #[tokio::test]
    async fn host_accepts_default_muse_placeholder() {
        use noko_acp::client::ClientHandler;
        use noko_ai_agents::{
            agent::AgentConfig,
            inproc::{Host, HostOptions},
        };
        use serde_json::json;
        use std::time::Duration;
        struct Handler;
        impl ClientHandler for Handler {}
        let dir = tempfile::tempdir().unwrap();
        let launcher = dir.path().join("agent");
        let marker = dir.path().join("prompted");
        let script = format!(
            r#"#!/usr/bin/python3
import sys,json
assert sys.argv[1:] == ['acp']
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1}}
 elif method=='session/new': result={{'sessionId':'s','models':{{}}}}
 elif method=='session/set_model': raise AssertionError('unexpected model selection')
 elif method=='session/prompt':
  open({marker:?},'w').write('prompted'); result={{'stopReason':'end_turn'}}
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"#,
            marker = marker.to_string_lossy()
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executor = ConfinedAcpExecutor::new(
            AcpBackend::Muse,
            launcher,
            dir.path().to_path_buf(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let mut cfg = config();
        cfg.model = Some("muse".into());
        let host = Host::new(
            Arc::new(executor),
            Arc::new(Handler),
            HostOptions {
                env: EnvMap::new(),
                agent_config: AgentConfig {
                    default_vendor: Vendor::MuseAcp,
                    default_config: cfg,
                    permission_cancel_grace: Duration::from_millis(250),
                    allowed_tool_kinds: Default::default(),
                },
                pipe_capacity: 32,
                clock: Arc::new(noko_clock::SystemClock),
                decorator: None,
            },
        );
        let cancel = CancellationToken::new();
        host.client()
            .negotiate(&cancel, json!({"protocolVersion":1}), None)
            .await
            .unwrap();
        let session = host
            .client()
            .connection()
            .call(
                &cancel,
                "session/new",
                json!({"cwd":dir.path(),"mcpServers":[]}),
            )
            .await
            .unwrap();
        let id = session["sessionId"].as_str().unwrap();
        let result = host
            .client()
            .connection()
            .call(
                &cancel,
                "session/prompt",
                json!({"sessionId":id,"prompt":[{"type":"text","text":"hello"}]}),
            )
            .await
            .unwrap();
        assert_eq!(result["stopReason"], "end_turn");
        assert!(marker.exists());
        host.close(Duration::from_secs(2)).await.unwrap();
    }
    #[tokio::test]
    async fn rejects_ungranted_model_before_spawn() {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("started");
        let launcher = dir.path().join("agent");
        std::fs::write(
            &launcher,
            format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
        )
        .unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executor = ConfinedAcpExecutor::new(
            AcpBackend::Muse,
            launcher,
            dir.path().to_path_buf(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap()
        .with_muse_allowed_model("allowed".into());
        let mut cfg = config();
        cfg.model = Some("denied".into());
        assert!(matches!(
            executor.open_session(cfg, Arc::new(Client)).await,
            Err(AgentError::InvalidParams(_))
        ));
        assert!(!marker.exists());
    }
    #[tokio::test]
    async fn resume_is_loaded_only_when_advertised() {
        for available in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let launcher = dir.path().join("agent");
            let script = format!(
                r#"#!/usr/bin/python3
import sys,json
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1,'agentCapabilities':{{'loadSession':{available}}}}}
 elif method=='session/load':
  assert m['params']['sessionId']=='resume'; result={{}}
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"#,
                available = if available { "True" } else { "False" }
            );
            std::fs::write(&launcher, script).unwrap();
            std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
            let executor = ConfinedAcpExecutor::new(
                AcpBackend::Muse,
                launcher,
                dir.path().to_path_buf(),
                Arc::new(noko_clock::SystemClock),
            )
            .unwrap();
            let mut cfg = config();
            cfg.vendor_session_id = Some("resume".into());
            let opened = executor.open_session(cfg, Arc::new(Client)).await;
            if available {
                let mut session = opened.unwrap();
                assert_eq!(session.vendor_session_id(), Some("resume"));
                session.close().await.unwrap();
            } else {
                assert!(
                    matches!(opened, Err(AgentError::InvalidParams(message)) if message == RESUME_REFUSED_LOAD_SESSION)
                );
            }
        }
    }
    #[tokio::test]
    async fn rpc_errors_and_invalid_stop_reason_fail_closed() {
        for rpc_error in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let launcher = dir.path().join("agent");
            let script = format!(
                r#"#!/usr/bin/python3
import sys,json
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1}}
 elif method=='session/new': result={{'sessionId':'s'}}
 elif method=='session/prompt':
  if {rpc_error}:
   print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'error':{{'code':-32012,'message':'failed'}}}}),flush=True); continue
  result={{'stopReason':'unknown'}}
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"#,
                rpc_error = if rpc_error { "True" } else { "False" }
            );
            std::fs::write(&launcher, script).unwrap();
            std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
            let executor = ConfinedAcpExecutor::new(
                AcpBackend::Muse,
                launcher,
                dir.path().to_path_buf(),
                Arc::new(noko_clock::SystemClock),
            )
            .unwrap();
            let mut session = executor
                .open_session(config(), Arc::new(Client))
                .await
                .unwrap();
            let result = session
                .prompt(
                    CancellationToken::new(),
                    TurnInput {
                        prompt: "hi".into(),
                        images: vec![],
                        output_schema: None,
                        model_override: None,
                        effort_override: None,
                    },
                    &Sink,
                )
                .await;
            if rpc_error {
                assert!(matches!(
                    result,
                    Err(AgentError::Transport { code: -32012, .. })
                ));
            } else {
                assert!(matches!(result, Err(AgentError::Process(_))));
            }
        }
    }
    #[tokio::test]
    async fn oversized_frames_and_text_fail_closed() {
        for oversized_frame in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let launcher = dir.path().join("agent");
            let script = format!(
                r#"#!/usr/bin/python3
import sys,json
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1}}
 elif method=='session/new': result={{'sessionId':'s'}}
 elif method=='session/prompt':
  if {frame}:
   print('x' * (1024*1024+1),flush=True)
  else:
   for _ in range(5):
    print(json.dumps({{'jsonrpc':'2.0','method':'session/update','params':{{'sessionId':'s','update':{{'sessionUpdate':'agent_message_chunk','content':{{'type':'text','text':'x' * (900*1024)}}}}}}}}),flush=True)
  result={{'stopReason':'end_turn'}}
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"#,
                frame = if oversized_frame { "True" } else { "False" }
            );
            std::fs::write(&launcher, script).unwrap();
            std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
            let executor = ConfinedAcpExecutor::new(
                AcpBackend::Muse,
                launcher,
                dir.path().to_path_buf(),
                Arc::new(noko_clock::SystemClock),
            )
            .unwrap();
            let mut session = executor
                .open_session(config(), Arc::new(Client))
                .await
                .unwrap();
            let result = tokio::time::timeout(
                std::time::Duration::from_secs(10),
                session.prompt(
                    CancellationToken::new(),
                    TurnInput {
                        prompt: "hi".into(),
                        images: vec![],
                        output_schema: None,
                        model_override: None,
                        effort_override: None,
                    },
                    &Sink,
                ),
            )
            .await
            .unwrap();
            assert!(matches!(result, Err(AgentError::Process(_))));
        }
    }
    #[tokio::test]
    async fn cancellation_notifies_and_cleans_up_launcher() {
        let dir = tempfile::tempdir().unwrap();
        let launcher = dir.path().join("agent");
        let marker = dir.path().join("cancelled");
        let script = format!(
            r#"#!/usr/bin/python3
import sys,json
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1}}
 elif method=='session/new': result={{'sessionId':'s'}}
 elif method=='session/prompt': pending=m['id']; continue
 elif method=='session/cancel':
  open({marker:?},'w').write('cancelled')
  print(json.dumps({{'jsonrpc':'2.0','id':pending,'result':{{'stopReason':'cancelled'}}}}),flush=True); continue
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"#,
            marker = marker.to_string_lossy()
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executor = ConfinedAcpExecutor::new(
            AcpBackend::Muse,
            launcher,
            dir.path().to_path_buf(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let mut session = executor
            .open_session(config(), Arc::new(Client))
            .await
            .unwrap();
        let token = CancellationToken::new();
        let later = token.clone();
        let canceller = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            later.cancel();
        });
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            session.prompt(
                token,
                TurnInput {
                    prompt: "hi".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: None,
                    effort_override: None,
                },
                &Sink,
            ),
        )
        .await
        .unwrap();
        canceller.await.unwrap();
        assert!(matches!(result, Err(AgentError::Cancelled)));
        assert!(marker.exists());
    }
    #[tokio::test]
    async fn permissions_fail_closed_and_readonly_requires_sandbox() {
        for permission in [PermissionMode::None, PermissionMode::Ask] {
            let dir = tempfile::tempdir().unwrap();
            let launcher = dir.path().join("agent");
            let script = r#"#!/usr/bin/python3
import sys,json
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={'protocolVersion':1}
 elif method=='session/new': result={'sessionId':'s'}
 elif method=='session/prompt':
  print(json.dumps({'jsonrpc':'2.0','id':77,'method':'session/request_permission','params':{'sessionId':'s','toolCall':{'toolCallId':'t','kind':'execute','title':'run'},'options':[{'optionId':'once','name':'once','kind':'allow_once'}]}}),flush=True)
  response=json.loads(sys.stdin.readline())
  assert response['result']['outcome']['outcome']=='cancelled'
  result={'stopReason':'end_turn'}
 else: continue
 print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}),flush=True)
"#;
            std::fs::write(&launcher, script).unwrap();
            std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
            let executor = ConfinedAcpExecutor::new(
                AcpBackend::Muse,
                launcher,
                dir.path().to_path_buf(),
                Arc::new(noko_clock::SystemClock),
            )
            .unwrap();
            let mut cfg = config();
            cfg.permissions = permission;
            let mut session = executor.open_session(cfg, Arc::new(Client)).await.unwrap();
            let result = session
                .prompt(
                    CancellationToken::new(),
                    TurnInput {
                        prompt: "hi".into(),
                        images: vec![],
                        output_schema: None,
                        model_override: None,
                        effort_override: None,
                    },
                    &Sink,
                )
                .await
                .unwrap();
            assert_eq!(result.stop_reason, "end_turn");
            session.close().await.unwrap();
            let mut cfg = config();
            cfg.tool_policy_preset = Some(ToolPolicyPreset::ShellReadonly);
            assert!(matches!(
                executor.open_session(cfg, Arc::new(Client)).await,
                Err(AgentError::InvalidParams(_))
            ));
        }
    }
    #[tokio::test]
    async fn readiness_and_unconfigured_dispatch() {
        use noko_ai_agents::executor::{
            DefaultReadinessChecker, ReadinessChecker, ReadinessParams, ReadinessStatus,
        };
        let dir = tempfile::tempdir().unwrap();
        let binary = dir.path().join("muse");
        std::fs::write(&binary, b"fixture").unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut env = EnvMap::new();
        env.insert("PATH".into(), dir.path().to_string_lossy().into_owned());
        let mut params = ReadinessParams {
            vendor: Vendor::MuseAcp,
            protocol_version: "1.0".into(),
            executable: None,
            api_key_env: None,
            env,
        };
        assert_eq!(
            DefaultReadinessChecker.readiness(&params),
            ReadinessStatus::Ready
        );
        params.env.insert("PATH".into(), String::new());
        params.env.insert(
            "NOKO_MUSE_AGENT_EXECUTABLE".into(),
            binary.to_string_lossy().into_owned(),
        );
        assert_eq!(
            DefaultReadinessChecker.readiness(&params),
            ReadinessStatus::Ready
        );
        let executor =
            noko_ai_agents::driver::dispatch::MultiVendorExecutor::with_default_transport(
                Arc::new(noko_clock::SystemClock),
            );
        assert!(
            matches!(executor.open_session(config(), Arc::new(Client)).await, Err(AgentError::InvalidParams(message)) if message == "Muse ACP confinement not configured")
        );
    }
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn readonly_profile_grants_execute_but_rejects_edit() {
        struct Grant;
        impl ClientHandle for Grant {
            fn allows_tool_kind(&self, _: &str) -> bool {
                true
            }
            fn request_permission(
                &self,
                _: CancellationToken,
                prompt: PermissionPrompt,
            ) -> BoxFuture<'_, PermissionDecision> {
                Box::pin(async move { PermissionDecision::Selected(prompt.options[0].id.clone()) })
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let launcher = dir.path().join("agent");
        let script = r#"#!/usr/bin/python3
import sys,json
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={'protocolVersion':1}
 elif method=='session/new': result={'sessionId':'s'}
 elif method=='session/prompt':
  for id,kind,expected in [(77,'execute','selected'),(78,'edit','cancelled')]:
   print(json.dumps({'jsonrpc':'2.0','id':id,'method':'session/request_permission','params':{'sessionId':'s','toolCall':{'toolCallId':'t','kind':kind,'title':'operation'},'options':[{'optionId':'once','name':'once','kind':'allow_once'}]}}),flush=True)
   reply=json.loads(sys.stdin.readline())
   assert reply['result']['outcome']['outcome']==expected
  result={'stopReason':'end_turn'}
 else: continue
 print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}),flush=True)
"#;
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executor = ConfinedAcpExecutor::new(
            AcpBackend::Muse,
            launcher,
            dir.path().to_path_buf(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap()
        .with_seatbelt_profile(Arc::new(|| {
            Ok(("(version 1)(allow default)(deny file-write*)".into(), true))
        }));
        let mut cfg = config();
        cfg.permissions = PermissionMode::Ask;
        cfg.tool_policy_preset = Some(ToolPolicyPreset::ShellReadonly);
        let mut session = executor.open_session(cfg, Arc::new(Grant)).await.unwrap();
        let result = session
            .prompt(
                CancellationToken::new(),
                TurnInput {
                    prompt: "hi".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: None,
                    effort_override: None,
                },
                &Sink,
            )
            .await
            .unwrap();
        assert_eq!(result.stop_reason, "end_turn");
        session.close().await.unwrap();
    }
}
