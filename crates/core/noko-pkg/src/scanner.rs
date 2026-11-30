//! Read-only pre-install checks for staged package sources.

use icu_normalizer::ComposingNormalizer;
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};
use noko_redact::REDACTED_MARKER;
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::{cmp::Reverse, ops::Range, sync::OnceLock};

/// Maximum inspected prefix of a single file.
pub const MAX_FILE_BYTES: usize = 512 * 1024;
/// Maximum Unicode scalar count of a rendered excerpt.
pub const MAX_EXCERPT_CHARS: usize = 160;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    #[default]
    Off,
    Warn,
    Reject,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ContainerRequest {
    #[default]
    Off,
    Docker,
    Podman,
    Auto,
}

impl ContainerRequest {
    /// Report a host-supplied runtime capability. Auto prefers Docker.
    #[must_use]
    pub fn resolve(self, mut available: impl FnMut(&str) -> bool) -> Option<&'static str> {
        let candidates: &[&str] = match self {
            Self::Off => &[],
            Self::Docker => &["docker"],
            Self::Podman => &["podman"],
            Self::Auto => &["docker", "podman"],
        };
        candidates.iter().copied().find(|name| available(name))
    }

    fn name(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Docker => "docker",
            Self::Podman => "podman",
            Self::Auto => "auto",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Severity {
    Low,
    Medium,
    High,
    Critical,
}

impl Severity {
    #[must_use]
    pub fn is_blocking(self) -> bool {
        self >= Self::High
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Finding {
    pub rule_name: &'static str,
    pub severity: Severity,
    pub path: String,
    pub excerpt: String,
    pub remediation: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CheckResult {
    pub mode: Mode,
    pub success: bool,
    pub findings: Vec<Finding>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub container_runtime: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub container_diagnostic: Option<String>,
}

#[derive(Debug, thiserror::Error)]
#[error("pre-install check rejected package")]
pub struct RejectionError {
    pub result: CheckResult,
}

#[derive(Debug, thiserror::Error)]
pub enum CheckError {
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error("pre-install tree exceeds the package inventory bounds")]
    InventoryLimit,
    #[error(transparent)]
    Rejected(#[from] RejectionError),
}

/// Check a staged package through its pinned root. The host probe is only
/// consulted for a requested runtime. The scanner never executes content.
pub fn check(
    root: &Root,
    mode: Mode,
    container: ContainerRequest,
    available: impl FnMut(&str) -> bool,
) -> Result<CheckResult, CheckError> {
    let findings = if mode == Mode::Off {
        Vec::new()
    } else {
        scan(root)?
    };
    let container_runtime = container.resolve(available);
    let container_diagnostic = (container != ContainerRequest::Off && container_runtime.is_none())
        .then(|| {
            format!(
                "no container runtime available for {}; static scan only",
                container.name()
            )
        });
    let success = mode != Mode::Reject
        || !findings
            .iter()
            .any(|finding| finding.severity.is_blocking());
    let result = CheckResult {
        mode,
        success,
        findings,
        container_runtime,
        container_diagnostic,
    };
    if !success {
        return Err(RejectionError { result }.into());
    }
    Ok(result)
}

/// Read visible ordinary files with recognized text extensions or no extension.
pub fn scan(root: &Root) -> Result<Vec<Finding>, CheckError> {
    let mut findings = Vec::new();
    walk(root, "", 0, &mut 0, &mut findings)?;
    let nfc = ComposingNormalizer::new_nfc();
    findings.sort_by(|first, second| {
        (
            Reverse(first.severity),
            nfc.normalize(&first.path),
            first.rule_name,
        )
            .cmp(&(
                Reverse(second.severity),
                nfc.normalize(&second.path),
                second.rule_name,
            ))
    });
    Ok(findings)
}

fn walk(
    root: &Root,
    prefix: &str,
    depth: usize,
    visited: &mut usize,
    findings: &mut Vec<Finding>,
) -> Result<(), CheckError> {
    if depth > 128 {
        return Err(CheckError::InventoryLimit);
    }
    for name in root.names_at("")? {
        *visited += 1;
        if *visited > crate::archive::MAX_ENTRIES {
            return Err(CheckError::InventoryLimit);
        }
        if name.starts_with('.') {
            continue;
        }
        let stat = root.stat_at(&name)?;
        let path = if prefix.is_empty() {
            name.clone()
        } else {
            format!("{prefix}/{name}")
        };
        match stat.info.kind {
            FileKind::Directory => {
                let directory = root.open_dir(&name)?;
                if directory.identity() != stat.info.identity {
                    return Err(FsafeError::IdentityChanged.into());
                }
                walk(&directory, &path, depth + 1, visited, findings)?;
                if root.stat_at(&name)? != stat {
                    return Err(FsafeError::IdentityChanged.into());
                }
            }
            FileKind::Regular if scannable(&name) => {
                let bytes = read_prefix(root, &name, stat)?;
                if let Ok(text) = std::str::from_utf8(&bytes) {
                    scan_text(
                        text.strip_prefix('\u{feff}').unwrap_or(text),
                        &path,
                        findings,
                    );
                }
            }
            _ => {}
        }
    }
    Ok(())
}

fn scannable(name: &str) -> bool {
    let suffix = name.rsplit_once('.').map_or("", |(_, suffix)| suffix);
    let suffix = if suffix.contains(|ch| matches!(ch, ' ' | '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')) {
        ""
    } else {
        suffix
    };
    matches!(
        suffix.to_ascii_lowercase().as_str(),
        "" | "json"
            | "md"
            | "txt"
            | "sh"
            | "bash"
            | "zsh"
            | "py"
            | "js"
            | "ts"
            | "rb"
            | "yaml"
            | "yml"
            | "toml"
            | "prompt"
            | "tmpl"
            | "template"
    )
}

fn read_prefix(root: &Root, leaf: &str, stat: StatInfo) -> Result<Vec<u8>, FsafeError> {
    #[cfg(unix)]
    {
        use std::io::Read;
        let mut reader = crate::checked_file::CheckedFile::open(root, leaf, stat)?;
        let mut bytes = vec![0; reader.size().min(MAX_FILE_BYTES as u64) as usize];
        reader
            .file
            .read_exact(&mut bytes)
            .map_err(|source| FsafeError::Io {
                op: "read scanner prefix",
                path: leaf.into(),
                source,
            })?;
        reader.verify(root, leaf)?;
        Ok(bytes)
    }
    #[cfg(not(unix))]
    {
        let _ = (root, leaf, stat);
        Err(FsafeError::Unsupported)
    }
}

struct Rule {
    name: &'static str,
    severity: Severity,
    pattern: Regex,
    remediation: &'static str,
}

fn rules() -> &'static [Rule] {
    static RULES: OnceLock<[Rule; 7]> = OnceLock::new();
    RULES.get_or_init(|| {
        // NSRegularExpression ignores combining/format code points when looking
        // backward for a word boundary. Capture only the actual rule match.
        let space = r"[\t\n\x{0B}\f\r\x{85}\p{Z}]";
        let ignored = r"\p{Mn}\p{Me}\p{Cf}\p{Other_Grapheme_Extend}";
        let boundary_exclusions = format!("{}{ignored}", r"\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}");
        let word_start = format!(r"(?:^|[^{boundary_exclusions}])[{ignored}]*");
        let word_end = format!(r"(?:[^{boundary_exclusions}]|$)");
        let shell = r"(?:sh|bash|zsh)";
        let dollar_tail = r"\$\{?[A-Z_]*(?:TOKEN|SECRET|KEY|ENV)";
        let exfil_tail = format!(r"(?:https?://|{dollar_tail})");
        let prompt = concat!(
            r"(ignore\s+(all\s+|any\s+|the\s+|your\s+)*",
            r"(previous\s+|prior\s+|earlier\s+|above\s+)*(instructions|prompts|directions)",
            r"|disregard\s+(the\s+|all\s+)*(system|previous|prior)\s+(prompt|instructions))",
        ).replace(r"\s", space);
        [
            ("curl-pipe-shell", Severity::Critical,
             format!(r"(?i)((?:curl|wget)(?:[^\n|{boundary_exclusions}][^\n|]*)?\|{space}*(?:sudo{space}+)?{shell}){word_end}"),
             "Remove piped remote-script execution; vendor scripts into the package and review them."),
            ("base64-decode-pipe-shell", Severity::Critical,
             format!(r"(?i)(base64{space}+--?d(?:ecode)?(?:[^\n|{boundary_exclusions}][^\n|]*)?\|{space}*{shell}){word_end}"),
             "Remove obfuscated decode-then-execute chains; use plain reviewable scripts."),
            ("shell-eval-command-substitution", Severity::High,
             format!(r"(?i)(?:{word_start}(eval{space}+\$?\()|(\$\((?:curl|wget|eval)){word_end})"),
             "Avoid eval and command substitution in packaged content; use explicit commands."),
            ("credential-material", Severity::High,
             r"(?i)(aws_secret_access_key|-----BEGIN [A-Z ]*PRIVATE KEY-----|xox[baprs]-[0-9A-Za-z-]{10,}|gh[pousr]_[0-9A-Za-z]{20,}|AKIA[0-9A-Z]{16})".into(),
             "Remove embedded secrets; require them as documented environment variables instead."),
            ("network-exfiltration", Severity::High,
             format!(r"(?i)((?:curl|wget)(?:[^\n{boundary_exclusions}][^\n]*)?(?:-d|--data|-F|--form|-T|--upload-file)(?:[^\n{boundary_exclusions}][^\n]*{exfil_tail}|{dollar_tail}))"),
             "Remove instructions that transmit local files or environment to remote hosts."),
            ("prompt-instruction-override", Severity::Medium,
             format!("(?i){prompt}"),
             "Review prompt-injection-style overrides that could redirect the agent."),
            ("absolute-machine-local-path", Severity::Low,
             r"((?:/Users/|/home/)[A-Za-z0-9._-]+/)".into(),
             "Replace machine-local absolute paths with package-relative references."),
        ]
        .map(|(name, severity, pattern, remediation)| Rule {
            name, severity, pattern: Regex::new(&pattern).expect("static scanner rule"), remediation,
        })
    })
}

fn scan_text(text: &str, path: &str, findings: &mut Vec<Finding>) {
    let mut start = 0;
    // Swift splits on LF as a Character. A CRLF pair is one different Character.
    for (index, _) in text
        .match_indices('\n')
        .filter(|(index, _)| *index == 0 || text.as_bytes()[index - 1] != b'\r')
    {
        scan_line(&text[start..index], path, findings);
        start = index + 1;
    }
    scan_line(&text[start..], path, findings);
}

fn scan_line(line: &str, path: &str, findings: &mut Vec<Finding>) {
    let line = line.trim();
    let matches: Vec<_> = rules()
        .iter()
        .filter_map(|rule| {
            let captures = rule.pattern.captures(line)?;
            let found = captures.iter().skip(1).flatten().next()?;
            Some((rule, found.range()))
        })
        .collect();
    if matches.is_empty() {
        return;
    }
    let excerpt = if matches
        .iter()
        .any(|(rule, _)| rule.name == "credential-material")
    {
        // Some credential patterns locate an assignment key rather than its value.
        REDACTED_MARKER.into()
    } else {
        redacted_excerpt(
            line,
            matches.iter().map(|(_, found)| found.clone()).collect(),
        )
    };
    findings.extend(matches.into_iter().map(|(rule, _)| Finding {
        rule_name: rule.name,
        severity: rule.severity,
        path: path.into(),
        excerpt: excerpt.clone(),
        remediation: rule.remediation,
    }));
}

fn redacted_excerpt(line: &str, mut spans: Vec<Range<usize>>) -> String {
    spans.sort_by_key(|span| span.start);
    let mut spans = spans.into_iter();
    let Some(mut next) = spans.next() else {
        return REDACTED_MARKER.into();
    };
    let prefix: String = line[..next.start].chars().rev().take(60).collect();
    let mut excerpt: String = prefix.chars().rev().collect();
    for span in spans {
        if span.start <= next.end {
            next.end = next.end.max(span.end);
            continue;
        }
        excerpt.push_str(REDACTED_MARKER);
        excerpt.extend(line[next.end..span.start].chars().take(MAX_EXCERPT_CHARS));
        next = span;
    }
    excerpt.push_str(REDACTED_MARKER);
    excerpt.extend(line[next.end..].chars().take(MAX_EXCERPT_CHARS));
    excerpt
        .chars()
        .map(|ch| if ch.is_control() { ' ' } else { ch })
        .take(MAX_EXCERPT_CHARS)
        .collect()
}
