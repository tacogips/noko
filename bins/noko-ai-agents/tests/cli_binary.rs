use std::process::Command;

fn command(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_noko-ai-agents"))
        .env_clear()
        .args(args)
        .output()
        .expect("run binary")
}

#[test]
fn help_and_version_are_clean() {
    for arg in ["--help", "--version"] {
        let output = command(&[arg]);
        assert!(output.status.success());
        let text = String::from_utf8(output.stdout).expect("UTF-8 output");
        assert!(!text.to_lowercase().contains("gateway"));
        assert!(!text.is_empty());
        if arg == "--version" {
            assert!(text.contains(include_str!("../../../VERSION").trim()));
            assert!(text.contains("noko-ai-agents"));
            assert!(text.contains("rust"));
        }
    }
}

#[test]
fn external_agent_conflicts_with_permissions_in_either_order() {
    for args in [
        ["client", "--permissions", "ask", "--agent", "/nonexistent"],
        ["client", "--agent", "/nonexistent", "--permissions", "ask"],
    ] {
        let output = command(&args);
        assert_eq!(output.status.code(), Some(2));
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains("UsageError: --permissions cannot be combined with --agent")
        );
    }
}

#[test]
fn readiness_uses_explicit_environment() {
    let binary = env!("CARGO_BIN_EXE_noko-ai-agents");
    let missing = command(&["readiness", "--vendor", "openai"]);
    assert_eq!(missing.status.code(), Some(1));
    let present = Command::new(binary)
        .env_clear()
        .env("OPENAI_API_KEY", "test-key")
        .args(["readiness", "--vendor", "openai"])
        .output()
        .expect("run binary");
    assert!(present.status.success());
}

#[cfg(unix)]
#[test]
fn cursor_acp_uses_trusted_launcher_and_isolated_environment() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("launcher");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, os, sys
assert sys.argv[1:] == ['acp']
assert 'NOKO_TEST_SENTINEL' not in os.environ
assert 'PATH' not in os.environ
for line in sys.stdin:
    m = json.loads(line)
    method = m.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new':
        assert os.path.realpath(m['params']['cwd']) == os.getcwd()
        result = {'sessionId': 'test'}
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'fixture-reply'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let args = ["client", "--vendor", "cursor-acp", "--prompt", "hello"];
    let denied = command(&args);
    assert!(!denied.status.success());
    let output = Command::new(env!("CARGO_BIN_EXE_noko-ai-agents"))
        .env_clear()
        .env("NOKO_CURSOR_ACP_CONFINED_LAUNCHER", &launcher)
        .env("NOKO_CURSOR_ACP_WORKING_DIR", dir.path())
        .env("PWD", "/")
        .env("NOKO_TEST_SENTINEL", "must-not-inherit")
        .args(args)
        .output()
        .expect("run binary");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("fixture-reply"));
}
