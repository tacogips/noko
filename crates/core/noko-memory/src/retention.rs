//! Pure retention policies and deletion candidate planning.
use chrono::{DateTime, Duration, Utc};
use std::collections::BTreeSet;
use std::path::PathBuf;

/// The kind observed when a candidate was planned.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum EntryKind {
    File,
    Directory,
}

/// Identity and age of an entry relative to the pinned root.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LogEntry {
    pub path: PathBuf,
    pub kind: EntryKind,
    pub device: u64,
    pub inode: u64,
    pub bytes: u64,
    pub modified_at: DateTime<Utc>,
}

/// Age threshold and maximum total retained bytes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct RetentionConfig {
    pub max_age: Duration,
    pub max_bytes: u64,
}

/// Invalid retention configuration.
#[derive(Debug, thiserror::Error)]
#[error("invalid retention configuration")]
pub struct RetentionError;

/// Parse `max_age=<number><s|m|h|d>,max_bytes=<number>`.
pub fn parse_retention(input: &str) -> Result<RetentionConfig, RetentionError> {
    let mut age = None;
    let mut bytes = None;
    for field in input.split(',') {
        let (key, value) = field.trim().split_once('=').ok_or(RetentionError)?;
        match key.trim() {
            "max_age" if age.is_none() => {
                let value = value.trim();
                let (offset, _) = value.char_indices().next_back().ok_or(RetentionError)?;
                let (number, unit) = value.split_at(offset);
                let number: i64 = number.parse().map_err(|_| RetentionError)?;
                let multiplier = match unit {
                    "s" => 1,
                    "m" => 60,
                    "h" => 3600,
                    "d" => 86400,
                    _ => return Err(RetentionError),
                };
                let seconds = number
                    .checked_mul(multiplier)
                    .filter(|v| *v >= 0)
                    .ok_or(RetentionError)?;
                age = Some(Duration::try_seconds(seconds).ok_or(RetentionError)?);
            }
            "max_bytes" if bytes.is_none() => {
                bytes = Some(value.trim().parse().map_err(|_| RetentionError)?)
            }
            _ => return Err(RetentionError),
        }
    }
    Ok(RetentionConfig {
        max_age: age.ok_or(RetentionError)?,
        max_bytes: bytes.ok_or(RetentionError)?,
    })
}

/// A planned deletion with the earliest permitted collection time.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Candidate {
    pub entry: LogEntry,
    pub not_before: DateTime<Utc>,
}

/// Candidates and projected retained size after collection.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct RetentionPlan {
    pub candidates: Vec<Candidate>,
    pub projected_bytes: u64,
    pub cap_achieved: bool,
}

/// Select expired entries and then oldest entries until the size cap is met.
pub fn plan_log_retention(
    entries: &[LogEntry],
    config: &RetentionConfig,
    now: DateTime<Utc>,
) -> RetentionPlan {
    let mut sorted: Vec<_> = entries.iter().collect();
    sorted.sort_by(|a, b| {
        a.modified_at
            .cmp(&b.modified_at)
            .then_with(|| a.path.cmp(&b.path))
    });
    let mut remaining = entries
        .iter()
        .fold(0u64, |sum, item| sum.saturating_add(item.bytes));
    let mut candidates = Vec::new();
    for entry in sorted {
        let expires = entry
            .modified_at
            .checked_add_signed(config.max_age)
            .unwrap_or(DateTime::<Utc>::MAX_UTC);
        if expires <= now || remaining > config.max_bytes {
            remaining = remaining.saturating_sub(entry.bytes);
            candidates.push(Candidate {
                entry: entry.clone(),
                not_before: if expires <= now { expires } else { now },
            });
        }
    }
    RetentionPlan {
        candidates,
        projected_bytes: remaining,
        cap_achieved: remaining <= config.max_bytes,
    }
}

/// A session family and its storage entries, as supplied by the session owner.
#[derive(Clone, Debug)]
pub struct SessionFamily {
    pub id: String,
    pub terminal: bool,
    pub active: bool,
    pub externally_referenced: bool,
    pub entries: Vec<LogEntry>,
}

/// Session families protected from retention.
pub type PinSet = BTreeSet<String>;

/// Select terminal families only when they have no active run, pin, or external reference.
pub fn plan_terminal_families(
    families: &[SessionFamily],
    pins: &PinSet,
    now: DateTime<Utc>,
) -> RetentionPlan {
    let mut candidates = Vec::new();
    let mut retained = 0u64;
    for family in families {
        if family.terminal
            && !family.active
            && !family.externally_referenced
            && !pins.contains(&family.id)
        {
            candidates.extend(family.entries.iter().cloned().map(|entry| Candidate {
                entry,
                not_before: now,
            }));
        } else {
            retained = family
                .entries
                .iter()
                .fold(retained, |sum, item| sum.saturating_add(item.bytes));
        }
    }
    RetentionPlan {
        candidates,
        projected_bytes: retained,
        cap_achieved: true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;
    fn entry(name: &str, time: i64, bytes: u64) -> LogEntry {
        LogEntry {
            path: name.into(),
            kind: EntryKind::File,
            device: 1,
            inode: 2,
            bytes,
            modified_at: Utc.timestamp_opt(time, 0).single().unwrap(),
        }
    }
    #[test]
    fn parses_and_selects_age_and_oldest_for_cap() {
        let config = parse_retention("max_age=10s,max_bytes=5").unwrap();
        let now = Utc.timestamp_opt(20, 0).single().unwrap();
        let result = plan_log_retention(
            &[entry("a", 1, 4), entry("b", 15, 4), entry("c", 19, 4)],
            &config,
            now,
        );
        assert_eq!(result.candidates.len(), 2);
        assert_eq!(result.projected_bytes, 4);
        assert!(result.cap_achieved);
        assert!(parse_retention("max_age=1d,max_age=1d,max_bytes=1").is_err());
    }
    #[test]
    fn protected_families_are_retained() {
        let now = Utc.timestamp_opt(20, 0).single().unwrap();
        let family = |id: &str, active, externally_referenced| SessionFamily {
            id: id.into(),
            terminal: true,
            active,
            externally_referenced,
            entries: vec![entry(id, 1, 1)],
        };
        let families = vec![
            family("a", false, false),
            family("b", true, false),
            family("c", false, true),
            family("d", false, false),
        ];
        let pins = BTreeSet::from(["d".to_owned()]);
        let result = plan_terminal_families(&families, &pins, now);
        assert_eq!(result.candidates.len(), 1);
        assert_eq!(result.projected_bytes, 3);
    }
}
