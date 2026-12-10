use super::{PolicyAllowlist, files};
use crate::{ArchViolation, RuleId, scan, violation};
use std::{collections::BTreeSet, fs, path::Path};

fn contains_word(text: &str, word: &str) -> bool {
    text.split(|c: char| !(c.is_alphanumeric() || c == '_'))
        .any(|token| token.eq_ignore_ascii_case(word))
}

/// D-P10-RIELA-ALIAS: inside plugin manifests, quoted `riela/<slug>` workflow
/// identifiers are compatibility aliases that existing Riela workflows refer
/// to (D-P11-RIELA-COMPAT), not user-facing wording. They are blanked before
/// the gateway scan; every other occurrence is still a violation.
fn without_riela_aliases(rel: &Path, text: &str) -> String {
    if rel.file_name().and_then(|n| n.to_str()) != Some("noko-plugin.toml") {
        return text.to_owned();
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find("\"riela/") {
        out.push_str(&rest[..start]);
        let tail = &rest[start + 1..];
        let end = tail.find('"').unwrap_or(tail.len());
        let id = &tail[..end];
        let slug_ok = id["riela/".len()..]
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
        if slug_ok && end < tail.len() {
            out.push_str("\"\"");
            rest = &tail[end + 1..];
        } else {
            out.push('"');
            rest = tail;
        }
    }
    out.push_str(rest);
    out
}

pub(super) fn check(root: &Path, allow: &PolicyAllowlist) -> anyhow::Result<Vec<ArchViolation>> {
    let mut selected = BTreeSet::new();
    for dir in [
        "docs",
        "examples",
        "crates/plugins",
        "containers",
        "testdata/contracts",
    ] {
        let mut found = Vec::new();
        files(&root.join(dir), &mut found)?;
        for path in found {
            let rel = path.strip_prefix(root)?;
            let name = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
            let include = match dir {
                "docs" => path.extension().is_some_and(|e| e == "md"),
                "examples" => true,
                "crates/plugins" => name == "noko-plugin.toml",
                "containers" => name == "README.md",
                _ => {
                    name == "cli-help-tree.txt"
                        || (name.starts_with("graphql-") && name.ends_with(".sdl"))
                }
            };
            if include {
                selected.insert(rel.to_path_buf());
            }
        }
    }
    for name in [
        "README.md",
        "CONTRIBUTING.md",
        "packaging/homebrew/units.toml",
    ] {
        if root.join(name).is_file() {
            selected.insert(name.into());
        }
    }
    let user_files = selected.clone();
    for dir in ["src", "bins", "crates"] {
        for file in scan::rust_files(&root.join(dir))? {
            let rel = file.strip_prefix(root)?;
            if rel.starts_with("crates/tooling")
                || rel.components().any(|c| c.as_os_str() == "tests")
            {
                continue;
            }
            selected.insert(rel.to_path_buf());
        }
    }
    let mut matched = vec![false; allow.entries.len()];
    let mut out = Vec::new();
    for rel in selected {
        let text = fs::read_to_string(root.join(&rel))?;
        // Scan full text: strings and comments may contain user-facing or legacy wording.
        let scanned = without_riela_aliases(&rel, &text);
        if user_files.contains(&rel)
            && (contains_word(&scanned, "gateway") || contains_word(&scanned, "gateways"))
        {
            out.push(violation(
                RuleId::CutoverWording,
                &rel,
                "prohibited gateway wording",
            ));
        }
        for word in ["kaiba", "monja"] {
            if contains_word(&text, word) {
                let mut permitted = false;
                for (index, entry) in allow.entries.iter().enumerate() {
                    if entry.path == rel
                        && entry.word.eq_ignore_ascii_case(word)
                        && !entry.reason.trim().is_empty()
                        && !entry.decision.trim().is_empty()
                    {
                        matched[index] = true;
                        permitted = true;
                    }
                }
                if !permitted {
                    out.push(violation(
                        RuleId::LegacyNamespace,
                        &rel,
                        format!("prohibited legacy word: {word}"),
                    ));
                }
            }
        }
    }
    for (index, entry) in allow.entries.iter().enumerate() {
        if !matched[index] {
            out.push(violation(
                RuleId::LegacyNamespace,
                &entry.path,
                format!("stale or invalid allowlist entry: {}", entry.word),
            ));
        }
    }
    Ok(out)
}

#[cfg(test)]
mod riela_alias_tests {
    use super::*;

    #[test]
    fn riela_aliases_in_manifests_are_not_wording() {
        let manifest = Path::new("crates/plugins/gmail/noko-plugin.toml");
        let text = r#"workflow_ids = ["noko/gmail-read", "riela/gmail-gateway-read"]"#;
        assert!(!contains_word(
            &without_riela_aliases(manifest, text),
            "gateway"
        ));
    }

    #[test]
    fn other_gateway_wording_still_flagged() {
        let manifest = Path::new("crates/plugins/gmail/noko-plugin.toml");
        for text in [
            r#"description = "Gmail gateway plugin""#,
            r#"workflow_ids = ["noko/gmail-gateway-read"]"#,
            r#"workflow_ids = ["riela/Gmail Gateway"]"#,
        ] {
            assert!(
                contains_word(&without_riela_aliases(manifest, text), "gateway"),
                "{text}"
            );
        }
        let doc = Path::new("docs/commands/noko.md");
        assert!(contains_word(
            &without_riela_aliases(doc, "\"riela/x-gateway\""),
            "gateway"
        ));
    }
}
