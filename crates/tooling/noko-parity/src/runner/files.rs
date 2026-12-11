use super::*;
pub(super) fn checked_path(root: &Path, value: &str) -> Result<PathBuf, ParityError> {
    let path = Path::new(value);
    if path
        .components()
        .any(|c| !matches!(c, Component::Normal(_) | Component::CurDir))
    {
        return Err(ParityError::Invalid("path escapes project".into()));
    }
    Ok(root.join(path))
}
pub(super) fn hash(path: &Path, deadline: Instant) -> Result<String, ParityError> {
    let mut file = fs::File::open(path)?;
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    let mut bytes = [0u8; 65536];
    loop {
        check_deadline(deadline)?;
        let n = file.read(&mut bytes)?;
        if n == 0 {
            break;
        }
        context.update(&bytes[..n]);
    }
    Ok(context
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}
pub(super) fn snapshot(
    root: &Path,
    patterns: &[String],
    exclude: &[String],
    deadline: Instant,
    normalize: &impl Fn(&str) -> String,
) -> Result<serde_json::Value, ParityError> {
    let mut files = Vec::new();
    collect(root, root, &mut files, deadline)?;
    let mut map = serde_json::Map::new();
    for pattern in exclude {
        checked_path(root, pattern)?;
    }
    for pattern in patterns {
        check_deadline(deadline)?;
        checked_path(root, pattern)?;
        for (relative, path, is_dir) in &files {
            check_deadline(deadline)?;
            if pattern.ends_with('/') == *is_dir
                && wildcard(pattern.as_bytes(), relative.as_bytes())
                && !exclude
                    .iter()
                    .any(|pattern| wildcard(pattern.as_bytes(), relative.as_bytes()))
            {
                map.insert(
                    relative.clone(),
                    if *is_dir {
                        "directory".into()
                    } else {
                        snapshot_hash(path, deadline, normalize)?.into()
                    },
                );
            }
        }
    }
    Ok(map.into())
}

// Bound memory and normalization work for arbitrary files. Binary and large
// files retain the streaming raw-byte hash used for executable evidence.
fn snapshot_hash(
    path: &Path,
    deadline: Instant,
    normalize: &impl Fn(&str) -> String,
) -> Result<String, ParityError> {
    const MAX_TEXT_BYTES: usize = 1024 * 1024;
    let mut file = fs::File::open(path)?;
    let mut content = Vec::new();
    let mut chunk = [0u8; 65536];
    loop {
        check_deadline(deadline)?;
        let n = file.read(&mut chunk)?;
        if n == 0 {
            break;
        }
        if content.len() + n > MAX_TEXT_BYTES || chunk[..n].contains(&0) {
            return hash(path, deadline);
        }
        content.extend_from_slice(&chunk[..n]);
    }
    let Ok(text) = std::str::from_utf8(&content) else {
        return hash(path, deadline);
    };
    check_deadline(deadline)?;
    let normalized = normalize(text);
    check_deadline(deadline)?;
    Ok(
        ring::digest::digest(&ring::digest::SHA256, normalized.as_bytes())
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect(),
    )
}
fn collect(
    root: &Path,
    dir: &Path,
    files: &mut Vec<(String, PathBuf, bool)>,
    deadline: Instant,
) -> Result<(), ParityError> {
    for entry in fs::read_dir(dir)? {
        check_deadline(deadline)?;
        let entry = entry?;
        let path = entry.path();
        let kind = entry.file_type()?;
        if kind.is_dir() {
            files.push((
                format!(
                    "{}/",
                    path.strip_prefix(root)
                        .map_err(io::Error::other)?
                        .to_string_lossy()
                ),
                path.clone(),
                true,
            ));
            collect(root, &path, files, deadline)?;
        } else if kind.is_file() {
            files.push((
                path.strip_prefix(root)
                    .map_err(io::Error::other)?
                    .to_string_lossy()
                    .into_owned(),
                path,
                false,
            ));
        }
    }
    Ok(())
}
fn wildcard(pattern: &[u8], text: &[u8]) -> bool {
    match pattern.split_first() {
        None => text.is_empty(),
        Some((&b'*', rest)) => {
            wildcard(rest, text) || (!text.is_empty() && wildcard(pattern, &text[1..]))
        }
        Some((&b'?', rest)) => !text.is_empty() && wildcard(rest, &text[1..]),
        Some((&c, rest)) => text.first() == Some(&c) && wildcard(rest, &text[1..]),
    }
}

fn git_command(
    args: Vec<String>,
    home: &IsolatedHome,
    guard: &Netguard,
    proxy: SocketAddr,
    tokens: &crate::fixture::Tokens,
    env: &BTreeMap<String, String>,
    deadline: Instant,
) -> Result<StepEvidence, ParityError> {
    check_deadline(deadline)?;
    let mut args = [
        "-c",
        "protocol.allow=never",
        "-c",
        "protocol.file.allow=always",
        "-c",
        "core.hooksPath=/dev/null",
    ]
    .into_iter()
    .map(String::from)
    .chain(args)
    .collect::<Vec<_>>();
    let mut safe_env = env.clone();
    safe_env.insert("GIT_CONFIG_NOSYSTEM".into(), "1".into());
    safe_env.insert("GIT_TERMINAL_PROMPT".into(), "0".into());
    let result = Running::start(
        Path::new("/usr/bin/git"),
        &args,
        guard,
        home,
        proxy,
        tokens,
        &safe_env,
    )?
    .finish(deadline.saturating_duration_since(Instant::now()))?;
    args.clear();
    Ok(result)
}

fn checked_git(
    result: StepEvidence,
    allow_missing_upstream: bool,
) -> Result<StepEvidence, ParityError> {
    let missing_upstream = allow_missing_upstream
        && result.exit == Some(128)
        && result.stderr.contains("no upstream configured for branch");
    if result.exit_class.as_deref() != Some("timeout")
        && result.exit != Some(0)
        && !missing_upstream
    {
        return Err(ParityError::Invalid(format!(
            "local git setup failed: {}",
            result.stderr
        )));
    }
    Ok(result)
}

pub(super) fn git_setup(
    home: &IsolatedHome,
    guard: &Netguard,
    proxy: SocketAddr,
    tokens: &crate::fixture::Tokens,
    env: &BTreeMap<String, String>,
    timeout_ms: u64,
    checkout_untracked: bool,
) -> Result<StepEvidence, ParityError> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let remote = home.path("remote.git").to_string_lossy().into_owned();
    let project = home.path("project").to_string_lossy().into_owned();
    if home.path("project/.git").exists() {
        return Err(ParityError::Invalid(
            "git setup requires a project without .git".into(),
        ));
    }
    let run = |args: Vec<String>| {
        checked_git(
            git_command(args, home, guard, proxy, tokens, env, deadline)?,
            false,
        )
    };
    macro_rules! run_checked {
        ($args:expr) => {{
            let result = run($args)?;
            if result.exit_class.as_deref() == Some("timeout") {
                return Ok(result);
            }
        }};
    }
    run_checked!(vec!["init".into(), "--bare".into(), remote.clone()]);
    run_checked!(vec!["init".into(), project.clone()]);
    run_checked!(vec![
        "-C".into(),
        project.clone(),
        "remote".into(),
        "add".into(),
        "origin".into(),
        remote
    ]);
    for (key, value) in [
        ("user.name", "Parity Fixture"),
        ("user.email", "parity@example.invalid"),
    ] {
        run_checked!(vec![
            "-C".into(),
            project.clone(),
            "config".into(),
            key.into(),
            value.into(),
        ]);
    }
    use std::io::Write;
    let mut seed = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(home.path("project/.parity-git-seed"))?;
    seed.write_all(b"synthetic parity fixture\n")?;
    for args in [
        vec!["add", ".parity-git-seed"],
        vec!["commit", "-m", "seed"],
        vec!["push", "-u", "origin", "HEAD"],
    ] {
        let mut command = vec!["-C".into(), project.clone()];
        command.extend(args.into_iter().map(String::from));
        run_checked!(command);
    }
    if checkout_untracked {
        run_checked!(vec![
            "-C".into(),
            project,
            "checkout".into(),
            "-b".into(),
            "riela/task/parity".into()
        ]);
    }
    check_deadline(deadline)?;
    Ok(empty_step())
}

pub(super) fn git_inspect(
    home: &IsolatedHome,
    guard: &Netguard,
    proxy: SocketAddr,
    tokens: &crate::fixture::Tokens,
    env: &BTreeMap<String, String>,
    timeout_ms: u64,
) -> Result<StepEvidence, ParityError> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let project = home.path("project").to_string_lossy().into_owned();
    let query = |args: &[&str], allow_missing_upstream: bool| {
        let mut command = vec!["-C".into(), project.clone()];
        command.extend(args.iter().map(|s| (*s).to_owned()));
        checked_git(
            git_command(command, home, guard, proxy, tokens, env, deadline)?,
            allow_missing_upstream,
        )
    };
    let remote = query(&["remote", "get-url", "origin"], false)?;
    if remote.exit_class.as_deref() == Some("timeout") {
        return Ok(remote);
    }
    let tracking = query(
        &[
            "rev-parse",
            "--abbrev-ref",
            "--symbolic-full-name",
            "@{upstream}",
        ],
        true,
    )?;
    if tracking.exit_class.as_deref() == Some("timeout") {
        return Ok(tracking);
    }
    check_deadline(deadline)?;
    let mut evidence = empty_step();
    evidence.api_responses.push(
        serde_json::json!({"remote": remote.stdout.trim(), "tracking": tracking.stdout.trim()}),
    );
    Ok(evidence)
}

#[cfg(test)]
mod snapshot_tests {
    use super::*;

    #[test]
    fn explicit_directory_pattern_detects_empty_run_directory() {
        let home = IsolatedHome::new(false).unwrap();
        let state = home.path("home/native-state");
        fs::create_dir_all(state.join("run-empty")).unwrap();
        let evidence = snapshot(
            &home.path("home"),
            &["native-state/run-*/".into()],
            &[],
            Instant::now() + Duration::from_secs(5),
            &str::to_owned,
        )
        .unwrap();
        assert_eq!(evidence["native-state/run-empty/"], "directory");
    }

    #[test]
    fn snapshot_normalizes_text_but_hashes_binary_and_large_files_raw() {
        let home = IsolatedHome::new(false).unwrap();
        let root = home.path("project");
        let deadline = Instant::now() + Duration::from_secs(5);
        let first = root.join("first");
        let second = root.join("second");
        fs::write(&first, "root=/tmp/one").unwrap();
        fs::write(&second, "root=/tmp/two").unwrap();
        let normalize = |s: &str| {
            s.replace("/tmp/one", "${home}")
                .replace("/tmp/two", "${home}")
        };
        assert_eq!(
            snapshot_hash(&first, deadline, &normalize).unwrap(),
            snapshot_hash(&second, deadline, &normalize).unwrap()
        );
        fs::write(&first, b"/tmp/one\0").unwrap();
        assert_eq!(
            snapshot_hash(&first, deadline, &normalize).unwrap(),
            hash(&first, deadline).unwrap()
        );
        fs::write(&first, vec![b'a'; 1024 * 1024 + 1]).unwrap();
        assert_eq!(
            snapshot_hash(&first, deadline, &normalize).unwrap(),
            hash(&first, deadline).unwrap()
        );
        assert!(snapshot_hash(&first, Instant::now(), &normalize).is_err());
    }
}
