//! Per-case fixture provisioning and token expansion.
use crate::{ParityCase, ParityError, sandbox::IsolatedHome};
use std::{
    cell::RefCell,
    collections::BTreeMap,
    fs,
    net::TcpListener,
    path::{Component, Path},
};

type OutputState = (
    Vec<(Option<String>, String)>,
    BTreeMap<String, (String, usize)>,
);

fn fixture_io_error(operation: &str, path: &Path, error: std::io::Error) -> ParityError {
    ParityError::Io(std::io::Error::new(
        error.kind(),
        format!("{operation} {}: {error}", path.display()),
    ))
}

pub(crate) fn needs_native_engine(case: &ParityCase, product: &str) -> bool {
    product == "noko"
        && matches!(
            case.id.0.as_str(),
            "feat-impl11-native-two-workflows-same-node-id"
                | "feat-impl11-native-state-cleaned-after-run"
        )
}

pub(crate) struct Tokens(
    BTreeMap<String, String>,
    RefCell<BTreeMap<String, TcpListener>>,
    RefCell<OutputState>,
);
impl Tokens {
    pub(crate) fn new(
        case: &ParityCase,
        home: &IsolatedHome,
        mocks: &BTreeMap<String, String>,
        product: &str,
    ) -> Result<Self, ParityError> {
        if product == "noko"
            && case.env.get("NOKO_PARITY_MODE").is_some_and(|v| v == "1")
            && case
                .env
                .get("NOKO_PARITY_OPENROUTER_BASE_URL")
                .is_some_and(|v| v == "${mock:openrouter}")
            && mocks.contains_key("openrouter")
        {
            provision_openrouter_fixture(home)?;
        }
        if needs_native_engine(case, product) {
            provision_native_engine(home)?;
        }
        let mut values = BTreeMap::new();
        values.insert("${product}".into(), product.into());
        for (key, path) in [
            ("case_tmp", home.root()),
            ("fixture", home.path("project").as_path()),
            ("home", home.path("home").as_path()),
        ] {
            values.insert(format!("${{{key}}}"), path.to_string_lossy().into_owned());
        }
        for (name, url) in mocks {
            values.insert(format!("${{mock:{name}}}"), url.clone());
        }
        // Centrally prebuilt release binaries (architect builds them; slices
        // never build). Fixtures reference plugin executables through this
        // token because the plugin launcher strips the environment.
        values.insert("${prebuilt_bin}".into(), prebuilt_bin_dir());
        let shim_dir = home.path("shims");
        fs::create_dir_all(&shim_dir)?;
        values.insert(
            "${shim_dir}".into(),
            shim_dir.to_string_lossy().into_owned(),
        );
        if let Some(script) = &case.agent_script {
            use crate::mocks::{
                acp_agent::{AcpShape, install_agent},
                shims::{ShimAction, install_shim},
            };
            for (name, shape) in [
                ("cursor", AcpShape::Cursor),
                ("kiro", AcpShape::Kiro),
                ("opencode", AcpShape::OpenCode),
            ] {
                let agent = home.path(&format!("agent-{name}"));
                install_agent(&agent, shape, script)?;
                install_shim(
                    &shim_dir.join(name),
                    &home.path("logs/exec.jsonl"),
                    &ShimAction::Agent(agent.clone()),
                )?;
                values.insert(
                    format!("${{agent:{name}}}"),
                    agent.to_string_lossy().into_owned(),
                );
            }
        }
        // Keep sockets bound until every name has been allocated, avoiding duplicate ports.
        let mut listeners = BTreeMap::new();
        for name in &case.ports {
            if name.is_empty()
                || !name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                return Err(ParityError::Invalid("invalid port name".into()));
            }
            let listener = TcpListener::bind("127.0.0.1:0")?;
            if values
                .insert(
                    format!("${{port:{name}}}"),
                    listener.local_addr()?.port().to_string(),
                )
                .is_some()
            {
                return Err(ParityError::Invalid("duplicate port name".into()));
            }
            listeners.insert(format!("${{port:{name}}}"), listener);
        }
        let tokens = Self(
            values,
            RefCell::new(listeners),
            RefCell::new((Vec::new(), BTreeMap::new())),
        );
        if let Some(fixture) = &case.fixture {
            let relative = Path::new(fixture);
            if relative
                .components()
                .any(|c| !matches!(c, Component::Normal(_) | Component::CurDir))
            {
                return Err(ParityError::Invalid(
                    "fixture path escapes parity root".into(),
                ));
            }
            let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/parity");
            let source = root.join(relative);
            let canonical_root = root.canonicalize()?;
            let canonical_source = source
                .canonicalize()
                .map_err(|error| fixture_io_error("resolve fixture", &source, error))?;
            if !canonical_source.starts_with(canonical_root) || !canonical_source.is_dir() {
                return Err(ParityError::Invalid("invalid fixture directory".into()));
            }
            tokens.copy_dir(&canonical_source, &home.path("project"))?;
        }
        set_private_fixture_dirs(&home.path("project"), &case.private_fixture_dirs)?;
        Ok(tokens)
    }
    /// Hand over all reservations immediately before the first product spawn.
    pub(crate) fn release_ports(&self) {
        self.1.borrow_mut().clear();
    }
    fn copy_dir(&self, source: &Path, dest: &Path) -> Result<(), ParityError> {
        for entry in fs::read_dir(source)
            .map_err(|e| fixture_io_error("read fixture directory", source, e))?
        {
            let entry = entry.map_err(|e| fixture_io_error("read fixture entry", source, e))?;
            let entry_path = entry.path();
            let kind = entry
                .file_type()
                .map_err(|e| fixture_io_error("inspect fixture entry", &entry_path, e))?;
            let target = dest.join(entry.file_name());
            if kind.is_symlink() {
                return Err(ParityError::Invalid(
                    "fixture symlinks are forbidden".into(),
                ));
            }
            if kind.is_dir() {
                fs::create_dir(&target)
                    .map_err(|e| fixture_io_error("create fixture directory", &target, e))?;
                self.copy_dir(&entry_path, &target)?;
                let metadata = entry
                    .metadata()
                    .map_err(|e| fixture_io_error("inspect fixture entry", &entry_path, e))?;
                fs::set_permissions(&target, metadata.permissions())
                    .map_err(|e| fixture_io_error("set fixture permissions", &target, e))?;
            } else if kind.is_file() {
                let bytes = fs::read(&entry_path)
                    .map_err(|e| fixture_io_error("read fixture file", &entry_path, e))?;
                let bytes = match String::from_utf8(bytes) {
                    Ok(s) => self.expand(&s)?.into_bytes(),
                    Err(e) => e.into_bytes(),
                };
                fs::write(&target, bytes)
                    .map_err(|e| fixture_io_error("write fixture file", &target, e))?;
                let metadata = entry
                    .metadata()
                    .map_err(|e| fixture_io_error("inspect fixture entry", &entry_path, e))?;
                fs::set_permissions(&target, metadata.permissions())
                    .map_err(|e| fixture_io_error("set fixture permissions", &target, e))?;
            } else {
                return Err(ParityError::Invalid("unsupported fixture entry".into()));
            }
        }
        Ok(())
    }
    pub(crate) fn add_output(&self, name: Option<String>, stdout: String) {
        self.2.borrow_mut().0.push((name, stdout));
    }
    pub(crate) fn expand(&self, input: &str) -> Result<String, ParityError> {
        let mut result = input.to_owned();
        for (token, value) in &self.0 {
            result = result.replace(token, value);
        }
        for token in step_tokens(input)? {
            let content = &token[7..token.len() - 1];
            let (selector, query) = content
                .split_once(':')
                .ok_or_else(|| ParityError::Invalid(format!("invalid prior-step token {token}")))?;
            let mut state = self.2.borrow_mut();
            let index = selector
                .parse::<usize>()
                .ok()
                .or_else(|| {
                    state
                        .0
                        .iter()
                        .position(|(name, _)| name.as_deref() == Some(selector))
                })
                .ok_or_else(|| {
                    ParityError::Invalid(format!(
                        "unresolved prior-step token {token}: unknown step"
                    ))
                })?;
            let stdout = &state
                .0
                .get(index)
                .ok_or_else(|| {
                    ParityError::Invalid(format!(
                        "unresolved prior-step token {token}: step not complete"
                    ))
                })?
                .1;
            let resolved = if let Some(pattern) = query.strip_prefix("stdout-line:") {
                let pattern = regex::Regex::new(pattern)
                    .map_err(|e| ParityError::Invalid(format!("invalid prior-step regex: {e}")))?;
                if pattern.captures_len() != 2 {
                    return Err(ParityError::Invalid(format!(
                        "prior-step regex must have one capture: {token}"
                    )));
                }
                stdout.lines().find_map(|line| {
                    pattern
                        .captures(line)
                        .and_then(|c| c.get(1))
                        .map(|m| m.as_str().to_owned())
                })
            } else {
                let json: serde_json::Value = serde_json::from_str(stdout).map_err(|e| {
                    ParityError::Invalid(format!(
                        "unresolved prior-step token {token}: stdout is not JSON: {e}"
                    ))
                })?;
                json.pointer(query).map(|v| {
                    v.as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| v.to_string())
                })
            }
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ParityError::Invalid(format!("unresolved prior-step token {token}")))?;
            result = result.replace(token, &resolved);
            state.1.insert(token.to_owned(), (resolved, index));
        }
        if result.contains("${step:") {
            return Err(ParityError::Invalid("unresolved prior-step token".into()));
        }
        if result.contains("${mock:")
            || result.contains("${port:")
            || result.contains("${agent:")
            || ["${case_tmp}", "${fixture}", "${home}"]
                .iter()
                .any(|s| result.contains(s))
        {
            return Err(ParityError::Invalid("unknown interpolation token".into()));
        }
        Ok(result)
    }
    pub(crate) fn normalize_value(&self, value: &mut serde_json::Value) {
        self.normalize_value_for_step(value, usize::MAX);
    }

    pub(crate) fn normalize_value_for_step(
        &self,
        value: &mut serde_json::Value,
        step_index: usize,
    ) {
        match value {
            serde_json::Value::String(text) => *text = self.normalize_for_step(text, step_index),
            serde_json::Value::Array(items) => items
                .iter_mut()
                .for_each(|item| self.normalize_value_for_step(item, step_index)),
            serde_json::Value::Object(map) => {
                let old = std::mem::take(map);
                for (key, mut value) in old {
                    self.normalize_value_for_step(&mut value, step_index);
                    map.insert(self.normalize_for_step(&key, step_index), value);
                }
            }
            _ => {}
        }
    }
    pub(crate) fn normalize(&self, input: &str) -> String {
        self.normalize_for_step(input, usize::MAX)
    }

    pub(crate) fn normalize_for_step(&self, input: &str, step_index: usize) -> String {
        let mut pairs: Vec<(String, String)> = self
            .0
            .iter()
            .filter(|(token, _)| token.as_str() != "${product}")
            .map(|(token, value)| (token.clone(), value.clone()))
            .collect();
        for (token, value) in &self.0 {
            if ["${case_tmp}", "${fixture}", "${home}"].contains(&token.as_str())
                && let Ok(canonical) = Path::new(value).canonicalize()
            {
                pairs.push((token.clone(), canonical.to_string_lossy().into_owned()));
            }
        }
        // macOS exposes the same temporary directory under both spellings.
        // JSON-producing tools may also escape each slash in their stdout.
        let path_pairs: Vec<_> = pairs
            .iter()
            .filter(|(token, _)| ["${case_tmp}", "${fixture}", "${home}"].contains(&token.as_str()))
            .cloned()
            .collect();
        for (token, value) in path_pairs {
            #[cfg(target_os = "macos")]
            if let Some(suffix) = value.strip_prefix("/private/tmp/") {
                let alias = format!("/tmp/{suffix}");
                pairs.push((token.clone(), alias.replace('/', "\\/")));
                pairs.push((token.clone(), alias));
            }
            pairs.push((token, value.replace('/', "\\/")));
        }
        pairs.extend(
            self.2
                .borrow()
                .1
                .iter()
                .filter(|(_, (value, source))| {
                    *source < step_index
                        && value.len() >= 6
                        && value
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
                })
                .map(|(k, (v, _))| (k.clone(), v.clone())),
        );
        pairs.sort_by_key(|(_, value)| std::cmp::Reverse(value.len()));
        let mut result = input.to_owned();
        for (token, value) in pairs {
            if token.starts_with("${port:") {
                result = replace_port(&result, &value, &token);
            } else if token.starts_with("${step:") {
                result = replace_step_value(&result, &value, &token);
            } else {
                result = result.replace(&value, &token);
            }
        }
        result
    }
}

/// Absolute path of the workspace `target/release` directory.
fn prebuilt_bin_dir() -> String {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../target/release");
    dir.canonicalize()
        .unwrap_or(dir)
        .to_string_lossy()
        .into_owned()
}

#[cfg(unix)]
fn set_private_fixture_dirs(root: &Path, dirs: &[String]) -> Result<(), ParityError> {
    use std::os::unix::fs::PermissionsExt;
    for dir in dirs {
        let relative = Path::new(dir);
        if relative.as_os_str().is_empty()
            || relative
                .components()
                .any(|c| !matches!(c, Component::Normal(_)))
        {
            return Err(ParityError::Invalid(
                "invalid private fixture directory".into(),
            ));
        }
        let target = root.join(relative);
        let canonical = target.canonicalize()?;
        if !canonical.starts_with(root.canonicalize()?) || !canonical.is_dir() {
            return Err(ParityError::Invalid(
                "invalid private fixture directory".into(),
            ));
        }
        fs::set_permissions(&canonical, fs::Permissions::from_mode(0o700))?;
        make_private_tree(&canonical)?;
    }
    Ok(())
}

/// Products such as Noko refuse credential/config files readable by others,
/// and checkout modes are not under the fixture author's control: inside a
/// private fixture directory every file becomes owner-only (0600, or 0700 when
/// any execute bit was set) and every subdirectory 0700.
#[cfg(unix)]
fn make_private_tree(dir: &Path) -> Result<(), ParityError> {
    use std::os::unix::fs::PermissionsExt;
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        let path = entry.path();
        if kind.is_dir() {
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700))?;
            make_private_tree(&path)?;
        } else if kind.is_file() {
            let executable = entry.metadata()?.permissions().mode() & 0o111 != 0;
            let mode = if executable { 0o700 } else { 0o600 };
            fs::set_permissions(&path, fs::Permissions::from_mode(mode))?;
        }
    }
    Ok(())
}

#[cfg(not(unix))]
fn set_private_fixture_dirs(_root: &Path, dirs: &[String]) -> Result<(), ParityError> {
    if dirs.is_empty() {
        Ok(())
    } else {
        Err(ParityError::Invalid(
            "private fixture directories require Unix".into(),
        ))
    }
}

// Install only a synthetic credential and provider inside the isolated case home.
#[cfg(unix)]
fn provision_openrouter_fixture(home: &IsolatedHome) -> Result<(), ParityError> {
    use std::os::unix::fs::PermissionsExt;
    let parent = home.path("home/.noko");
    let root = parent.join("nokoapp");
    for directory in [&parent, &root] {
        fs::create_dir_all(directory)?;
        fs::set_permissions(directory, fs::Permissions::from_mode(0o700))?;
    }
    let provider = root.join("providers.json");
    fs::write(&provider, br#"{"instances":{"parity-openrouter":{"id":"parity-openrouter","driver":"open-router","kind":{"DecisionEngine":{"engine":"OpenRouterDecisions","question_kinds":["Noul","Choice","Score"],"api_key_env":"OPENROUTER_API_KEY"}},"env":[],"custom_models":[]}},"reports":{}}"#)?;
    fs::set_permissions(&provider, fs::Permissions::from_mode(0o600))?;
    let executable = home.path("bin/kinko");
    fs::write(
        &executable,
        "#!/bin/sh\nif [ \"$#\" -eq 4 ] && [ \"$1\" = get ] && [ \"$2\" = OPENROUTER_API_KEY ] && [ \"$3\" = --reveal ] && [ \"$4\" = --force ]; then\n  printf '%s\\n' synthetic-parity-credential\nelse\n  exit 1\nfi\n",
    )?;
    fs::set_permissions(executable, fs::Permissions::from_mode(0o700))?;
    Ok(())
}

#[cfg(not(unix))]
fn provision_openrouter_fixture(_home: &IsolatedHome) -> Result<(), ParityError> {
    Err(ParityError::Invalid(
        "OpenRouter fixture requires Unix".into(),
    ))
}

fn replace_step_value(input: &str, value: &str, token: &str) -> String {
    let is_identifier = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '-';
    let mut result = String::new();
    let mut end = 0;
    for (start, _) in input.match_indices(value) {
        let after = start + value.len();
        if input[..start]
            .chars()
            .next_back()
            .is_some_and(is_identifier)
            || input[after..].chars().next().is_some_and(is_identifier)
        {
            continue;
        }
        result.push_str(&input[end..start]);
        result.push_str(token);
        end = after;
    }
    result.push_str(&input[end..]);
    result
}

fn step_tokens(input: &str) -> Result<Vec<&str>, ParityError> {
    let mut tokens = Vec::new();
    let mut offset = 0;
    while let Some(start) = input[offset..].find("${step:") {
        let start = offset + start;
        let mut depth = 0usize;
        let mut escaped = false;
        let mut end = None;
        for (relative, ch) in input[start + 7..].char_indices() {
            if escaped {
                escaped = false;
                continue;
            }
            if ch == '\\' {
                escaped = true;
                continue;
            }
            if ch == '{' {
                depth += 1;
            }
            if ch == '}' {
                if depth == 0 {
                    end = Some(start + 7 + relative + 1);
                    break;
                }
                depth -= 1;
            }
        }
        let end =
            end.ok_or_else(|| ParityError::Invalid("unterminated prior-step token".into()))?;
        tokens.push(&input[start..end]);
        offset = end;
    }
    Ok(tokens)
}

// Only replace ports in host:port and URL contexts, never standalone numbers.
fn replace_port(input: &str, port: &str, token: &str) -> String {
    let mut result = String::with_capacity(input.len());
    let mut start = 0;
    for (offset, _) in input.match_indices(port) {
        let end = offset + port.len();
        let bytes = input.as_bytes();
        let colon = offset > 0 && bytes[offset - 1] == b':';
        let host =
            offset > 1 && (bytes[offset - 2].is_ascii_alphanumeric() || bytes[offset - 2] == b']');
        let boundary = end == bytes.len() || !bytes[end].is_ascii_alphanumeric();
        if colon && host && boundary {
            result.push_str(&input[start..offset]);
            result.push_str(token);
            start = end;
        }
    }
    result.push_str(&input[start..]);
    result
}

/// Compile the synthetic engine locally and provision only the isolated case home.
#[cfg(target_os = "macos")]
fn provision_native_engine(home: &IsolatedHome) -> Result<(), ParityError> {
    use std::os::unix::fs::PermissionsExt;
    let source = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/parity/features/impl11-native/mock-engine/container.c");
    let libexec = home.trusted_fixture_dir()?.join("libexec");
    fs::create_dir(&libexec)?;
    fs::set_permissions(&libexec, fs::Permissions::from_mode(0o700))?;
    let plugins = libexec.join("container-plugins");
    fs::create_dir(&plugins)?;
    fs::set_permissions(&plugins, fs::Permissions::from_mode(0o700))?;
    let cli = libexec.join("container");
    let output = std::process::Command::new("/usr/bin/cc")
        .arg(&source)
        .arg("-o")
        .arg(&cli)
        .output()?;
    if !output.status.success() {
        return Err(ParityError::Invalid(format!(
            "synthetic engine compilation failed: {}",
            String::from_utf8_lossy(&output.stderr)
        )));
    }
    fs::set_permissions(&cli, fs::Permissions::from_mode(0o755))?;
    let config_dir = home.path("home/.noko");
    let app = config_dir.join("nokoapp");
    fs::create_dir_all(&app)?;
    fs::set_permissions(&config_dir, fs::Permissions::from_mode(0o700))?;
    fs::set_permissions(&app, fs::Permissions::from_mode(0o700))?;
    let config = config_dir.join("config.toml");
    fs::write(
        &config,
        format!(
            "[sandbox.apple_container]\nenabled=true\ncli_path={:?}\nallowed_versions=['9.9.9']\ntrust_admin_group=true\n",
            cli.to_string_lossy()
        ),
    )?;
    fs::set_permissions(config, fs::Permissions::from_mode(0o600))?;
    let registry = app.join("containers.toml");
    fs::write(
        &registry,
        format!(
            "[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath={:?}\n",
            cli.to_string_lossy()
        ),
    )?;
    fs::set_permissions(registry, fs::Permissions::from_mode(0o600))?;
    Ok(())
}

#[cfg(not(target_os = "macos"))]
fn provision_native_engine(_home: &IsolatedHome) -> Result<(), ParityError> {
    Err(ParityError::Invalid(
        "synthetic Apple Container engine requires macOS".into(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{CaseId, Netguard};

    #[test]
    fn concurrent_cases_copy_the_same_fixture_into_independent_homes() {
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(8));
        let threads: Vec<_> = (0..8)
            .map(|index| {
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    let home = IsolatedHome::new(false).unwrap();
                    let case: ParityCase = serde_json::from_value(serde_json::json!({
                        "id":"fixture-concurrent", "products":[], "netguard":"proxy", "steps":[],
                        "fixture":"features/_examples/fixtures/interpolation", "ports":["api"],
                        "mocks":[], "normalize":[], "compare":[]
                    }))
                    .unwrap();
                    barrier.wait();
                    let _tokens = Tokens::new(&case, &home, &BTreeMap::new(), "noko").unwrap();
                    let copied = home.path("project/sample.txt");
                    assert!(
                        fs::read_to_string(&copied)
                            .unwrap()
                            .contains(&home.path("home").to_string_lossy().to_string())
                    );
                    fs::write(&copied, index.to_string()).unwrap();
                    barrier.wait();
                    assert_eq!(fs::read_to_string(copied).unwrap(), index.to_string());
                    home.root().to_path_buf()
                })
            })
            .collect();
        let roots: std::collections::HashSet<_> = threads
            .into_iter()
            .map(|thread| thread.join().unwrap())
            .collect();
        assert_eq!(roots.len(), 8);
    }

    #[test]
    fn missing_fixture_error_identifies_source_path() {
        let home = IsolatedHome::new(false).unwrap();
        let case: ParityCase = serde_json::from_value(serde_json::json!({
            "id":"fixture-missing", "products":[], "netguard":"proxy", "steps":[],
            "fixture":"fixtures/does-not-exist-parity-test", "mocks":[], "normalize":[], "compare":[]
        })).unwrap();
        let error = match Tokens::new(&case, &home, &BTreeMap::new(), "noko") {
            Ok(_) => panic!("missing fixture unexpectedly resolved"),
            Err(error) => error.to_string(),
        };
        assert!(
            error.contains("fixtures/does-not-exist-parity-test"),
            "{error}"
        );
        assert!(error.contains("resolve fixture"), "{error}");
    }

    #[cfg(unix)]
    #[test]
    fn openrouter_fixture_is_private_and_scoped_to_mock_cases() {
        use std::os::unix::fs::PermissionsExt;
        let home = IsolatedHome::new(false).unwrap();
        let case: ParityCase = serde_json::from_value(serde_json::json!({
            "id":"openrouter-test", "products":["noko"], "netguard":"proxy", "steps":[],
            "env":{"NOKO_PARITY_MODE":"1", "NOKO_PARITY_OPENROUTER_BASE_URL":"${mock:openrouter}"},
            "mocks":[], "normalize":[], "compare":[]
        }))
        .unwrap();
        let mocks = BTreeMap::from([("openrouter".into(), "http://127.0.0.1:1234".into())]);
        Tokens::new(&case, &home, &mocks, "noko").unwrap();
        let provider = home.path("home/.noko/nokoapp/providers.json");
        for directory in ["home/.noko", "home/.noko/nokoapp"] {
            assert_eq!(
                fs::metadata(home.path(directory))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
        }
        let value: serde_json::Value =
            serde_json::from_slice(&fs::read(&provider).unwrap()).unwrap();
        assert_eq!(
            value["instances"]["parity-openrouter"]["driver"],
            "open-router"
        );
        assert_eq!(
            fs::metadata(provider).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let executable = home.path("bin/kinko");
        let result = std::process::Command::new(&executable)
            .args(["get", "OPENROUTER_API_KEY", "--reveal", "--force"])
            .output()
            .unwrap();
        assert!(result.status.success());
        assert_eq!(result.stdout, b"synthetic-parity-credential\n");
        assert!(
            !std::process::Command::new(executable)
                .arg("delete")
                .status()
                .unwrap()
                .success()
        );
        let other = IsolatedHome::new(false).unwrap();
        Tokens::new(&case, &other, &mocks, "riela").unwrap();
        assert!(!other.path("bin/kinko").exists());
    }

    #[test]
    fn expands_prior_stdout_and_normalizes_values() {
        let tokens = Tokens(
            BTreeMap::new(),
            RefCell::new(BTreeMap::new()),
            RefCell::new((Vec::new(), BTreeMap::new())),
        );
        tokens.add_output(Some("create".into()), r#"{"id":"abc123"}"#.into());
        tokens.add_output(None, "created: xyz789\nnum: 42\n".into());
        assert_eq!(tokens.expand("id=${step:create:/id}").unwrap(), "id=abc123");
        assert_eq!(
            tokens
                .expand("${step:1:stdout-line:created: (.*)}")
                .unwrap(),
            "xyz789"
        );
        assert_eq!(
            tokens.normalize("abc123 xyz789"),
            "${step:create:/id} ${step:1:stdout-line:created: (.*)}"
        );
        assert_eq!(
            tokens
                .expand("${step:1:stdout-line:num: ([0-9]{2})}")
                .unwrap(),
            "42"
        );
        assert_eq!(tokens.normalize_for_step("abc123", 0), "abc123");
        assert_eq!(
            tokens.normalize("prefixabc123 abc123suffix abc123"),
            "prefixabc123 abc123suffix ${step:create:/id}"
        );
        assert_eq!(tokens.normalize("42 and true"), "42 and true");
        assert!(tokens.expand("${step:9:/id}").is_err());
        assert!(tokens.expand("${step:1:stdout-line:(a)(b)}").is_err());
    }

    #[test]
    fn provisions_agents_and_shims_in_case_root() {
        let home = IsolatedHome::new(false).unwrap();
        let case: ParityCase = serde_json::from_value(serde_json::json!({
            "id":"agents", "products":["noko"], "netguard":"proxy", "steps":[],
            "agent_script":{"text":"ok","model":"synthetic","request_permission":false,"wait_for_cancel":false},
            "mocks":[], "normalize":[], "compare":[]
        })).unwrap();
        let tokens = Tokens::new(&case, &home, &BTreeMap::new(), "noko").unwrap();
        assert_eq!(tokens.expand("${product}").unwrap(), "noko");
        assert_eq!(tokens.normalize("noko output"), "noko output");
        for name in ["cursor", "kiro", "opencode"] {
            let agent = tokens.expand(&format!("${{agent:{name}}}")).unwrap();
            assert!(Path::new(&agent).is_file());
            assert!(
                Path::new(&tokens.expand("${shim_dir}").unwrap())
                    .join(name)
                    .is_file()
            );
        }
    }

    #[test]
    fn copies_and_interpolates_synthetic_fixture() {
        let home = IsolatedHome::new(false).unwrap();
        let case: ParityCase = serde_json::from_value(serde_json::json!({
            "id":"fixture-test", "products":[], "netguard":"proxy", "steps":[],
            "fixture":"features/_examples/fixtures/interpolation", "ports":["api"],
            "mocks":[], "normalize":[], "compare":[]
        }))
        .unwrap();
        assert_eq!(case.id, CaseId("fixture-test".into()));
        assert_eq!(case.netguard, Netguard::Proxy);
        let tokens = Tokens::new(&case, &home, &BTreeMap::new(), "noko").unwrap();
        for (token, path) in [
            ("${case_tmp}", home.root().to_path_buf()),
            ("${fixture}", home.path("project")),
            ("${home}", home.path("home")),
        ] {
            assert_eq!(tokens.normalize(&path.to_string_lossy()), token);
            assert_eq!(
                tokens.normalize(&path.canonicalize().unwrap().to_string_lossy()),
                token
            );
        }
        let contents = fs::read_to_string(home.path("project/sample.txt")).unwrap();
        assert_eq!(
            tokens.normalize(&contents),
            format!(
                "root=${{case_tmp}} fixture=${{fixture}} home=${{home}} port={}\n",
                tokens.expand("${port:api}").unwrap()
            )
        );
        let mut structured = serde_json::json!({"path": home.path("project/file").to_string_lossy(), "nested": [home.path("home").to_string_lossy()]});
        tokens.normalize_value(&mut structured);
        assert_eq!(
            structured,
            serde_json::json!({"path":"${fixture}/file", "nested":["${home}"]})
        );
        let port = tokens.expand("${port:api}").unwrap();
        let value = format!("http://127.0.0.1:{port}/ {port} 1{port} {port}2");
        assert_eq!(
            tokens.normalize(&value),
            format!("http://127.0.0.1:${{port:api}}/ {port} 1{port} {port}2")
        );
        assert!(tokens.expand("${port:missing}").is_err());
    }

    #[cfg(unix)]
    #[test]
    fn normalizes_both_symlink_and_canonical_path_spellings() {
        use std::os::unix::fs::symlink;
        let home = IsolatedHome::new(false).unwrap();
        let alias = home.path("alias");
        symlink(home.path("project"), &alias).unwrap();
        let tokens = Tokens(
            BTreeMap::from([("${fixture}".into(), alias.to_string_lossy().into_owned())]),
            RefCell::new(BTreeMap::new()),
            RefCell::new((Vec::new(), BTreeMap::new())),
        );
        assert_eq!(
            tokens.normalize(&format!("{}/file", alias.display())),
            "${fixture}/file"
        );
        assert_eq!(
            tokens.normalize(&format!("{}/file", alias.canonicalize().unwrap().display())),
            "${fixture}/file"
        );
    }

    #[test]
    fn normalizes_escaped_json_path_in_stdout_and_events() {
        let home = IsolatedHome::new(false).unwrap();
        let case: ParityCase = serde_json::from_value(serde_json::json!({
            "id":"escaped-path", "products":[], "netguard":"proxy", "steps":[],
            "mocks":[], "normalize":[], "compare":[]
        }))
        .unwrap();
        let tokens = Tokens::new(&case, &home, &BTreeMap::new(), "riela").unwrap();
        let root = home.root().to_string_lossy();
        let spellings = [root.to_string(), root.replacen("/private/tmp/", "/tmp/", 1)];
        for path in spellings {
            let escaped = path.replace('/', "\\/");
            assert_eq!(
                tokens.normalize(&format!(r#"{{"sourcePath":"{escaped}\/file"}}"#)),
                r#"{"sourcePath":"${case_tmp}\/file"}"#
            );
            let mut event = serde_json::json!({"backendWorkingDirectory": path});
            tokens.normalize_value(&mut event);
            assert_eq!(event["backendWorkingDirectory"], "${case_tmp}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn fixture_copy_preserves_executable_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let home = IsolatedHome::new(false).unwrap();
        let source = home.path("source");
        fs::create_dir(&source).unwrap();
        let script = source.join("script");
        fs::write(&script, "#!/bin/sh\n").unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        Tokens(
            BTreeMap::new(),
            RefCell::new(BTreeMap::new()),
            RefCell::new((Vec::new(), BTreeMap::new())),
        )
        .copy_dir(&source, &home.path("project"))
        .unwrap();
        assert_eq!(
            fs::metadata(home.path("project/script"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o755
        );
    }

    #[cfg(unix)]
    #[test]
    fn fixture_copy_preserves_private_directory_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let home = IsolatedHome::new(false).unwrap();
        let source = home.path("source");
        let private = source.join("private");
        fs::create_dir_all(&private).unwrap();
        fs::write(private.join("file"), "fixture").unwrap();
        fs::set_permissions(&private, fs::Permissions::from_mode(0o700)).unwrap();
        Tokens(
            BTreeMap::new(),
            RefCell::new(BTreeMap::new()),
            RefCell::new((Vec::new(), BTreeMap::new())),
        )
        .copy_dir(&source, &home.path("project"))
        .unwrap();
        let copied = home.path("project/private");
        assert_eq!(
            fs::metadata(&copied).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(fs::read_to_string(copied.join("file")).unwrap(), "fixture");
    }

    #[cfg(unix)]
    #[test]
    fn private_fixture_directories_are_set_independently_of_checkout_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let home = IsolatedHome::new(false).unwrap();
        let root = home.path("project");
        let private = root.join(".noko/nokoapp");
        fs::create_dir_all(&private).unwrap();
        fs::set_permissions(&private, fs::Permissions::from_mode(0o755)).unwrap();
        set_private_fixture_dirs(&root, &[".noko/nokoapp".into()]).unwrap();
        assert_eq!(
            fs::metadata(&private).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert!(set_private_fixture_dirs(&root, &["../escape".into()]).is_err());
    }

    #[test]
    fn prebuilt_bin_token_is_absolute_workspace_release_dir() {
        let dir = super::prebuilt_bin_dir();
        assert!(Path::new(&dir).is_absolute());
        assert!(dir.ends_with("target/release"));
    }

    #[cfg(unix)]
    #[test]
    fn private_fixture_files_become_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let home = IsolatedHome::new(false).unwrap();
        let root = home.path("project");
        let private = root.join("home/.noko");
        fs::create_dir_all(private.join("plugins")).unwrap();
        let config = private.join("config.toml");
        let tool = private.join("plugins/tool");
        fs::write(&config, "x").unwrap();
        fs::write(&tool, "#!/bin/sh\n").unwrap();
        fs::set_permissions(&config, fs::Permissions::from_mode(0o644)).unwrap();
        fs::set_permissions(&tool, fs::Permissions::from_mode(0o755)).unwrap();
        set_private_fixture_dirs(&root, &["home/.noko".into()]).unwrap();
        let mode = |p: &Path| fs::metadata(p).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&config), 0o600);
        assert_eq!(mode(&tool), 0o700);
        assert_eq!(mode(&private.join("plugins")), 0o700);
    }
}
