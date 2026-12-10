use super::*;
use std::{future::Future, pin::Pin};

struct NeverRunner;
impl ProcessRunner for NeverRunner {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        panic!("invalid inputs must be rejected before launch")
    }
}

fn policy() -> SandboxPolicy {
    SandboxPolicy {
        backend: SandboxBackend::Auto,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: "/missing".into(),
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: Default::default(),
    }
}

async fn rejected(policy: &SandboxPolicy, command: CommandSpec) {
    let host = HostPaths {
        app_root: "/missing".into(),
        owner_home: "/missing".into(),
        state_dir: "/missing".into(),
    };
    let result = prepare_plugin_command_launch(
        policy,
        &host,
        command,
        Identity { dev: 0, ino: 0 },
        &NeverRunner,
        CancellationToken::new(),
    )
    .await;
    assert!(matches!(
        result,
        Err(SandboxError::PolicyBlocked("invalid plugin command policy"))
    ));
}

#[tokio::test]
async fn rejects_each_policy_and_command_precondition() {
    let mut p = policy();
    p.ipc = SandboxIpcProfile::PluginIpc;
    rejected(&p, CommandSpec::new("/bin/true")).await;
    let mut p = policy();
    p.network = NetworkPolicy::EgressAllowed;
    rejected(&p, CommandSpec::new("/bin/true")).await;
    let mut p = policy();
    p.credential_paths.push("/credential".into());
    rejected(&p, CommandSpec::new("/bin/true")).await;
    for backend in [
        SandboxBackend::Container,
        if cfg!(target_os = "macos") {
            SandboxBackend::Bubblewrap
        } else {
            SandboxBackend::Seatbelt
        },
    ] {
        let mut p = policy();
        p.backend = backend;
        rejected(&p, CommandSpec::new("/bin/true")).await;
    }
    for key in FORBIDDEN {
        let mut p = policy();
        p.environment.insert((*key).into(), "x".into());
        rejected(&p, CommandSpec::new("/bin/true")).await;
    }
    let mut command = CommandSpec::new("/bin/true");
    command.stdin = Some(vec![0; 8 * 1024 * 1024 + 1]);
    rejected(&policy(), command).await;
    #[cfg(unix)]
    {
        let mut command = CommandSpec::new("/bin/true");
        command
            .extra_files
            .push(std::fs::File::open("/dev/null").unwrap().into());
        rejected(&policy(), command).await;
    }
}

#[test]
fn command_environment_is_strict() {
    for key in FORBIDDEN.iter().copied().chain(["UNKNOWN"]) {
        let mut command = CommandSpec::new("/bin/true");
        assert!(inject_environment(&mut command, vec![(key.into(), "x".into())]).is_err());
    }
    for values in [
        vec![("NOKO_PLUGIN_ID".into(), "x\0".into())],
        vec![
            ("NOKO_PLUGIN_ID".into(), "x".into()),
            ("NOKO_PLUGIN_ID".into(), "y".into()),
        ],
    ] {
        assert!(inject_environment(&mut CommandSpec::new("/bin/true"), values).is_err());
    }
    let mut command = CommandSpec::new("/bin/true");
    command
        .env
        .push(("NOKO_PLUGIN_ID".into(), "existing".into()));
    assert!(inject_environment(&mut command, vec![("NOKO_PLUGIN_ID".into(), "x".into())]).is_err());
    let mut command = CommandSpec::new("/bin/true");
    assert!(
        inject_environment(
            &mut command,
            COMMAND_ENVIRONMENT
                .iter()
                .map(|key| ((*key).into(), "x".into()))
                .collect()
        )
        .is_ok()
    );
}
