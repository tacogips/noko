//! Filesystem-based architectural checks.
use crate::{ArchConfig, ArchViolation, RuleId, violation};
use std::{
    fs,
    path::{Path, PathBuf},
};

/// Recursively find Rust files, ignoring absent directories.
pub fn rust_files(path: &Path) -> anyhow::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    if !path.exists() {
        return Ok(out);
    }
    if path.is_file() {
        if path.extension().is_some_and(|e| e == "rs") {
            out.push(path.to_path_buf());
        }
        return Ok(out);
    }
    for entry in fs::read_dir(path)? {
        out.extend(rust_files(&entry?.path())?);
    }
    Ok(out)
}

/// Mask comments and string literals while retaining code and newlines.
#[must_use]
pub fn code_only(s: &str) -> String {
    lex(s).0
}

fn char_literal_end(source: &str, start: usize) -> Option<usize> {
    let bytes = source.as_bytes();
    let byte_literal = bytes.get(start) == Some(&b'b');
    let quote = start + usize::from(byte_literal);
    if bytes.get(quote) != Some(&b'\'') {
        return None;
    }
    let first = quote + 1;
    let end = if bytes.get(first) == Some(&b'\\') {
        match *bytes.get(first + 1)? {
            b'x' => {
                let digits = bytes.get(first + 2..first + 4)?;
                if !digits.iter().all(u8::is_ascii_hexdigit) {
                    return None;
                }
                first + 4
            }
            b'u' if !byte_literal && bytes.get(first + 2) == Some(&b'{') => {
                let mut j = first + 3;
                while bytes
                    .get(j)
                    .is_some_and(|b| b.is_ascii_hexdigit() || *b == b'_')
                {
                    j += 1;
                }
                if j == first + 3 || bytes.get(j) != Some(&b'}') {
                    return None;
                }
                j + 1
            }
            b'\n' | b'\r' => return None,
            _ => first + 2,
        }
    } else {
        let c = source.get(first..)?.chars().next()?;
        if matches!(c, '\'' | '\\' | '\n' | '\r') || (byte_literal && !c.is_ascii()) {
            return None;
        }
        first + c.len_utf8()
    };
    (bytes.get(end) == Some(&b'\'')).then_some(end + 1)
}

fn lex(s: &str) -> (String, Vec<(usize, usize)>) {
    let bytes = s.as_bytes();
    let mut out = bytes.to_vec();
    let mut i = 0;
    let mut literals = Vec::new();
    while i < bytes.len() {
        let start = i;
        if let Some(end) = char_literal_end(s, i) {
            i = end;
            continue;
        }
        if bytes.get(i..i + 2) == Some(b"//") {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
        } else if bytes.get(i..i + 2) == Some(b"/*") {
            i += 2;
            let mut depth = 1;
            while i < bytes.len() && depth > 0 {
                if bytes.get(i..i + 2) == Some(b"/*") {
                    depth += 1;
                    i += 2;
                } else if bytes.get(i..i + 2) == Some(b"*/") {
                    depth -= 1;
                    i += 2;
                } else {
                    i += 1;
                }
            }
        } else {
            let mut raw = i;
            if matches!(bytes.get(raw), Some(b'b' | b'c')) {
                raw += 1;
            }
            if bytes.get(raw) == Some(&b'r') {
                let mut j = raw + 1;
                while bytes.get(j) == Some(&b'#') {
                    j += 1;
                }
                if bytes.get(j) == Some(&b'"') {
                    let hashes = j - raw - 1;
                    i = j + 1;
                    while i < bytes.len() {
                        if bytes[i] == b'"'
                            && bytes
                                .get(i + 1..i + 1 + hashes)
                                .is_some_and(|x| x.iter().all(|c| *c == b'#'))
                        {
                            i += 1 + hashes;
                            break;
                        }
                        i += 1;
                    }
                }
            }
            if i == start {
                let quote = if matches!(bytes.get(i), Some(b'b' | b'c'))
                    && bytes.get(i + 1) == Some(&b'"')
                {
                    i + 1
                } else {
                    i
                };
                if bytes.get(quote) == Some(&b'"') {
                    i = quote + 1;
                    while i < bytes.len() {
                        if bytes[i] == b'\\' {
                            i = (i + 2).min(bytes.len());
                        } else if bytes[i] == b'"' {
                            i += 1;
                            break;
                        } else {
                            i += 1;
                        }
                    }
                } else {
                    i += 1;
                    continue;
                }
            }
        }
        if !matches!(bytes.get(start..start + 2), Some(b"//" | b"/*")) {
            literals.push((start, i));
        }
        for byte in &mut out[start..i] {
            if *byte != b'\n' {
                *byte = b' ';
            }
        }
    }
    (String::from_utf8(out).unwrap_or_default(), literals)
}

fn user_surface_has_banned_word(source: &str, buildinfo: bool) -> bool {
    let (code, literals) = lex(source);
    for (start, end) in literals {
        if !source[start..end].to_ascii_lowercase().contains("gateway") {
            continue;
        }
        let prefix = &code[..start];
        // Delimit statements so unrelated identifiers cannot mark an internal string as help.
        let context = prefix.rsplit([';', '{', '}']).next().unwrap_or("");
        let compact: String = context.chars().filter(|c| !c.is_whitespace()).collect();
        if ["help(", "about(", "version(", "help=", "about=", "version="]
            .iter()
            .any(|pattern| compact.to_ascii_lowercase().contains(pattern))
            || (buildinfo
                && (compact.to_ascii_lowercase().contains("version:")
                    || compact.to_ascii_lowercase().contains("version=")))
        {
            return true;
        }
        if buildinfo {
            let function = prefix.rfind("fn format_version");
            if let Some(position) = function {
                let body = &prefix[position..];
                let mut depth = 0_i32;
                let mut entered = false;
                let mut closed = false;
                for byte in body.bytes() {
                    if byte == b'{' {
                        depth += 1;
                        entered = true;
                    }
                    if byte == b'}' {
                        depth -= 1;
                        if entered && depth == 0 {
                            closed = true;
                            break;
                        }
                    }
                }
                if entered && !closed {
                    return true;
                }
            }
        }
    }
    false
}

fn description_has_banned_word(value: &toml::Value) -> bool {
    match value {
        toml::Value::Table(table) => table.iter().any(|(key, value)| {
            (key == "description"
                && value
                    .as_str()
                    .is_some_and(|v| v.to_ascii_lowercase().contains("gateway")))
                || description_has_banned_word(value)
        }),
        toml::Value::Array(items) => items.iter().any(description_has_banned_word),
        _ => false,
    }
}

fn tokens(code: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let bytes = code.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_' {
            let start = i;
            while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
            }
            out.push(&code[start..i]);
        } else if bytes.get(i..i + 2) == Some(b"::") {
            out.push("::");
            i += 2;
        } else if bytes[i].is_ascii() {
            if !bytes[i].is_ascii_whitespace() {
                out.push(&code[i..i + 1]);
            }
            i += 1;
        } else {
            i += 1;
        }
    }
    out
}

fn use_tree<'a>(
    t: &[&'a str],
    i: &mut usize,
    prefix: &[&'a str],
    imports: &mut Vec<(Vec<&'a str>, &'a str)>,
) {
    let Some(&name) = t.get(*i) else {
        return;
    };
    if name == "{" {
        *i += 1;
        while *i < t.len() && t[*i] != "}" && t[*i] != ";" {
            let before = *i;
            use_tree(t, i, prefix, imports);
            if *i == before {
                *i += 1;
            }
            if t.get(*i) == Some(&",") {
                *i += 1;
            }
        }
        if t.get(*i) == Some(&"}") {
            *i += 1;
        }
        return;
    }
    if !name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') && name != "*" {
        return;
    }
    *i += 1;
    let mut path = prefix.to_vec();
    path.push(name);
    if t.get(*i) == Some(&"::") {
        *i += 1;
        use_tree(t, i, &path, imports);
    } else {
        let alias = if t.get(*i) == Some(&"as") {
            *i += 1;
            let alias = t.get(*i).copied().unwrap_or(name);
            *i += 1;
            alias
        } else {
            name
        };
        imports.push((path, alias));
    }
}

fn is_call(t: &[&str], end: usize) -> bool {
    if t.get(end) == Some(&"(") {
        return true;
    }
    if t.get(end..end + 2) != Some(&["::", "<"]) {
        return false;
    }
    let mut depth = 0;
    for (offset, token) in t[end + 1..].iter().enumerate() {
        match *token {
            "<" => depth += 1,
            ">" => {
                depth -= 1;
                if depth == 0 {
                    return t.get(end + 2 + offset) == Some(&"(");
                }
            }
            _ => {}
        }
    }
    false
}

fn env_calls(code: &str) -> Vec<&'static str> {
    const NAMES: [&str; 5] = ["var", "var_os", "vars", "vars_os", "set_var"];
    let t = tokens(code);
    let mut imports = Vec::new();
    for (pos, token) in t.iter().enumerate() {
        if *token == "use" {
            let mut i = pos + 1;
            use_tree(&t, &mut i, &[], &mut imports);
        }
    }
    let mut found = Vec::new();
    for name in NAMES {
        let mut paths: Vec<Vec<&str>> = vec![vec!["std", "::", "env", "::", name]];
        for (path, alias) in &imports {
            if path.as_slice() == ["std", "env"] {
                paths.push(vec![alias, "::", name]);
            }
            if path.as_slice() == ["std", "env", "self"] {
                paths.push(vec![
                    if *alias == "self" { "env" } else { alias },
                    "::",
                    name,
                ]);
            }
            if path.as_slice() == ["std", "env", name] {
                paths.push(vec![alias]);
            }
            if path.as_slice() == ["std", "env", "*"] {
                paths.push(vec![name]);
            }
        }
        if imports
            .iter()
            .any(|(path, _)| path.as_slice() == ["std", "env", name])
            || paths.iter().any(|p| {
                t.windows(p.len()).enumerate().any(|(i, w)| {
                    w == p && (i == 0 || t[i - 1] != "::") && is_call(&t, i + p.len())
                })
            })
        {
            found.push(name);
        }
    }
    if imports
        .iter()
        .any(|(path, _)| path.as_slice() == ["std", "env", "*"])
    {
        found.push("*");
    }
    found
}

const REMOVED_PATH_ENV_VARS: [&str; 8] = [
    "NOKO_WEB_AUTH_ROOT",
    "NOKO_PLUGIN_REGISTRY_URL",
    "NOKO_GIT_EXECUTABLE",
    "RIELA_GIT_EXECUTABLE",
    "NOKO_VOICE_HELPER_PATH",
    "NOKO_DEFAULT_CONTAINER_PROFILE",
    "NOKO_DEFAULT_CONTAINER_RUNTIME",
    "NOKO_DEFAULT_CONTAINER_IMAGE",
];

const REMOVED_CLI_PATH_FLAGS: [&str; 6] = [
    "--session-store",
    "--artifact-root",
    "--workflow-definition-dir",
    "--event-root",
    "--runtime-environment-file",
    "--from-registry",
];

fn is_test_only_file(relative: &Path) -> bool {
    if relative.components().any(|c| c.as_os_str() == "tests") {
        return true;
    }
    relative
        .file_stem()
        .and_then(|s| s.to_str())
        .is_some_and(|stem| stem == "tests" || stem.ends_with("_tests") || stem.ends_with("_test"))
}

fn production_prefix(source: &str) -> &str {
    let mut offset = 0;
    for line in source.split_inclusive('\n') {
        let trimmed = line.trim_start();
        if trimmed.starts_with("#[cfg(test)]") || trimmed.starts_with("#[cfg(all(test,") {
            return &source[..offset];
        }
        offset += line.len();
    }
    source
}

fn unquote_string_literal(raw: &str) -> Option<&str> {
    let inner = raw.strip_prefix('"').and_then(|s| s.strip_suffix('"'))?;
    Some(inner)
}

fn find_removed_path_env_vars(source: &str) -> Vec<&'static str> {
    let prod = production_prefix(source);
    let (_, literals) = lex(prod);
    let mut found = Vec::new();
    for (start, end) in literals {
        if let Some(value) = unquote_string_literal(&prod[start..end])
            && let Some(&matched) = REMOVED_PATH_ENV_VARS.iter().find(|&&v| v == value)
            && !found.contains(&matched)
        {
            found.push(matched);
        }
    }
    found
}

fn find_removed_cli_path_flags(source: &str) -> Vec<&'static str> {
    let prod = production_prefix(source);
    let (code, literals) = lex(prod);
    let mut found = Vec::new();
    for (start, end) in literals {
        let Some(value) = unquote_string_literal(&prod[start..end]) else {
            continue;
        };
        let Some(&matched) = REMOVED_CLI_PATH_FLAGS.iter().find(|&&f| f == value) else {
            continue;
        };
        let before = code[..start].trim_end();
        let after = code[end..].trim_start();
        let looks_like_option_parse = before.ends_with("==")
            || before.ends_with("!=")
            || before.ends_with('|')
            || before.ends_with('(')
            || before.ends_with('[')
            || before.ends_with(',')
            || before.ends_with('{')
            || after.starts_with("=>")
            || after.starts_with('|')
            || after.starts_with("==")
            || after.starts_with("!=");
        if looks_like_option_parse && !found.contains(&matched) {
            found.push(matched);
        }
    }
    found
}

/// Apply environment isolation, user-facing wording and line limits.
pub fn check_files(root: &Path, config: &ArchConfig) -> anyhow::Result<Vec<ArchViolation>> {
    let mut out = Vec::new();
    for dir in ["crates", "bins", "src"] {
        for file in rust_files(&root.join(dir))? {
            let relative = file.strip_prefix(root)?;
            let source = fs::read_to_string(&file)?;
            if source.lines().count() >= 1000 {
                out.push(violation(
                    RuleId::FileLengthLimit,
                    relative,
                    "Rust file has at least 1000 lines",
                ));
            }
            let is_library = (relative.starts_with("crates")
                && relative.components().any(|c| c.as_os_str() == "src"))
                || (relative.starts_with("src") && relative != Path::new("src/main.rs"));
            let parity_binary = relative == Path::new("crates/tooling/noko-parity/src/main.rs");
            if is_library
                && !parity_binary
                && !config
                    .env_exemptions
                    .iter()
                    .any(|p| relative.starts_with(p))
            {
                for name in env_calls(&code_only(&source)) {
                    out.push(violation(
                        RuleId::EnvIsolation,
                        relative,
                        if name == "*" {
                            "ambient environment import: *".to_owned()
                        } else {
                            format!("ambient environment call: {name}")
                        },
                    ));
                }
            }
            let buildinfo = relative.starts_with("crates/foundation/noko-buildinfo/src");
            if (relative.starts_with("bins") || buildinfo)
                && user_surface_has_banned_word(&source, buildinfo)
            {
                out.push(violation(
                    RuleId::GatewayBan,
                    relative,
                    "prohibited user-facing wording",
                ));
            }
            if !is_test_only_file(relative)
                && !relative.starts_with("crates/tooling/noko-archtest")
                && (relative.starts_with("src") || relative.starts_with("crates"))
            {
                for env_var in find_removed_path_env_vars(&source) {
                    out.push(violation(
                        RuleId::RemovedPathEnvVars,
                        relative,
                        format!("removed path/container env var literal: {env_var}"),
                    ));
                }
            }
            if !is_test_only_file(relative)
                && (relative.starts_with("src/cli") || relative.starts_with("src/commands"))
            {
                for flag in find_removed_cli_path_flags(&source) {
                    out.push(violation(
                        RuleId::RemovedCliPathFlags,
                        relative,
                        format!("removed CLI path override flag: {flag}"),
                    ));
                }
            }
        }
    }
    let plugins = root.join("crates/plugins");
    if plugins.exists() {
        for entry in fs::read_dir(plugins)? {
            let manifest = entry?.path().join("noko-plugin.toml");
            if manifest.is_file() {
                let metadata: toml::Value = fs::read_to_string(&manifest)?.parse()?;
                if description_has_banned_word(&metadata) {
                    out.push(violation(
                        RuleId::GatewayBan,
                        manifest.strip_prefix(root)?,
                        "prohibited plugin description wording",
                    ));
                }
            }
        }
    }
    let units = root.join("packaging/homebrew/units.toml");
    if units.exists() {
        let metadata: toml::Value = fs::read_to_string(&units)?.parse()?;
        if description_has_banned_word(&metadata) {
            out.push(violation(
                RuleId::GatewayBan,
                units,
                "prohibited packaging wording",
            ));
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn removed_path_env_vars_flags_production_and_skips_prefix_and_tests() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(root.join("crates/services/noko-sandbox/src")).unwrap();

        fs::write(
            root.join("src/bad_env.rs"),
            r#"pub fn f(env: &std::collections::BTreeMap<String, String>) -> Option<&String> { env.get("NOKO_GIT_EXECUTABLE") }"#,
        )
        .unwrap();
        fs::write(
            root.join("crates/services/noko-sandbox/src/policy.rs"),
            r#"pub const DENY_PREFIX: &str = "NOKO_DEFAULT_CONTAINER_";"#,
        )
        .unwrap();
        fs::write(
            root.join("src/ok_test_only.rs"),
            "pub fn ok() {}\n#[cfg(test)]\nmod tests {\n    const X: &str = \"NOKO_WEB_AUTH_ROOT\";\n}\n",
        )
        .unwrap();

        let violations = check_files(root, &ArchConfig::default()).unwrap();
        let env_violations: Vec<_> = violations
            .iter()
            .filter(|v| v.rule == RuleId::RemovedPathEnvVars)
            .collect();
        assert_eq!(env_violations.len(), 1, "violations: {env_violations:?}");
        assert_eq!(env_violations[0].path, Path::new("src/bad_env.rs"));
    }

    #[test]
    fn removed_cli_path_flags_flags_option_parsing_and_skips_tests_and_help() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        fs::create_dir_all(root.join("src/commands")).unwrap();
        fs::create_dir_all(root.join("src/cli")).unwrap();

        fs::write(
            root.join("src/commands/bad_flag.rs"),
            r#"pub fn parse(flag: &str) -> bool { match flag { "--session-store" => true, _ => false } }"#,
        )
        .unwrap();
        fs::write(
            root.join("src/commands/ok_tests.rs"),
            "pub fn parse(_flag: &str) -> bool { false }\n#[cfg(test)]\nmod tests {\n    const FLAG: &str = \"--session-store\";\n    fn check(f: &str) -> bool { f == \"--session-store\" }\n}\n",
        )
        .unwrap();
        fs::write(
            root.join("src/cli/help.rs"),
            r#"pub const HELP: &str = "Configure [paths].database instead of --session-store";"#,
        )
        .unwrap();

        let violations = check_files(root, &ArchConfig::default()).unwrap();
        let flag_violations: Vec<_> = violations
            .iter()
            .filter(|v| v.rule == RuleId::RemovedCliPathFlags)
            .collect();
        assert_eq!(flag_violations.len(), 1, "violations: {flag_violations:?}");
        assert_eq!(
            flag_violations[0].path,
            Path::new("src/commands/bad_flag.rs")
        );
    }
}
