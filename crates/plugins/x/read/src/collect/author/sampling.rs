//! Deterministic author selection and bounded rolling frequency checkpoints.

use std::collections::{BTreeMap, BTreeSet};

use chrono::{Days, NaiveDate, SecondsFormat};
use noko_clock::InstantUtc;
use ring::digest::{SHA256, digest};
use serde_json::{Map, Value, json};

use super::{
    super::CollectError,
    options::{
        AuthorOptions, AuthorTimezone, format_through, parse_instant, short_hash, signed_integer,
    },
};

#[derive(Clone, Copy)]
pub(super) struct SamplingEntry {
    pub(super) probability: f64,
    pub(super) observed_daily_volume: f64,
}

#[derive(Default)]
struct Count {
    posts: i64,
    seconds: f64,
}

struct Pending {
    start: String,
    end: String,
    posts: BTreeMap<String, i64>,
}

pub(super) struct SamplingState {
    pub(super) day: String,
    pub(super) auto: BTreeMap<String, SamplingEntry>,
    timezone: AuthorTimezone,
    timezone_name: String,
    handles: BTreeSet<String>,
    through: BTreeMap<String, InstantUtc>,
    pending: BTreeMap<String, Pending>,
    days: BTreeMap<String, BTreeMap<String, Count>>,
}

pub(super) struct SamplingWindow<'a> {
    pub(super) start: &'a str,
    pub(super) end: &'a str,
    pub(super) query: &'a str,
    pub(super) options_end: &'a str,
    pub(super) handles: &'a [String],
    pub(super) posts: &'a [Value],
    pub(super) had_pending_scan: bool,
    pub(super) has_pending_scan: bool,
    pub(super) complete: bool,
    pub(super) truncated: bool,
    pub(super) sampled: bool,
    pub(super) success: bool,
}

pub(super) fn draw_value(handle: &str, end: &str) -> Result<f64, CollectError> {
    let canonical_end = parse_instant(end)?.to_rfc3339_opts(SecondsFormat::Secs, true);
    let message = format!("{}\n{canonical_end}", handle.to_ascii_lowercase());
    let hash = digest(&SHA256, message.as_bytes());
    let mut prefix = [0_u8; 8];
    prefix.copy_from_slice(&hash.as_ref()[..8]);
    let fraction = u64::from_be_bytes(prefix) as f64 / 18_446_744_073_709_551_616.0;
    Ok(fraction.min(1.0_f64.next_down()))
}

pub(super) fn day(end: &str, timezone: AuthorTimezone) -> Result<String, CollectError> {
    Ok(timezone
        .local_date(parse_instant(end)?)
        .format("%Y-%m-%d")
        .to_string())
}

impl SamplingState {
    pub(super) fn new(options: &AuthorOptions) -> Result<Self, CollectError> {
        let threshold = options
            .author_daily_post_threshold
            .ok_or(CollectError::Invalid)?;
        let mut state = Self {
            day: day(&options.end, options.timezone)?,
            auto: BTreeMap::new(),
            timezone: options.timezone,
            timezone_name: options.timezone_name.clone(),
            handles: options
                .handles
                .iter()
                .map(|handle| handle.to_ascii_lowercase())
                .collect(),
            through: BTreeMap::new(),
            pending: BTreeMap::new(),
            days: BTreeMap::new(),
        };
        let old_day = options
            .previous
            .get("author_sampling")
            .map(|previous| state.restore(previous))
            .transpose()?
            .flatten();
        state.prune(&options.end)?;
        if old_day.as_deref() != Some(&state.day) {
            for handle in &state.handles {
                if options
                    .author_sampling
                    .as_ref()
                    .is_some_and(|entries| entries.contains_key(handle))
                {
                    continue;
                }
                if let Some(observed) = state.volume(handle) {
                    if observed > threshold as f64 {
                        state.auto.insert(
                            handle.clone(),
                            SamplingEntry {
                                probability: (threshold as f64 / observed).min(1.0),
                                observed_daily_volume: observed,
                            },
                        );
                    } else {
                        state.auto.remove(handle);
                    }
                }
            }
        }
        Ok(state)
    }

    fn restore(&mut self, previous: &Value) -> Result<Option<String>, CollectError> {
        let invalid = CollectError::Invalid;
        let state = exact_object(
            previous,
            &[
                "version", "timezone", "auto_day", "auto", "through", "pending", "days",
            ],
        )?;
        let old_timezone = text(state, "timezone")?;
        let old_day = text(state, "auto_day")?;
        if signed_integer(&state["version"]) != Some(1) || !valid_day(old_day) {
            return Err(invalid);
        }
        for (handle, value) in object(state, "auto")? {
            let item = exact_object(value, &["probability", "observed_daily_volume"])?;
            let probability = number(&item["probability"])
                .filter(|number| (0.0..=1.0).contains(number))
                .ok_or(invalid)?;
            let observed_daily_volume = number(&item["observed_daily_volume"])
                .filter(|number| *number > 0.0)
                .ok_or(invalid)?;
            if self.handles.contains(handle) {
                self.auto.insert(
                    handle.clone(),
                    SamplingEntry {
                        probability,
                        observed_daily_volume,
                    },
                );
            }
        }
        for (handle, value) in object(state, "through")? {
            let date = parse_instant(value.as_str().ok_or(invalid)?)?;
            if self.handles.contains(handle) {
                self.through.insert(handle.clone(), date);
            }
        }
        let pending = object(state, "pending")?;
        let days = object(state, "days")?;
        if pending.len() > 100 || days.len() > 7 {
            return Err(invalid);
        }
        for (key, value) in pending {
            let item = exact_object(value, &["start", "end", "posts"])?;
            let start = text(item, "start")?;
            let end = text(item, "end")?;
            if key.len() != 24
                || !key
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
                || parse_instant(start)? >= parse_instant(end)?
            {
                return Err(invalid);
            }
            let mut posts = BTreeMap::new();
            for (handle, value) in object(item, "posts")? {
                let count = signed_integer(value)
                    .filter(|number| *number >= 0)
                    .ok_or(invalid)?;
                if self.handles.contains(handle) {
                    posts.insert(handle.clone(), count);
                }
            }
            self.pending.insert(
                key.clone(),
                Pending {
                    start: start.to_owned(),
                    end: end.to_owned(),
                    posts,
                },
            );
        }
        for (key, value) in days {
            if !valid_day(key) {
                return Err(invalid);
            }
            let mut bucket = BTreeMap::new();
            for (handle, value) in value.as_object().ok_or(invalid)? {
                let item = exact_object(value, &["posts", "seconds"])?;
                let posts = signed_integer(&item["posts"])
                    .filter(|count| *count >= 0)
                    .ok_or(invalid)?;
                let seconds = number(&item["seconds"])
                    .filter(|seconds| *seconds >= 0.0)
                    .ok_or(invalid)?;
                if self.handles.contains(handle) {
                    bucket.insert(handle.clone(), Count { posts, seconds });
                }
            }
            self.days.insert(key.clone(), bucket);
        }
        if old_timezone != self.timezone_name {
            self.auto.clear();
            self.through.clear();
            self.pending.clear();
            self.days.clear();
            return Ok(None);
        }
        Ok(Some(old_day.to_owned()))
    }

    pub(super) fn volume(&self, handle: &str) -> Option<f64> {
        let key = handle.to_ascii_lowercase();
        let (posts, seconds) = self
            .days
            .values()
            .filter_map(|bucket| bucket.get(&key))
            .fold((0.0, 0.0), |(posts, seconds), count| {
                (posts + count.posts as f64, seconds + count.seconds)
            });
        if seconds < 86_400.0 {
            return None;
        }
        let daily = posts / seconds * 86_400.0;
        daily.is_finite().then_some(daily)
    }

    pub(super) fn retain_pending(&mut self, queries: &[String]) {
        let active: BTreeSet<_> = queries
            .iter()
            .map(|query| short_hash(query.as_bytes()))
            .collect();
        self.pending.retain(|key, _| active.contains(key));
    }

    pub(super) fn apply(&mut self, window: SamplingWindow<'_>) -> Result<(), CollectError> {
        let invalid = CollectError::Invalid;
        let names: BTreeSet<_> = window
            .handles
            .iter()
            .map(|handle| handle.to_ascii_lowercase())
            .collect();
        let first = parse_instant(window.start)?;
        let last = parse_instant(window.end)?;
        let key = short_hash(window.query.as_bytes());
        if window.sampled && !window.success {
            return Ok(());
        }

        let mut lower = first;
        if window.sampled && window.truncated {
            let mut oldest: Option<InstantUtc> = None;
            for post in window.posts {
                let created = post
                    .get("createdAt")
                    .and_then(Value::as_str)
                    .ok_or(invalid)?;
                let created = parse_instant(created)?;
                oldest = Some(oldest.map_or(created, |earliest| earliest.min(created)));
            }
            let Some(oldest) = oldest else {
                return Ok(());
            };
            lower = lower.max(oldest);
        }

        if !window.sampled && !window.complete && !window.has_pending_scan {
            self.pending.remove(&key);
            return Ok(());
        }
        let mut tally = self
            .pending
            .get(&key)
            .filter(|previous| {
                !window.sampled
                    && window.had_pending_scan
                    && previous.start == window.start
                    && previous.end == window.end
            })
            .map_or_else(BTreeMap::new, |previous| previous.posts.clone());

        for post in window.posts {
            let Some(handle) = post.pointer("/author/username").and_then(Value::as_str) else {
                continue;
            };
            let handle = handle.to_ascii_lowercase();
            if !names.contains(&handle) {
                continue;
            }
            let Some(created) = post.get("createdAt").and_then(Value::as_str) else {
                continue;
            };
            let time = parse_instant(created)?;
            if time >= lower.max(self.through.get(&handle).copied().unwrap_or(lower)) && time < last
            {
                let count = tally.entry(handle).or_default();
                *count = count.checked_add(1).ok_or(invalid)?;
            }
        }
        if !window.sampled && !window.complete {
            self.pending.insert(
                key,
                Pending {
                    start: window.start.to_owned(),
                    end: window.end.to_owned(),
                    posts: tally,
                },
            );
            return Ok(());
        }
        let bucket_day = day(window.end, self.timezone)?;
        for handle in names {
            let earliest = lower.max(self.through.get(&handle).copied().unwrap_or(lower));
            if last <= earliest {
                continue;
            }
            let elapsed = last
                .signed_duration_since(earliest)
                .num_nanoseconds()
                .map_or_else(
                    || last.signed_duration_since(earliest).num_seconds() as f64,
                    |nanos| nanos as f64 / 1_000_000_000.0,
                );
            let count = self
                .days
                .entry(bucket_day.clone())
                .or_default()
                .entry(handle.clone())
                .or_default();
            let posts = count
                .posts
                .checked_add(*tally.get(&handle).unwrap_or(&0))
                .ok_or(invalid)?;
            let seconds = count.seconds + elapsed;
            if !seconds.is_finite() {
                return Err(invalid);
            }
            *count = Count { posts, seconds };
            self.through.insert(handle, last);
        }
        if !window.sampled {
            self.pending.remove(&key);
        }
        self.prune(window.options_end)
    }

    pub(super) fn to_json(&self) -> Value {
        let auto: Map<_, _> = self.auto.iter().map(|(handle, entry)| {
            (handle.clone(), json!({"probability":entry.probability,"observed_daily_volume":entry.observed_daily_volume}))
        }).collect();
        let through: Map<_, _> = self
            .through
            .iter()
            .map(|(handle, date)| (handle.clone(), Value::String(format_through(*date))))
            .collect();
        let pending: Map<_, _> = self
            .pending
            .iter()
            .map(|(key, item)| {
                (
                    key.clone(),
                    json!({"start":item.start,"end":item.end,"posts":item.posts}),
                )
            })
            .collect();
        let days: Map<_, _> = self
            .days
            .iter()
            .map(|(key, authors)| {
                let entries: Map<_, _> = authors
                    .iter()
                    .map(|(handle, count)| {
                        (
                            handle.clone(),
                            json!({"posts":count.posts,"seconds":count.seconds}),
                        )
                    })
                    .collect();
                (key.clone(), Value::Object(entries))
            })
            .collect();
        json!({
            "version":1,"timezone":self.timezone_name,"auto_day":self.day,
            "auto":auto,"through":through,"pending":pending,"days":days
        })
    }

    fn prune(&mut self, end: &str) -> Result<(), CollectError> {
        let end = self.timezone.local_date(parse_instant(end)?);
        let earliest = end
            .checked_sub_days(Days::new(6))
            .ok_or(CollectError::Invalid)?
            .format("%Y-%m-%d")
            .to_string();
        self.days
            .retain(|key, _| key >= &earliest && key <= &self.day);
        Ok(())
    }
}

fn valid_day(value: &str) -> bool {
    value.len() == 10
        && value.bytes().enumerate().all(|(index, byte)| {
            if matches!(index, 4 | 7) {
                byte == b'-'
            } else {
                byte.is_ascii_digit()
            }
        })
        && NaiveDate::parse_from_str(value, "%Y-%m-%d").is_ok()
}

fn number(value: &Value) -> Option<f64> {
    value.as_f64().filter(|number| number.is_finite())
}

fn exact_object<'a>(
    value: &'a Value,
    keys: &[&str],
) -> Result<&'a Map<String, Value>, CollectError> {
    let object = value.as_object().ok_or(CollectError::Invalid)?;
    if object.len() != keys.len() || !keys.iter().all(|key| object.contains_key(*key)) {
        return Err(CollectError::Invalid);
    }
    Ok(object)
}

fn text<'a>(object: &'a Map<String, Value>, key: &str) -> Result<&'a str, CollectError> {
    object
        .get(key)
        .and_then(Value::as_str)
        .ok_or(CollectError::Invalid)
}

fn object<'a>(
    object: &'a Map<String, Value>,
    key: &str,
) -> Result<&'a Map<String, Value>, CollectError> {
    object
        .get(key)
        .and_then(Value::as_object)
        .ok_or(CollectError::Invalid)
}

#[cfg(test)]
mod tests;
