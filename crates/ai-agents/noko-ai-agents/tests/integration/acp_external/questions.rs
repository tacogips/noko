use super::*;
use tokio::sync::Notify;

struct Questions {
    pending: bool,
    started: Arc<Notify>,
}
impl ClientHandle for Questions {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async { PermissionDecision::Cancelled })
    }
    fn request_question(
        &self,
        cancel: CancellationToken,
        prompt: String,
        options: Vec<String>,
    ) -> BoxFuture<'_, Option<String>> {
        Box::pin(async move {
            assert_eq!(prompt, "What next?");
            assert!(options.is_empty());
            self.started.notify_one();
            if self.pending {
                cancel.cancelled().await;
                None
            } else {
                Some("continue".into())
            }
        })
    }
}

#[tokio::test]
async fn scripted_question_answer_resumes_and_pending_question_cancels() {
    for pending in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let launcher = dir.path().join("agent");
        std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={'protocolVersion':1}
 elif method=='session/new': result={'sessionId':'s'}
 elif method=='session/prompt':
  print(json.dumps({'jsonrpc':'2.0','id':77,'method':'session/request_question','params':{'sessionId':'s','prompt':'What next?','options':[]}}),flush=True)
  reply=json.loads(sys.stdin.readline())
  if 'result' in reply:
   assert reply['result']['answer']=='continue'
   result={'stopReason':'end_turn'}
  else: result={'stopReason':'cancelled'}
 else: continue
 print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}),flush=True)
"##).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executor = ConfinedAcpExecutor::new(
            AcpBackend::Cursor,
            launcher,
            dir.path().into(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let mut cfg = config(Vendor::CursorAcp);
        cfg.permissions = PermissionMode::Ask;
        let started = Arc::new(Notify::new());
        let client = Arc::new(Questions {
            pending,
            started: started.clone(),
        });
        let mut session = executor.open_session(cfg, client).await.unwrap();
        let cancel = CancellationToken::new();
        let sink = Sink::default();
        let input = TurnInput {
            prompt: "hello".into(),
            images: vec![],
            output_schema: None,
            model_override: None,
            effort_override: None,
        };
        let prompt = session.prompt(cancel.clone(), input, &sink);
        tokio::pin!(prompt);
        let result = if pending {
            tokio::select! { () = started.notified() => {}, result = &mut prompt => panic!("ended before question: {result:?}") }
            cancel.cancel();
            tokio::time::timeout(std::time::Duration::from_secs(5), &mut prompt)
                .await
                .expect("cancellation stalled")
        } else {
            prompt.await
        };
        if !pending {
            assert_eq!(result.unwrap().stop_reason, "end_turn");
        }
    }
}

#[tokio::test]
async fn readonly_policy_rejects_missing_or_writable_host_profile_before_spawn() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("agent");
    let marker = dir.path().join("started");
    std::fs::write(
        &launcher,
        format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
    )
    .unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    for profile in [false, true] {
        let mut executor = ConfinedAcpExecutor::new(
            AcpBackend::Cursor,
            launcher.clone(),
            dir.path().into(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        if profile {
            executor = executor.with_seatbelt_profile(Arc::new(|| Ok(("profile".into(), false))));
        }
        let mut cfg = config(Vendor::CursorAcp);
        cfg.tool_policy_preset = Some(ToolPolicyPreset::ShellReadonly);
        assert!(executor.open_session(cfg, Arc::new(Client)).await.is_err());
        assert!(!marker.exists());
    }
}
