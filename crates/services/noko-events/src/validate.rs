//! Validation before sources are started.
use crate::{EventConfig, EventEnvelope, EventSourceSpec};
use std::collections::HashSet;
pub const MAX_ENVELOPE_BYTES: usize = 1024 * 1024;
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Diagnostic {
    pub message: String,
}
#[derive(Debug, Clone)]
pub struct ValidatedConfig(pub EventConfig);
fn refs(value: &serde_json::Value, errors: &mut Vec<Diagnostic>) {
    match value {
        serde_json::Value::String(s) => {
            let mut rest = s.as_str();
            while let Some(start) = rest.find("{{") {
                rest = &rest[start + 2..];
                let Some(end) = rest.find("}}") else {
                    errors.push(Diagnostic {
                        message: "unclosed template reference".into(),
                    });
                    break;
                };
                let key = rest[..end].trim();
                if !matches!(
                    key,
                    "event.id" | "event.source_id" | "event.occurred_at" | "event.payload"
                ) && !key.starts_with("event.payload.")
                    && !key.starts_with("source.")
                    && !key.starts_with("binding.")
                {
                    errors.push(Diagnostic {
                        message: format!("unresolved template reference: {key}"),
                    });
                }
                rest = &rest[end + 2..];
            }
        }
        serde_json::Value::Array(a) => {
            for v in a {
                refs(v, errors);
            }
        }
        serde_json::Value::Object(o) => {
            for v in o.values() {
                refs(v, errors);
            }
        }
        _ => {}
    }
}
pub fn validate(config: EventConfig) -> Result<ValidatedConfig, Vec<Diagnostic>> {
    let mut errors = Vec::new();
    if config
        .event_root
        .as_ref()
        .is_some_and(|root| !root.is_absolute())
    {
        errors.push(Diagnostic {
            message: "event root must be absolute".into(),
        });
    }
    let mut ids = HashSet::new();
    for source in &config.sources {
        if !ids.insert(source.id()) {
            errors.push(Diagnostic {
                message: format!("duplicate source id: {}", source.id()),
            });
        }
        if source.non_cron_overlap_policy().is_some() {
            errors.push(Diagnostic {
                message: "overlapPolicy is only valid for cron sources".into(),
            });
        }
        if matches!(
            source,
            EventSourceSpec::ChatSdk { .. } | EventSourceSpec::Custom { .. }
        ) {
            errors.push(Diagnostic {
                message: "unsupported source kind".into(),
            });
        }
        if let EventSourceSpec::Webhooky {
            fetch_uuid,
            plugin,
            hook,
            env,
            ..
        } = source
        {
            let uuid_valid = !fetch_uuid.is_empty()
                && fetch_uuid.len() <= 64
                && fetch_uuid
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-');
            let slug_valid = |s: &str| {
                !s.is_empty()
                    && s.len() <= 64
                    && s.bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
                    && !s.starts_with('-')
                    && !s.ends_with('-')
            };
            let mut names = HashSet::new();
            let env_valid = env.as_ref().is_none_or(|env| {
                env.len() <= 32 && env.iter().all(|name| valid_env(name) && names.insert(name))
            });
            if !uuid_valid
                || plugin.as_deref().is_some_and(|s| !slug_valid(s))
                || hook.as_deref().is_some_and(|s| !slug_valid(s))
                || !env_valid
            {
                errors.push(Diagnostic {
                    message: "invalid webhooky source configuration".into(),
                });
            }
        }
        if let EventSourceSpec::Cron { schedule, .. } = source
            && noko_cron::Schedule::parse(schedule).is_err()
        {
            errors.push(Diagnostic {
                message: "invalid cron schedule".into(),
            });
        }
    }
    let mut rules = HashSet::new();
    for rule in &config.rules {
        if !rules.insert(&rule.id) {
            errors.push(Diagnostic {
                message: format!("duplicate rule id: {}", rule.id),
            });
        }
        if !ids.contains(rule.source.as_str()) {
            errors.push(Diagnostic {
                message: format!("unknown source: {}", rule.source),
            });
        }
        refs(&rule.input_template, &mut errors);
    }
    for name in &config.env_names {
        if name.is_empty()
            || !name
                .bytes()
                .enumerate()
                .all(|(i, b)| b.is_ascii_uppercase() || b == b'_' || (i > 0 && b.is_ascii_digit()))
        {
            errors.push(Diagnostic {
                message: format!("invalid environment name: {name}"),
            });
        }
    }
    if errors.is_empty() {
        Ok(ValidatedConfig(config))
    } else {
        Err(errors)
    }
}
pub fn validate_envelope(envelope: &EventEnvelope) -> Result<(), Diagnostic> {
    match serde_json::to_vec(envelope) {
        Ok(v) if v.len() <= MAX_ENVELOPE_BYTES => Ok(()),
        _ => Err(Diagnostic {
            message: "envelope exceeds 1 MiB".into(),
        }),
    }
}

fn valid_env(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .enumerate()
            .all(|(i, b)| b.is_ascii_uppercase() || b == b'_' || (i > 0 && b.is_ascii_digit()))
}

#[cfg(test)]
mod webhooky_tests {
    use super::*;
    #[test]
    fn fetch_uuid_is_required_and_validated() {
        assert!(
            serde_json::from_value::<EventSourceSpec>(
                serde_json::json!({"kind":"webhooky","id":"source"})
            )
            .is_err()
        );
        let source = serde_json::from_value::<EventSourceSpec>(
            serde_json::json!({"kind":"webhooky","id":"source","fetchUuid":"bad!"}),
        )
        .unwrap();
        let mut config: EventConfig =
            serde_json::from_value(serde_json::json!({"sources":[],"rules":[]})).unwrap();
        config.sources.push(source);
        assert!(validate(config).is_err());
    }
}
