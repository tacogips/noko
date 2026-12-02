use std::fs;
use std::path::{Path, PathBuf};

const PRINCIPAL: &str = "crates/services/noko-graphql/src/execution/principal.rs";
const OWNER: &str = "crates/services/noko-adapter/src/workflow_plugin/owner.rs";

// Count braces only in Rust code, excluding quoted strings and comments.
fn code_brace_delta(
    line: &str,
    block_depth: &mut usize,
    string: &mut bool,
    raw: &mut Option<usize>,
) -> i32 {
    let bytes = line.as_bytes();
    let mut i = 0;
    let mut delta = 0;
    while i < bytes.len() {
        if *block_depth > 0 {
            if bytes[i..].starts_with(b"/*") {
                *block_depth += 1;
                i += 2;
            } else if bytes[i..].starts_with(b"*/") {
                *block_depth -= 1;
                i += 2;
            } else {
                i += 1;
            }
        } else if let Some(hashes) = *raw {
            if bytes[i] == b'"'
                && bytes
                    .get(i + 1..i + 1 + hashes)
                    .is_some_and(|tail| tail.iter().all(|b| *b == b'#'))
            {
                *raw = None;
                i += 1 + hashes;
            } else {
                i += 1;
            }
        } else if *string {
            if bytes[i] == b'\\' {
                i = (i + 2).min(bytes.len());
            } else if bytes[i] == b'"' {
                *string = false;
                i += 1;
            } else {
                i += 1;
            }
        } else if bytes[i..].starts_with(b"//") {
            break;
        } else if bytes[i..].starts_with(b"/*") {
            *block_depth = 1;
            i += 2;
        } else if bytes[i] == b'r' {
            let mut end = i + 1;
            while bytes.get(end) == Some(&b'#') {
                end += 1;
            }
            if bytes.get(end) == Some(&b'"') {
                *raw = Some(end - i - 1);
                i = end + 1;
            } else {
                i += 1;
            }
        } else if bytes[i] == b'"' {
            *string = true;
            i += 1;
        } else {
            if bytes[i] == b'{' {
                delta += 1;
            } else if bytes[i] == b'}' {
                delta -= 1;
            }
            i += 1;
        }
    }
    delta
}

fn rust_violations(path: &str, source: &str) -> Vec<String> {
    rust_violations_in_context(path, source, false)
}

fn rust_violations_in_context(path: &str, source: &str, test_ancestry: bool) -> Vec<String> {
    let mut errors = Vec::new();
    let mint = [
        concat!("MintKey::", "__new"),
        concat!("AuthenticatedOwner::", "__mint"),
    ];
    let local = concat!("local_host_", "owner(");
    let literal = concat!("ExecutionPrincipal ", "{");
    let test_helpers = [
        concat!("AuthenticatedOwner::", "for_test"),
        concat!("ExecutionPrincipal::", "for_test"),
    ];
    let is_source = path.starts_with("src/") || path.contains("/src/");
    let name = path.rsplit('/').next().unwrap_or(path);
    let test_path = name == "tests.rs" || name.ends_with("_tests.rs");
    let mut test_module = false;
    let mut depth: i32 = 0;
    let mut awaiting_module = false;
    let mut block_depth = 0;
    let mut string = false;
    let mut raw = None;
    for (index, line) in source.lines().enumerate() {
        if line.trim() == "#[cfg(test)]" {
            awaiting_module = true;
        } else if awaiting_module && line.contains("mod ") && line.contains('{') {
            test_module = true;
            awaiting_module = false;
        } else if awaiting_module && !line.trim().starts_with('#') && !line.trim().is_empty() {
            awaiting_module = false;
        }
        if path != PRINCIPAL && path != OWNER && mint.iter().any(|pattern| line.contains(pattern)) {
            errors.push(format!("{path}:{}: unauthorized mint", index + 1));
        }
        if path != PRINCIPAL && !path.starts_with("src/composition/") && line.contains(local) {
            errors.push(format!("{path}:{}: unauthorized local owner", index + 1));
        }
        if path != PRINCIPAL
            && line.contains(literal)
            && !line.contains(concat!("-> ExecutionPrincipal ", "{"))
            && !line.contains(concat!("impl ExecutionPrincipal ", "{"))
        {
            errors.push(format!("{path}:{}: principal literal", index + 1));
        }
        if is_source
            && !test_path
            && !test_ancestry
            && !test_module
            && test_helpers.iter().any(|pattern| line.contains(pattern))
        {
            errors.push(format!(
                "{path}:{}: test constructor in production source",
                index + 1
            ));
        }
        let delta = code_brace_delta(line, &mut block_depth, &mut string, &mut raw);
        if test_module {
            depth += delta;
            if depth <= 0 {
                test_module = false;
                depth = 0;
            }
        }
    }
    errors
}

fn manifest_violations(path: &str, source: &str) -> Vec<String> {
    let mut errors = Vec::new();
    let mut section = "";
    let mut entry = String::new();
    let mut entry_line = 0;
    for (index, line) in source.lines().enumerate() {
        let line = line.split('#').next().unwrap_or("").trim();
        if entry.is_empty() && line.starts_with('[') && line.ends_with(']') && !line.contains('=') {
            section = line;
            entry.clear();
            continue;
        }
        if (!section.contains("dependencies") && section != "[features]") || line.is_empty() {
            continue;
        }
        if entry.is_empty() {
            entry_line = index + 1;
        }
        entry.push_str(line);
        if entry.matches('{').count() > entry.matches('}').count()
            || entry.matches('[').count() > entry.matches(']').count()
        {
            continue;
        }
        let relevant = ["noko-graphql", "noko-adapter"]
            .iter()
            .any(|name| entry.contains(name) || section.contains(name));
        if relevant && entry.contains("test-support") && !section.contains("dev-dependencies") {
            errors.push(format!(
                "{path}:{entry_line}: test-support outside dev-dependencies"
            ));
        }
        entry.clear();
    }
    errors
}

// Follow actual file-module declarations upward until an explicitly test-only module.
fn test_module_ancestry(path: &Path) -> bool {
    let mut child = path.to_path_buf();
    while let (Some(parent_dir), Some(module)) =
        (child.parent(), child.file_stem().and_then(|s| s.to_str()))
    {
        let parent = parent_dir.with_extension("rs");
        let Ok(source) = fs::read_to_string(&parent) else {
            return false;
        };
        let declaration = format!("mod {module};");
        let mut test_attribute = false;
        let mut found = false;
        for line in source.lines() {
            let line = line.trim();
            if line == "#[cfg(test)]" {
                test_attribute = true;
            } else if line == declaration {
                found = true;
                if test_attribute {
                    return true;
                }
                break;
            } else if !line.starts_with("#[") && !line.is_empty() {
                test_attribute = false;
            }
        }
        if !found {
            return false;
        }
        child = parent;
    }
    false
}

fn visit(root: &Path, directory: &Path, errors: &mut Vec<String>) {
    for entry in fs::read_dir(directory).expect("read workspace directory") {
        let entry = entry.expect("read directory entry");
        let path = entry.path();
        let name = entry.file_name();
        if path.is_dir() {
            if matches!(
                name.to_str(),
                Some("target" | ".git" | ".mise" | "node_modules")
            ) {
                continue;
            }
            visit(root, &path, errors);
        } else if path.extension().is_some_and(|ext| ext == "rs") || name == "Cargo.toml" {
            let relative = path
                .strip_prefix(root)
                .expect("workspace path")
                .to_string_lossy()
                .replace('\\', "/");
            let contents = fs::read_to_string(&path).expect("read workspace source");
            if name == "Cargo.toml" {
                errors.extend(manifest_violations(&relative, &contents));
            } else {
                errors.extend(rust_violations_in_context(
                    &relative,
                    &contents,
                    test_module_ancestry(&path),
                ));
            }
        }
    }
}

#[test]
fn authenticated_owner_guard() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let mut errors = Vec::new();
    visit(&root, &root, &mut errors);
    assert!(
        errors.is_empty(),
        "principal boundary violations:\n{}",
        errors.join("\n")
    );
}

#[test]
fn scanner_rejects_synthetic_violations() {
    let source = concat!(
        "let _ = MintKey::",
        "__new();\n",
        "let _ = ExecutionPrincipal ",
        "{ id };\n",
        "let _ = ExecutionPrincipal::",
        "for_test();\n",
        "local_host_",
        "owner();\n"
    );
    assert_eq!(rust_violations("src/untrusted.rs", source).len(), 4);
    assert_eq!(
        manifest_violations(
            "Cargo.toml",
            "[dependencies]\nnoko-graphql = { features = [\"test-support\"] }\n"
        )
        .len(),
        1
    );
    assert_eq!(
        manifest_violations(
            "Cargo.toml",
            "[dependencies.noko-adapter]\nfeatures = [\n  \"test-support\",\n]\n"
        )
        .len(),
        1
    );
    assert_eq!(
        manifest_violations(
            "Cargo.toml",
            "[features]\nunsafe-feature = [\"noko-graphql/test-support\"]\n"
        )
        .len(),
        1
    );
}

#[test]
fn scanner_accepts_authorized_cases_and_tracks_test_modules() {
    let mint = concat!("AuthenticatedOwner::", "__mint(); MintKey::", "__new();");
    assert!(rust_violations(PRINCIPAL, mint).is_empty());
    assert!(rust_violations(OWNER, mint).is_empty());
    assert!(
        rust_violations(
            "src/composition/execution/owner.rs",
            concat!("local_host_", "owner();")
        )
        .is_empty()
    );
    let test = concat!(
        "#[cfg(test)]\nmod tests {\n",
        "let _ = \"}\"; // }\n",
        "/* } */\n",
        "ExecutionPrincipal::",
        "for_test();\n}\n"
    );
    assert!(rust_violations("src/example.rs", test).is_empty());
    assert!(
        rust_violations(
            "src/example_tests.rs",
            concat!("ExecutionPrincipal::", "for_test();")
        )
        .is_empty()
    );
    assert_eq!(
        rust_violations(
            "src/example_tests/production.rs",
            concat!("ExecutionPrincipal::", "for_test();")
        )
        .len(),
        1
    );
    assert!(
        manifest_violations(
            "Cargo.toml",
            "[dev-dependencies]\nnoko-graphql = { features = [\"test-support\"] }\n"
        )
        .is_empty()
    );
}

#[test]
fn scanner_follows_test_module_ancestry() {
    let root = std::env::temp_dir().join(format!("noko-owner-guard-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(root.join("parent/child")).unwrap();
    fs::write(root.join("parent.rs"), "#[cfg(test)]\nmod child;\n").unwrap();
    fs::write(root.join("parent/child.rs"), "mod nested;\n").unwrap();
    let nested = root.join("parent/child/nested.rs");
    fs::write(&nested, "").unwrap();
    assert!(test_module_ancestry(&nested));
    fs::write(root.join("parent.rs"), "mod child;\n").unwrap();
    assert!(!test_module_ancestry(&nested));
    fs::remove_dir_all(root).unwrap();
}
