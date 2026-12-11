//! PATH shims for deterministic execution and local Git remotes.
use std::{
    fs, io,
    path::{Path, PathBuf},
};

/// Explicit behavior for a generated executable shim.
#[derive(Clone, Debug)]
pub enum ShimAction {
    Deny,
    Passthrough(PathBuf),
    Agent(PathBuf),
    GitLocal { git: PathBuf, bare_remote: PathBuf },
}

/// Install a shim that appends one JSON object per invocation to `log`.
#[cfg(unix)]
pub fn install_shim(path: &Path, log: &Path, action: &ShimAction) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let (mode, target, remote) = match action {
        ShimAction::Deny => ("deny", None, None),
        ShimAction::Passthrough(target) | ShimAction::Agent(target) => ("exec", Some(target), None),
        ShimAction::GitLocal { git, bare_remote } => ("git", Some(git), Some(bare_remote)),
    };
    let config = serde_json::json!({"mode": mode, "target": target, "remote": remote, "log": log});
    let literal = serde_json::to_string(&config.to_string())?;
    let source = format!(
        "#!/usr/bin/env python3\nimport json, os, sys\nconfig = json.loads({literal})\n{SHIM_SOURCE}"
    );
    fs::write(path, source)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o755))
}

#[cfg(not(unix))]
pub fn install_shim(_path: &Path, _log: &Path, _action: &ShimAction) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "PATH shims require Unix",
    ))
}

const SHIM_SOURCE: &str = r#"
args = sys.argv[1:]
with open(config['log'], 'a', encoding='utf-8') as log:
    log.write(json.dumps({'executable': os.path.basename(sys.argv[0]), 'args': args}, separators=(',', ':')) + '\n')
if config['mode'] == 'deny':
    print('synthetic shim denied execution', file=sys.stderr)
    sys.exit(126)
if config['mode'] == 'git':
    import subprocess
    if not args or args[0].startswith('-'):
        print('unsupported synthetic git invocation', file=sys.stderr)
        sys.exit(2)
    command = args[0]
    git_options = ['-c', 'protocol.allow=never', '-c', 'protocol.file.allow=always', '-c', 'core.hooksPath=/dev/null']
    if command == 'remote' and len(args) == 4 and args[1] in ('add', 'set-url'):
        args[3] = config['remote']
    elif command == 'remote':
        if args[1:] not in ([], ['-v']):
            print('unsupported synthetic git remote command', file=sys.stderr)
            sys.exit(2)
    elif command == 'clone':
        if len(args) != 3 or args[1].startswith('-'):
            print('unsupported synthetic git clone arguments', file=sys.stderr)
            sys.exit(2)
        args[1] = config['remote']
    elif command in ('push', 'fetch', 'pull'):
        positional = [arg for arg in args[1:] if not arg.startswith('-')]
        allowed_flags = {'-u', '--set-upstream'} if command == 'push' else set()
        if any(arg.startswith('-') and arg not in allowed_flags for arg in args[1:]):
            print('unsupported synthetic git transport option', file=sys.stderr)
            sys.exit(2)
        remote = positional[0] if positional else 'origin'
        if remote != 'origin':
            print('synthetic git only permits origin', file=sys.stderr)
            sys.exit(2)
        query = [config['target']] + git_options + ['remote', 'get-url']
        if command == 'push':
            query.append('--push')
        try:
            url = subprocess.check_output(query + [remote], text=True, stderr=subprocess.DEVNULL).strip()
        except subprocess.CalledProcessError:
            print('synthetic git remote is unavailable', file=sys.stderr)
            sys.exit(2)
        if '://' in url or ':' in url or os.path.realpath(url) != os.path.realpath(config['remote']):
            print('synthetic git rejected nonlocal remote', file=sys.stderr)
            sys.exit(2)
    elif command == 'config':
        if len(args) != 3 or args[1] not in ('user.name', 'user.email'):
            print('unsupported synthetic git config', file=sys.stderr)
            sys.exit(2)
    elif command not in ('init', 'add', 'commit', 'checkout', 'switch', 'branch', 'status', 'log', 'rev-parse', 'show-ref'):
        print('unsupported synthetic git command', file=sys.stderr)
        sys.exit(2)
    args = git_options + args
os.execv(config['target'], [config['target']] + args)
"#;
