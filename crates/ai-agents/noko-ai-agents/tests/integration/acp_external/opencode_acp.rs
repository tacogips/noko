use super::*;

struct Granted;
impl ClientHandle for Granted {
    fn allows_tool_kind(&self, kind: &str) -> bool {
        kind == "execute"
    }
    fn request_permission(
        &self,
        _: CancellationToken,
        prompt: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async move {
            PermissionDecision::Selected(
                prompt
                    .options
                    .iter()
                    .find(|o| o.kind == PermissionOptionKind::AllowOnce)
                    .unwrap()
                    .id
                    .clone(),
            )
        })
    }
}

#[tokio::test]
async fn placeholder_uses_agent_default_even_when_models_are_advertised() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("agent");
    let script = r#"#!/usr/bin/python3
import os,sys,json
assert 'model' not in json.loads(os.environ['OPENCODE_CONFIG_CONTENT'])
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={'protocolVersion':1}
 elif method=='session/new': result={'sessionId':'s','models':{}}
 elif method=='session/set_model': sys.exit(1)
 elif method=='session/prompt': result={'stopReason':'end_turn'}
 else: continue
 print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}),flush=True)
"#;
    std::fs::write(&launcher, script).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::OpenCode,
        launcher,
        dir.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let mut cfg = config(Vendor::OpenCodeAcp);
    cfg.model = Some("opencode".into());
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
            &Sink::default(),
        )
        .await
        .unwrap();
    assert_eq!(result.stop_reason, "end_turn");
    session.close().await.unwrap();
}

#[tokio::test]
async fn handshake_model_config_credentials_and_scoped_permission() {
    for advertised in [false, true] {
        for live in [false, true] {
            for granted in [false, true] {
                let dir = tempfile::tempdir().unwrap();
                let launcher = dir.path().join("agent");
                let script = format!(
                    r##"#!/usr/bin/python3
import os,sys,json
sys.stderr = open("{stderr_path}", "w")
assert sys.argv[1:] == ['acp']
assert ('OPENROUTER_API_KEY' in os.environ) == {live}
cfg=json.loads(os.environ['OPENCODE_CONFIG_CONTENT'])
assert cfg['model']=='openrouter/vendor/model'
assert cfg['small_model']=='openrouter/vendor/model'
assert cfg['autoupdate'] == False and cfg['share']=='disabled'
assert all(cfg['permission'][key]=='ask' for key in ('edit','bash','webfetch'))
assert set(os.environ) <= {{'OPENCODE_CONFIG_CONTENT','OPENROUTER_API_KEY','LC_CTYPE','CPATH','LIBRARY_PATH','MANPATH','SDKROOT','__CF_USER_TEXT_ENCODING'}}
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1}}
 elif method=='session/new':
  result={{'sessionId':'s'}}
  if {advertised}: result['models']={{}}
 elif method=='session/set_model':
  assert {advertised} and m['params']['modelId']=='openrouter/vendor/model'; result={{}}
 elif method=='session/prompt':
  print(json.dumps({{'jsonrpc':'2.0','id':77,'method':'session/request_permission','params':{{'sessionId':'s','toolCall':{{'toolCallId':'t','title':'run','kind':'execute'}},'options':[{{'optionId':'once','name':'once','kind':'allow_once'}},{{'optionId':'always','name':'always','kind':'allow_always'}}]}}}}),flush=True)
  answer=json.loads(sys.stdin.readline())['result']['outcome']
  assert answer['outcome']==('selected' if {granted} else 'cancelled')
  if {granted}: assert answer['optionId']=='once'
  result={{'stopReason':'end_turn'}}
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"##,
                    stderr_path = dir.path().join("error").display(),
                    live = if live { "True" } else { "False" },
                    advertised = if advertised { "True" } else { "False" },
                    granted = if granted { "True" } else { "False" }
                );
                std::fs::write(&launcher, script).unwrap();
                std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700))
                    .unwrap();
                let executor = ConfinedAcpExecutor::new(
                    AcpBackend::OpenCode,
                    launcher,
                    dir.path().to_path_buf(),
                    Arc::new(noko_clock::SystemClock),
                )
                .unwrap()
                .with_opencode_allowed_model("openrouter/vendor/model".into());
                let mut cfg = config(Vendor::OpenCodeAcp);
                cfg.model = Some("openrouter/vendor/model".into());
                cfg.permissions = PermissionMode::Ask;
                if live {
                    cfg.extra_env
                        .insert("OPENROUTER_API_KEY", "synthetic-secret");
                }
                let client: Arc<dyn ClientHandle> = if granted {
                    Arc::new(Granted)
                } else {
                    Arc::new(Client)
                };
                let mut session = executor.open_session(cfg, client).await.unwrap_or_else(|error| {
                    panic!("open failed ({advertised}, {live}, {granted}): {error:?}; synthetic stderr: {}", std::fs::read_to_string(dir.path().join("error")).unwrap_or_default())
                });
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
                        &Sink::default(),
                    )
                    .await
                    .unwrap();
                assert_eq!(result.stop_reason, "end_turn");
                session.close().await.unwrap();
            }
        }
    }
}

#[tokio::test]
async fn ungranted_model_is_rejected_before_launch() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("launched");
    let launcher = dir.path().join("agent");
    std::fs::write(
        &launcher,
        format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
    )
    .unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::OpenCode,
        launcher,
        dir.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let mut cfg = config(Vendor::OpenCodeAcp);
    cfg.model = Some("openrouter/vendor/model".into());
    assert!(matches!(
        executor.open_session(cfg, Arc::new(Client)).await,
        Err(AgentError::InvalidParams(_))
    ));
    assert!(!marker.exists());
}

#[tokio::test]
async fn dispatch_fails_closed_without_authorized_launcher() {
    let executor = noko_ai_agents::driver::dispatch::MultiVendorExecutor::with_default_transport(
        Arc::new(noko_clock::SystemClock),
    );
    assert!(matches!(
        executor
            .open_session(config(Vendor::OpenCodeAcp), Arc::new(Client))
            .await,
        Err(AgentError::InvalidParams(_))
    ));
}

#[tokio::test]
async fn tool_kind_outside_host_grant_is_denied() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={'protocolVersion':1}
 elif method=='session/new': result={'sessionId':'s'}
 elif method=='session/prompt':
  print(json.dumps({'jsonrpc':'2.0','id':77,'method':'session/request_permission','params':{'sessionId':'s','toolCall':{'toolCallId':'t','title':'edit','kind':'edit'},'options':[{'optionId':'once','name':'Allow','kind':'allow_once'}]}}),flush=True)
  assert json.loads(sys.stdin.readline())['result']['outcome']['outcome']=='cancelled'
  result={'stopReason':'end_turn'}
 else: continue
 print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}),flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::OpenCode,
        launcher,
        dir.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let mut cfg = config(Vendor::OpenCodeAcp);
    cfg.permissions = PermissionMode::Ask;
    let mut session = executor.open_session(cfg, Arc::new(Granted)).await.unwrap();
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
            &Sink::default(),
        )
        .await
        .unwrap();
    assert_eq!(result.stop_reason, "end_turn");
    session.close().await.unwrap();
}
