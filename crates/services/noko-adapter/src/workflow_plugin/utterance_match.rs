use std::{collections::HashSet, sync::OnceLock};

use icu_normalizer::ComposingNormalizer;
use noko_regexpx::{RegexOptions, RegexProgramLimits, Regexpx};
use noko_session::{
    AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    outputschema::grapheme::cluster_indices,
};
use regex::{Regex, RegexBuilder};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

fn invalid() -> AdapterError {
    AdapterError("invalid utterance-match input or configuration".into())
}

fn ensure_active(cancel: &CancellationToken) -> Result<(), AdapterError> {
    if cancel.is_cancelled() {
        return Err(invalid());
    }
    Ok(())
}

fn fold_kana(c: char) -> char {
    let n = c as u32;
    if (0x30a1..=0x30f6).contains(&n) || (0x30fd..=0x30fe).contains(&n) {
        char::from_u32(n - 0x60).unwrap_or(c)
    } else {
        c
    }
}

// Foundation's whitespace-and-newline set also includes zero-width space.
fn whitespace(scalar: char) -> bool {
    scalar.is_whitespace() || scalar == '\u{200b}'
}

fn punctuation(scalar: char) -> bool {
    static PUNCTUATION: OnceLock<Regex> = OnceLock::new();
    PUNCTUATION
        .get_or_init(|| Regex::new(r"^\p{P}$").expect("constant punctuation property"))
        .is_match(scalar.encode_utf8(&mut [0; 4]))
}

fn normalize_clusters(text: &str, mut boundary: impl FnMut(usize, usize)) -> String {
    static CONTROL: OnceLock<Regex> = OnceLock::new();
    let control = CONTROL
        .get_or_init(|| Regex::new(r"^[\p{Cc}\p{Cf}]$").expect("constant control properties"));
    let normalizer = ComposingNormalizer::new_nfkc();
    let mut normalized = String::new();
    for (start, cluster) in cluster_indices(text) {
        normalized.extend(
            normalizer
                .normalize(cluster)
                .chars()
                .map(fold_kana)
                .flat_map(char::to_lowercase)
                .filter(|&scalar| {
                    !whitespace(scalar)
                        && !punctuation(scalar)
                        && !control.is_match(scalar.encode_utf8(&mut [0; 4]))
                }),
        );
        boundary(start + cluster.len(), normalized.len());
    }
    normalized
}

fn within_character_limit(text: &str) -> bool {
    cluster_indices(text).take(257).count() <= 256
}

fn normalize_pattern(pattern: &str) -> String {
    let stripped: String = pattern
        .chars()
        .filter(|c| !"、。・！？，．「」".contains(*c))
        .collect();
    ComposingNormalizer::new_nfkc()
        .normalize(&stripped)
        .chars()
        .map(fold_kana)
        .filter(|&c| !whitespace(c))
        .collect()
}

struct Intent {
    id: String,
    matched: bool,
}

fn validate_pattern(
    pattern: &str,
    command: Option<&str>,
    cancel: &CancellationToken,
) -> Result<bool, AdapterError> {
    const MAX_PATTERN_BYTES: usize = 8192;
    const LINEAR_PROGRAM_BYTES: usize = 1_000_000;
    const ADVANCED_LIMITS: RegexProgramLimits = RegexProgramLimits {
        vm_instructions: 512,
        repetition_work: 1024,
        delegate_bytes: 128 * 1024,
        delegate_dfa_bytes: 128 * 1024,
    };

    ensure_active(cancel)?;
    if pattern.is_empty() || pattern.len() > MAX_PATTERN_BYTES || !within_character_limit(pattern) {
        return Err(invalid());
    }
    let pattern = normalize_pattern(pattern);
    if pattern.len() > MAX_PATTERN_BYTES {
        return Err(invalid());
    }
    let compiled = RegexBuilder::new(&pattern)
        .case_insensitive(true)
        .size_limit(LINEAR_PROGRAM_BYTES)
        .dfa_size_limit(LINEAR_PROGRAM_BYTES)
        .build();
    ensure_active(cancel)?;
    match compiled {
        Ok(compiled) => Ok(command.is_some_and(|text| compiled.is_match(text))),
        Err(regex::Error::Syntax(_)) => {
            let options = RegexOptions {
                case_insensitive: true,
                backtrack_limit: 100_000,
                ..RegexOptions::default()
            };
            let compiled = Regexpx::compile_bounded(&pattern, options, ADVANCED_LIMITS)
                .map_err(|_| invalid())?;
            ensure_active(cancel)?;
            command.map_or(Ok(false), |text| {
                compiled.is_match(text).map_err(|_| invalid())
            })
        }
        Err(_) => Err(invalid()),
    }
}

fn parse_intents(
    options: &Map<String, Value>,
    command: Option<&str>,
    cancel: &CancellationToken,
) -> Result<Vec<Intent>, AdapterError> {
    let Some(value) = options.get("intents") else {
        return Ok(Vec::new());
    };
    let entries = value
        .as_array()
        .filter(|a| a.len() <= 64)
        .ok_or_else(invalid)?;
    let mut seen = HashSet::new();
    let mut intents = Vec::new();
    for entry in entries {
        let obj = entry
            .as_object()
            .filter(|o| o.keys().all(|k| ["id", "patterns"].contains(&k.as_str())))
            .ok_or_else(invalid)?;
        let id = obj
            .get("id")
            .and_then(Value::as_str)
            .filter(|s| {
                !s.is_empty()
                    && s.len() <= 64
                    && s.bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
            })
            .ok_or_else(invalid)?;
        if !seen.insert(id) {
            return Err(invalid());
        }
        let patterns = obj
            .get("patterns")
            .and_then(Value::as_array)
            .filter(|p| (1..=16).contains(&p.len()))
            .ok_or_else(invalid)?;
        let mut matched = false;
        for pattern in patterns {
            // Compile every pattern even when its intent already matched or no wake was heard.
            // Keep at most one compiled pattern so a full intent table has bounded peak usage.
            let applicable_command = if matched { None } else { command };
            matched |= validate_pattern(
                pattern.as_str().ok_or_else(invalid)?,
                applicable_command,
                cancel,
            )?;
        }
        intents.push(Intent {
            id: id.to_owned(),
            matched,
        });
    }
    Ok(intents)
}

pub(super) fn execute(
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    if request.cancel.is_cancelled() || authored.version.is_some_and(|v| v != "1") {
        return Err(invalid());
    }
    let config = super::data::render_config(
        "noko/utterance-match",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    if !config
        .keys()
        .all(|k| ["options", "context"].contains(&k.as_str()))
    {
        return Err(invalid());
    }
    let options = config
        .get("options")
        .and_then(Value::as_object)
        .ok_or_else(invalid)?;
    if !options
        .keys()
        .all(|k| ["text", "wakePhrases", "requireWakePhrase", "intents"].contains(&k.as_str()))
    {
        return Err(invalid());
    }
    let text = match options.get("text") {
        Some(Value::Null) => "",
        Some(Value::String(s)) if s.len() <= 8192 => s,
        _ => return Err(invalid()),
    };
    let required = match options.get("requireWakePhrase") {
        None => true,
        Some(Value::Bool(b)) => *b,
        _ => return Err(invalid()),
    };
    let mut phrases = Vec::new();
    if let Some(raw) = options.get("wakePhrases") {
        for item in raw
            .as_array()
            .filter(|a| a.len() <= 16)
            .ok_or_else(invalid)?
        {
            let phrase = item
                .as_str()
                .filter(|s| within_character_limit(s))
                .ok_or_else(invalid)?;
            let normalized = normalize_clusters(phrase, |_, _| {});
            if normalized.is_empty() {
                return Err(invalid());
            }
            phrases.push((phrase, normalized));
        }
    }
    if required && phrases.is_empty() {
        return Err(invalid());
    }
    let mut boundaries = Vec::new();
    let normal = normalize_clusters(text, |original_end, normalized_end| {
        boundaries.push((original_end, normalized_end));
    });
    let wake = phrases
        .iter()
        .filter(|(_, phrase)| normal.starts_with(phrase))
        .fold(None::<&(&str, String)>, |best, phrase| match best {
            Some(previous) if previous.1.len() >= phrase.1.len() => Some(previous),
            _ => Some(phrase),
        });
    let wake_length = wake.map_or(0, |(_, phrase)| phrase.len());
    let proceeds = wake.is_some() || !required;
    let normalized_command = if proceeds { &normal[wake_length..] } else { "" };
    let intents = parse_intents(
        options,
        proceeds.then_some(normalized_command),
        &request.cancel,
    )?;
    ensure_active(&request.cancel)?;
    let command = if proceeds {
        // Wake candidates are prefixes of the same normalized string, so their
        // UTF-8 byte order agrees with their scalar-count order. A match that
        // ends inside a normalized expansion still consumes the source cluster.
        let start = if wake_length == 0 {
            0
        } else {
            let index = boundaries.partition_point(|&(_, end)| end < wake_length);
            boundaries[index].0
        };
        text[start..].trim_matches(|c: char| whitespace(c) || punctuation(c))
    } else {
        ""
    };
    let matched: Vec<&str> = intents
        .iter()
        .filter(|intent| intent.matched)
        .map(|intent| intent.id.as_str())
        .collect();
    let mut when = Map::new();
    when.insert("always".into(), json!(true));
    when.insert("wake".into(), json!(wake.is_some()));
    when.insert("no_wake".into(), json!(wake.is_none()));
    when.insert("intent".into(), json!(!matched.is_empty()));
    when.insert("freeform".into(), json!(proceeds && matched.is_empty()));
    for intent in &intents {
        when.insert(format!("intent_{}", intent.id), json!(intent.matched));
    }
    let mut payload = Map::new();
    payload.insert("utterance".into(), json!({"wake": wake.is_some(), "wakePhrase": wake.map(|(p, _)| p), "command": command, "normalizedCommand": normalized_command, "intent": matched.first(), "intents": matched, "normalized": normal, "text": text}));
    if let Some(context) = config.get("context") {
        payload.insert("context".into(), context.clone());
    }
    Ok(NodeOutcome {
        output: json!({"when": when, "payload": payload}),
    })
}
