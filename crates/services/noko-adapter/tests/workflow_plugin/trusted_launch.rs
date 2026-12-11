use super::*;
use noko_adapter::workflow_plugin::launch_options::{
    WorkflowLaunchContext, WorkflowLaunchGrant, WorkflowLaunchPolicy,
};
use noko_plugin::launcher::PluginWorkflowPaths;
use noko_sandbox::NetworkPolicy;
use noko_workflow::model::WorkflowId;
use std::{
    io::ErrorKind,
    net::{Ipv4Addr, TcpListener},
    os::unix::fs::symlink,
};

struct Policy {
    workflow: WorkflowId,
    root: PathBuf,
    artifact: PathBuf,
    network: NetworkPolicy,
}

impl WorkflowLaunchPolicy for Policy {
    fn grant(&self, context: WorkflowLaunchContext<'_>) -> Option<WorkflowLaunchGrant> {
        if context.workflow_id != &self.workflow
            || context.action.workflow != "noko/fixture-run"
            || context.action.action != "run"
            || context.action.version != "1.0.0"
        {
            return None;
        }
        Some(WorkflowLaunchGrant {
            workflow_paths: PluginWorkflowPaths {
                working_dir: Some(self.root.clone()),
                artifact_dir: Some(self.artifact.clone()),
                allowed_read_roots: vec![self.root.clone()],
            },
            workflow_session_id: Some(noko_session::SessionId::new("session-1").unwrap()),
            network: self.network,
        })
    }
}

fn make_policy(f: &Fixture, network: NetworkPolicy) -> Policy {
    let root = f.base.join("inputs");
    let artifact = f.base.join("artifacts");
    fs::create_dir(&root).unwrap();
    fs::create_dir(&artifact).unwrap();
    Policy {
        workflow: WorkflowId::new("granted").unwrap(),
        root,
        artifact,
        network,
    }
}

fn adapter<'a>(
    f: &'a Fixture,
    stores: &'a [&'a PluginStore],
    ports: &'a Ports,
) -> WorkflowPluginAdapter<'a> {
    WorkflowPluginAdapter {
        stores,
        admission: &f.admission,
        registry: &f.registry,
        host: &f.host,
        bindings: &f.bindings,
        commands: ports,
        builtins: ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(30),
    }
}

async fn invoke(
    executor: &impl PluginExecutor,
    target: &AuthorizedPluginTarget,
    req: &PluginExecutionRequest,
    workflow: &WorkflowId,
) -> Result<NodeOutcome, AdapterError> {
    executor
        .execute_for_workflow(
            target,
            req,
            PluginAuthoredContext {
                version: None,
                config: None,
            },
            workflow,
        )
        .await
}

#[tokio::test]
async fn host_policy_controls_loopback_and_cannot_be_forged_by_payload() {
    let f = Fixture::with_program(
        "#!/bin/sh\n/usr/bin/nc -z -w 1 127.0.0.1 \"$2\" || exit 1\nprintf '{}'",
    );
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let stores = [&f.store];
    let ports = Ports;
    let base = adapter(&f, &stores, &ports);
    let mut policy = make_policy(&f, NetworkPolicy::Denied);
    let mut req = request();
    req.input = json!(listener.local_addr().unwrap().port().to_string());
    assert!(
        invoke(
            &base.with_launch_policy(&policy),
            &f.target,
            &req,
            &policy.workflow
        )
        .await
        .is_err()
    );
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    policy.network = NetworkPolicy::EgressAllowed;
    let forged = WorkflowId::new("other").unwrap();
    req.attachments[0].value = json!("granted");
    assert!(
        invoke(&base.with_launch_policy(&policy), &f.target, &req, &forged)
            .await
            .is_err()
    );
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    assert!(
        invoke(
            &base.with_launch_policy(&policy),
            &f.target,
            &req,
            &policy.workflow
        )
        .await
        .is_ok()
    );
    assert!(listener.accept().is_ok());
}

#[tokio::test]
async fn host_mounts_admit_only_authorized_roots_and_reject_symlinks() {
    let f = Fixture::with_program(
        "#!/bin/sh\n/bin/cat \"$2\" || exit 1\nprintf written > \"$NOKO_ARTIFACT_DIR/result\"\n",
    );
    let stores = [&f.store];
    let ports = Ports;
    let base = adapter(&f, &stores, &ports);
    let mut policy = make_policy(&f, NetworkPolicy::Denied);
    let input = policy.root.join("input.json");
    fs::write(&input, "{\"admitted\":true}").unwrap();
    let mut req = request();
    req.input = json!(input.to_str().unwrap());
    let output = invoke(
        &base.with_launch_policy(&policy),
        &f.target,
        &req,
        &policy.workflow,
    )
    .await
    .unwrap();
    assert_eq!(output.output, json!({"admitted":true}));
    assert_eq!(
        fs::read(policy.artifact.join("result")).unwrap(),
        b"written"
    );
    fs::remove_file(policy.artifact.join("result")).unwrap();
    let private = f.base.join("outside.json");
    fs::write(&private, "{}").unwrap();
    req.input = json!(private.to_str().unwrap());
    assert!(
        invoke(
            &base.with_launch_policy(&policy),
            &f.target,
            &req,
            &policy.workflow
        )
        .await
        .is_err()
    );
    assert!(!policy.artifact.join("result").exists());
    let alias = f.base.join("alias");
    symlink(&policy.root, &alias).unwrap();
    policy.root = alias;
    req.input = json!(input.to_str().unwrap());
    assert!(
        invoke(
            &base.with_launch_policy(&policy),
            &f.target,
            &req,
            &policy.workflow
        )
        .await
        .is_err()
    );
}

#[tokio::test]
async fn trusted_launch_cancellation_reaps_running_action() {
    let f = Fixture::with_program(
        "#!/bin/sh\nprintf '%s' \"$NOKO_PLUGIN_AUTH_TOKEN\" > \"$NOKO_PLUGIN_STATE_DIR/token\"\nprintf '%s' \"$$\" > \"$NOKO_PLUGIN_STATE_DIR/pid\"\nexec /bin/sleep 3600\n",
    );
    let stores = [&f.store];
    let ports = Ports;
    let base = adapter(&f, &stores, &ports);
    let policy = make_policy(&f, NetworkPolicy::Denied);
    let executor = base.with_launch_policy(&policy);
    let req = request();
    let cancel = req.cancel.clone();
    let state = f
        .store
        .paths(&noko_plugin::manifest::PluginId::parse("fixture").unwrap())
        .state;
    let inspect = async {
        let (pid, token) = loop {
            if let (Ok(pid), Ok(token)) = (
                fs::read_to_string(state.join("pid")),
                fs::read_to_string(state.join("token")),
            ) && pid.parse::<u32>().is_ok()
                && token.len() == 52
            {
                break (pid, token);
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        };
        let principal = match f
            .registry
            .dispatch_http_bearer(Some(token.trim()), std::time::Instant::now())
        {
            noko_plugin::auth::HttpBearerDispatch::Plugin(principal) => principal,
            _ => panic!("invocation not authenticated"),
        };
        let context = principal.context(std::time::Instant::now()).unwrap();
        assert_eq!(
            context.workflow_session_id(),
            Some(&noko_session::SessionId::new("session-1").unwrap())
        );
        assert_eq!(context.effective_scopes().iter().count(), 0);
        cancel.cancel();
        (pid, principal)
    };
    let execution = invoke(&executor, &f.target, &req, &policy.workflow);
    tokio::pin!(execution);
    let (pid, principal) = tokio::select! {
        result = &mut execution => panic!("plugin exited before readiness: {result:?}"),
        ready = inspect => ready,
    };
    let result = execution.await;
    assert!(result.is_err());
    assert!(principal.context(std::time::Instant::now()).is_err());
    assert!(
        !std::process::Command::new("/bin/kill")
            .args(["-0", pid.trim()])
            .status()
            .unwrap()
            .success()
    );
}
