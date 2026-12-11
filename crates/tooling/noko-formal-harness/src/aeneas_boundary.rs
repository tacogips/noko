//! Static checks for the opt-in extraction boundary.
use std::{collections::HashSet, fs, path::Path};

use serde::Deserialize;

#[derive(Deserialize)]
struct Manifest {
    kernel: Vec<Kernel>,
}

#[derive(Deserialize)]
struct Kernel {
    item: String,
    source: String,
}

/// Verify every manifest item has a body free of prohibited constructs.
pub fn verify(root: &Path) -> Result<(), String> {
    let manifest_path = root.join("formal/aeneas/kernels.toml");
    let text = fs::read_to_string(&manifest_path)
        .map_err(|e| format!("{}: {e}", manifest_path.display()))?;
    let manifest: Manifest =
        toml::from_str(&text).map_err(|e| format!("invalid kernel manifest: {e}"))?;
    if manifest.kernel.is_empty() {
        return Err("kernel manifest is empty".into());
    }
    let mut seen = HashSet::new();
    for kernel in manifest.kernel {
        if !seen.insert(kernel.item.clone()) {
            return Err(format!("duplicate kernel item: {}", kernel.item));
        }
        let path = Path::new(&kernel.source);
        if path.is_absolute()
            || path
                .components()
                .any(|c| !matches!(c, std::path::Component::Normal(_)))
        {
            return Err(format!("invalid source path: {}", kernel.source));
        }
        validate_path(root, path, &kernel.item)?;
        let source =
            fs::read_to_string(root.join(path)).map_err(|e| format!("{}: {e}", kernel.source))?;
        check_item(&source, &kernel.item)
            .map_err(|e| format!("{} ({}): {e}", kernel.item, kernel.source))?;
    }
    Ok(())
}

fn validate_path(root: &Path, source: &Path, item: &str) -> Result<(), String> {
    let parts: Vec<_> = item.split("::").collect();
    if parts.len() < 2 || parts.iter().any(|part| part.is_empty()) {
        return Err(format!("invalid item path: {item}"));
    }
    let src_dir = source
        .ancestors()
        .find(|p| p.file_name().is_some_and(|n| n == "src"))
        .ok_or_else(|| format!("source outside crate src: {}", source.display()))?;
    let crate_dir = src_dir.parent().ok_or("missing crate directory")?;
    let manifest = fs::read_to_string(root.join(crate_dir).join("Cargo.toml"))
        .map_err(|e| format!("{}: {e}", crate_dir.display()))?;
    let manifest: toml::Value =
        toml::from_str(&manifest).map_err(|e| format!("invalid crate manifest: {e}"))?;
    let name = manifest
        .get("package")
        .and_then(|p| p.get("name"))
        .and_then(toml::Value::as_str)
        .ok_or("crate manifest missing package name")?
        .replace('-', "_");
    if parts[0] != name {
        return Err(format!("item crate does not match source: {item}"));
    }
    let rel = source.strip_prefix(src_dir).map_err(|e| e.to_string())?;
    let mut modules: Vec<String> = rel
        .iter()
        .map(|c| c.to_string_lossy().into_owned())
        .collect();
    if let Some(last) = modules.last_mut() {
        *last = last.trim_end_matches(".rs").to_owned();
    }
    if matches!(modules.last().map(String::as_str), Some("lib" | "mod")) {
        modules.pop();
    }
    let owner = parts
        .get(parts.len() - 2)
        .is_some_and(|s| s.chars().next().is_some_and(char::is_uppercase));
    let expected = &parts[1..parts.len() - 1 - usize::from(owner)];
    if expected
        .iter()
        .copied()
        .eq(modules.iter().map(String::as_str))
    {
        return Ok(());
    }
    // A root-level function may be explicitly re-exported from its source module.
    if expected.is_empty() && modules.len() == 1 {
        let lib =
            fs::read_to_string(root.join(src_dir).join("lib.rs")).map_err(|e| e.to_string())?;
        let code = noko_archtest::scan::code_only(&lib);
        let ts = tokens(&code);
        let item_name = parts[parts.len() - 1];
        for (i, t) in ts.iter().enumerate() {
            if t.text != "pub" || ts.get(i + 1).is_none_or(|x| x.text != "use") {
                continue;
            }
            let end = (i + 2..ts.len())
                .find(|&j| ts[j].text == ";")
                .unwrap_or(ts.len());
            let declaration = &ts[i + 2..end];
            if declaration.first().is_some_and(|x| x.text == modules[0])
                && declaration.iter().any(|x| x.text == item_name)
            {
                return Ok(());
            }
        }
    }
    Err(format!("item module does not match source: {item}"))
}

#[derive(Clone, Copy)]
struct Token<'a> {
    text: &'a str,
    start: usize,
    end: usize,
}

fn tokens(code: &str) -> Vec<Token<'_>> {
    let bytes = code.as_bytes();
    let mut result = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_whitespace() {
            i += 1;
            continue;
        }
        let start = i;
        if bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_' {
            i += 1;
            while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
            }
        } else if bytes.get(i..i + 2) == Some(b"::") {
            i += 2;
        } else if bytes[i].is_ascii() {
            i += 1;
        } else {
            i += code[i..].chars().next().map_or(1, char::len_utf8);
        }
        result.push(Token {
            text: &code[start..i],
            start,
            end: i,
        });
    }
    result
}

fn close_brace(tokens: &[Token<'_>], open: usize) -> Option<usize> {
    let mut depth = 0usize;
    for (i, token) in tokens.iter().enumerate().skip(open) {
        match token.text {
            "{" => depth += 1,
            "}" => {
                depth = depth.checked_sub(1)?;
                if depth == 0 {
                    return Some(i);
                }
            }
            _ => {}
        }
    }
    None
}

/// Check a named function body in a Rust source string, ignoring comments and strings.
pub fn check_item(source: &str, item: &str) -> Result<(), String> {
    let parts: Vec<_> = item.split("::").collect();
    let name = parts
        .last()
        .filter(|s| !s.is_empty())
        .ok_or("invalid item")?;
    let code = noko_archtest::scan::code_only(source);
    let all = tokens(&code);
    let owner = parts
        .get(parts.len().saturating_sub(2))
        .copied()
        .filter(|s| s.chars().next().is_some_and(char::is_uppercase));
    let mut range = (0, all.len());
    if let Some(owner) = owner {
        let mut matches = Vec::new();
        for (i, token) in all.iter().enumerate() {
            if token.text != "impl" {
                continue;
            }
            let Some(open) = (i + 1..all.len()).find(|&j| matches!(all[j].text, "{" | ";")) else {
                continue;
            };
            if all[open].text == "{"
                && all.get(i + 1).is_some_and(|t| t.text == owner)
                && !all[i + 1..open].iter().any(|t| t.text == "for")
                && let Some(close) = close_brace(&all, open)
            {
                matches.push((open + 1, close));
            }
        }
        if matches.len() != 1 {
            return Err(format!(
                "expected one impl for {owner}, found {}",
                matches.len()
            ));
        }
        range = matches[0];
    }
    let mut depth = 0usize;
    let mut found = Vec::new();
    let mut i = range.0;
    while i < range.1 {
        match all[i].text {
            "{" => depth += 1,
            "}" => depth = depth.checked_sub(1).ok_or("unbalanced braces")?,
            "fn" if depth == 0 && all.get(i + 1).is_some_and(|t| t.text == *name) => {
                let open = (i + 2..range.1)
                    .find(|&j| matches!(all[j].text, "{" | ";"))
                    .ok_or("missing function body")?;
                if all[open].text == "{" {
                    let close = close_brace(&all, open).ok_or("unbalanced function body")?;
                    found.push((open, close));
                    i = close;
                }
            }
            _ => {}
        }
        i += 1;
    }
    if found.len() != 1 {
        return Err(format!("expected one function body, found {}", found.len()));
    }
    let (open, close) = found[0];
    let body = &all[open + 1..close];
    for token in body {
        let t = token.text;
        if matches!(
            t,
            "unsafe" | "async" | "await" | "dyn" | "Cell" | "RefCell" | "Mutex"
        ) || t.starts_with("Atomic")
            || t.starts_with("Tcp")
            || t.starts_with("Udp")
        {
            return Err(format!("forbidden token {t}"));
        }
    }
    for triple in body.windows(3) {
        if triple[0].text == "std"
            && triple[1].text == "::"
            && matches!(triple[2].text, "fs" | "process" | "env")
        {
            return Err(format!(
                "forbidden path {}",
                &code[triple[0].start..triple[2].end]
            ));
        }
    }
    for pair in body.windows(2) {
        if matches!(pair[0].text, "fs" | "process" | "env") && pair[1].text == "::" {
            return Err(format!("forbidden path {}::", pair[0].text));
        }
    }
    Ok(())
}
