//! Admission and checkpoint signatures for bounded author collection.

use std::{
    collections::{BTreeMap, HashSet},
    fmt::Write as _,
    io,
    ops::RangeInclusive,
};

use chrono::{FixedOffset, NaiveDate, NaiveDateTime, TimeDelta, TimeZone};
use chrono_tz::Tz;
use noko_clock::InstantUtc;
use ring::digest::{SHA256, digest};
use serde::Serialize;
use serde_json::{Map, Value, json};

use super::super::CollectError;

const MAX_QUERY_BYTES: usize = 512;

#[derive(Clone)]
pub(super) struct AuthorOptions {
    pub(super) expected: String,
    pub(super) handles: Vec<String>,
    pub(super) start: String,
    pub(super) requested_start: String,
    pub(super) end: String,
    pub(super) earliest: String,
    pub(super) bounded: bool,
    pub(super) maximum: usize,
    pub(super) max_pages: usize,
    pub(super) page_size: usize,
    pub(super) fresh: bool,
    pub(super) timezone: AuthorTimezone,
    pub(super) timezone_name: String,
    pub(super) signature_context: Map<String, Value>,
    pub(super) selection: Map<String, Value>,
    pub(super) previous: Map<String, Value>,
    pub(super) author_sampling: Option<BTreeMap<String, f64>>,
    pub(super) author_daily_post_threshold: Option<usize>,
    reference_depth: u8,
    custom_selection: bool,
}

impl AuthorOptions {
    pub(super) fn parse(input: &Value) -> Result<Self, CollectError> {
        const KEYS: &[&str] = &[
            "expectedHandle",
            "authorHandles",
            "start",
            "end",
            "earliest",
            "bounded",
            "maxPosts",
            "maxPages",
            "pageSize",
            "freshPage",
            "timezone",
            "signatureContext",
            "select",
            "previous",
            "includeStatusLinks",
            "includeCoverageMetadata",
            "requestedStart",
            "authorSampling",
            "authorDailyPostThreshold",
            "referenceDepth",
        ];
        let invalid = CollectError::Invalid;
        let values = input.as_object().ok_or(invalid)?;
        if values.keys().any(|key| !KEYS.contains(&key.as_str())) {
            return Err(invalid);
        }
        let expected = required_text(values, "expectedHandle")?;
        if !valid_handle(expected) {
            return Err(invalid);
        }
        let authors = values
            .get("authorHandles")
            .and_then(Value::as_array)
            .filter(|authors| (1..=100).contains(&authors.len()))
            .ok_or(invalid)?;
        let mut allowed = HashSet::with_capacity(authors.len());
        let mut handles = Vec::with_capacity(authors.len());
        for author in authors {
            let handle = author
                .as_str()
                .filter(|author| valid_handle(author))
                .ok_or(invalid)?;
            if !allowed.insert(handle.to_ascii_lowercase()) {
                return Err(invalid);
            }
            handles.push(handle.to_owned());
        }
        let start = required_text(values, "start")?;
        let end = required_text(values, "end")?;
        let earliest = required_text(values, "earliest")?;
        let requested_start = values
            .get("requestedStart")
            .map_or(Ok(start), |value| value.as_str().ok_or(invalid))?;
        let start_at = parse_instant(start)?;
        if parse_instant(requested_start)? > start_at
            || parse_instant(earliest)? > start_at
            || start_at >= parse_instant(end)?
        {
            return Err(invalid);
        }
        let maximum = integer(values, "maxPosts", 100, 5..=5000)?;
        let max_pages = integer(values, "maxPages", 1, 1..=1000)?;
        let page_size = integer(values, "pageSize", 25, 10..=100)?;
        let fresh = boolean(values, "freshPage", false)?;
        if fresh && (max_pages != 1 || maximum < 2 * page_size) {
            return Err(invalid);
        }
        let reference_depth = integer(values, "referenceDepth", 2, 0..=2)? as u8;
        let custom_selection = values.contains_key("select");
        if custom_selection && values.contains_key("referenceDepth") {
            return Err(invalid);
        }
        let links = boolean(values, "includeStatusLinks", false)?;
        let coverage = boolean(values, "includeCoverageMetadata", false)?;
        let selection = if custom_selection {
            object(values, "select")?
        } else {
            Map::from_iter([
                (
                    "posts".to_owned(),
                    Value::Object(default_post_fields(0, reference_depth, links, coverage)),
                ),
                ("pageInfo".to_owned(), json!({"nextToken":true})),
            ])
        };
        let timezone_name = values
            .get("timezone")
            .map_or(Ok("UTC"), |value| value.as_str().ok_or(invalid))?;
        let timezone = AuthorTimezone::parse(timezone_name).ok_or(invalid)?;
        let author_daily_post_threshold = values
            .contains_key("authorDailyPostThreshold")
            .then(|| integer(values, "authorDailyPostThreshold", 1, 1..=100_000))
            .transpose()?;
        let author_sampling = values
            .get("authorSampling")
            .map(|value| {
                let entries = value.as_object().ok_or(invalid)?;
                let mut normalized = BTreeMap::new();
                for (handle, value) in entries {
                    let handle = handle.to_ascii_lowercase();
                    let probability = value
                        .as_f64()
                        .filter(|number| number.is_finite() && (0.0..=1.0).contains(number))
                        .ok_or(invalid)?;
                    if !allowed.contains(&handle)
                        || normalized.insert(handle, probability).is_some()
                    {
                        return Err(invalid);
                    }
                }
                Ok(normalized)
            })
            .transpose()?;

        Ok(Self {
            expected: expected.to_owned(),
            handles,
            start: start.to_owned(),
            requested_start: requested_start.to_owned(),
            end: end.to_owned(),
            earliest: earliest.to_owned(),
            bounded: boolean(values, "bounded", true)?,
            maximum,
            max_pages,
            page_size,
            fresh,
            timezone,
            timezone_name: timezone_name.to_owned(),
            signature_context: object(values, "signatureContext")?,
            selection,
            previous: object(values, "previous")?,
            author_sampling,
            author_daily_post_threshold,
            reference_depth,
            custom_selection,
        })
    }

    pub(super) fn depth_identity(&self) -> Option<u8> {
        (!self.custom_selection && self.reference_depth != 2).then_some(self.reference_depth)
    }

    pub(super) fn groups(&self) -> Vec<Vec<String>> {
        let mut groups = Vec::new();
        let mut current = Vec::new();
        let mut bytes = 0;
        for handle in &self.handles {
            let mut added = "from:".len() + handle.len();
            if !current.is_empty() {
                added += " OR ".len();
            }
            if bytes + added > MAX_QUERY_BYTES {
                groups.push(std::mem::take(&mut current));
                bytes = 0;
                added -= " OR ".len();
            }
            bytes += added;
            current.push(handle.clone());
        }
        if !current.is_empty() {
            groups.push(current);
        }
        groups
    }

    pub(super) fn scope(&self) -> String {
        let handles: Vec<_> = self
            .handles
            .iter()
            .map(|handle| handle.to_ascii_lowercase())
            .collect();
        short_hash(format!("authors:{}", handles.join(",")).as_bytes())
    }

    pub(super) fn head_signature(
        &self,
        account: &str,
        checkpoint: &Map<String, Value>,
        probe_start: &str,
    ) -> Result<String, CollectError> {
        let (settings, fields) = match (
            self.signature_context.get("settings"),
            self.signature_context.get("fields"),
        ) {
            (Some(settings), Some(fields)) => (settings.clone(), fields.clone()),
            _ => (
                Value::Object(self.signature_context.clone()),
                Value::Object(self.selection.clone()),
            ),
        };
        let value = json!({
            "account_id": account,
            "expected_handle": self.expected.to_ascii_lowercase(),
            "requested_start": self.requested_start,
            "probe_start": probe_start,
            "requested_end": self.end,
            "since_id": checkpoint.get("since_id"),
            "settings": settings,
            "fields": fields,
            "floor": self.earliest,
            "timezone": self.timezone_name,
        });
        let mut encoded = Vec::new();
        serialize_sorted(
            &value,
            &mut serde_json::Serializer::with_formatter(&mut encoded, SignatureFormatter),
        )
        .map_err(|_| CollectError::Invalid)?;
        Ok(hash_hex(&encoded))
    }

    pub(super) fn closed(&self, now: InstantUtc) -> bool {
        let Ok(end) = parse_instant(&self.end) else {
            return false;
        };
        self.timezone
            .start_of_day(now)
            .is_some_and(|start| end <= start)
    }
}

#[derive(Clone, Copy)]
pub(super) enum AuthorTimezone {
    Named(Tz),
    Fixed(FixedOffset),
}

impl AuthorTimezone {
    fn parse(name: &str) -> Option<Self> {
        Self::fixed(name).map(Self::Fixed).or_else(|| {
            let alias = match name {
                // Foundation accepts these regional abbreviations in addition to IANA names.
                "ART" => "Africa/Cairo",
                "AST" => "America/Anchorage",
                "BST" => "Asia/Dhaka",
                "CAT" => "Africa/Harare",
                "CST" => "America/Chicago",
                "EAT" => "Africa/Addis_Ababa",
                "IST" => "Asia/Kolkata",
                "JST" => "Asia/Tokyo",
                "NST" => "Pacific/Auckland",
                "PST" => "America/Los_Angeles",
                other => other,
            };
            alias.parse().ok().map(Self::Named)
        })
    }

    fn fixed(name: &str) -> Option<FixedOffset> {
        let offset = name
            .strip_prefix("GMT")
            .or_else(|| name.strip_prefix("UTC"))?;
        let (sign, magnitude) = if let Some(rest) = offset.strip_prefix('+') {
            (1, rest)
        } else {
            (-1, offset.strip_prefix('-')?)
        };
        let (hours, minutes) = if let Some((hours, minutes)) = magnitude.split_once(':') {
            let hours = ascii_number(hours, 1, 2)?;
            let minutes = ascii_number(minutes, 2, 2)?;
            (hours, minutes)
        } else if magnitude.len() == 4 && magnitude.bytes().all(|byte| byte.is_ascii_digit()) {
            let (hours, minutes) = magnitude.split_at(2);
            (hours.parse().ok()?, minutes.parse().ok()?)
        } else {
            (ascii_number(magnitude, 1, 2)?, 0)
        };
        if minutes >= 60 || hours * 60 + minutes > 18 * 60 {
            return None;
        }
        FixedOffset::east_opt(sign * (hours * 60 + minutes) * 60)
    }

    pub(super) fn local_date(self, time: InstantUtc) -> NaiveDate {
        match self {
            Self::Named(zone) => time.with_timezone(&zone).date_naive(),
            Self::Fixed(zone) => time.with_timezone(&zone).date_naive(),
        }
    }

    fn start_of_day(self, now: InstantUtc) -> Option<InstantUtc> {
        let mut wall_time = self.local_date(now).and_hms_opt(0, 0, 0)?;
        // Some civil-time transitions skip midnight. Start at the first
        // representable second of the local day, as Foundation Calendar does.
        for _ in 0..86_400 {
            if let Some(start) = self.resolve(wall_time) {
                return Some(start);
            }
            wall_time = wall_time.checked_add_signed(TimeDelta::seconds(1))?;
        }
        None
    }

    fn resolve(self, wall_time: NaiveDateTime) -> Option<InstantUtc> {
        match self {
            Self::Named(zone) => zone
                .from_local_datetime(&wall_time)
                .earliest()
                .map(|time| time.to_utc()),
            Self::Fixed(zone) => zone
                .from_local_datetime(&wall_time)
                .earliest()
                .map(|time| time.to_utc()),
        }
    }
}

fn ascii_number(text: &str, minimum: usize, maximum: usize) -> Option<i32> {
    if !(minimum..=maximum).contains(&text.len()) || !text.bytes().all(|byte| byte.is_ascii_digit())
    {
        return None;
    }
    text.parse().ok()
}

pub(super) fn query(handles: &[String]) -> String {
    let mut result = String::new();
    for (index, handle) in handles.iter().enumerate() {
        if index > 0 {
            result.push_str(" OR ");
        }
        result.push_str("from:");
        result.push_str(handle);
    }
    result
}

pub(super) fn parse_instant(raw: &str) -> Result<InstantUtc, CollectError> {
    let invalid = CollectError::Invalid;
    if raw.as_bytes().get(10) != Some(&b'T') || raw.ends_with('z') {
        return Err(invalid);
    }
    let instant = super::super::instant(raw).ok_or(invalid)?;
    if instant.timestamp_subsec_nanos() >= 1_000_000_000 {
        return Err(invalid);
    }
    // Imported and provider windows are compared at the same precision as
    // Foundation's ISO8601DateFormatter; checkpoint signatures use raw strings.
    InstantUtc::from_timestamp_millis(instant.timestamp_millis()).ok_or(invalid)
}

pub(super) fn format_through(time: InstantUtc) -> String {
    time.to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

pub(super) fn short_hash(bytes: &[u8]) -> String {
    let mut value = hash_hex(bytes);
    value.truncate(24);
    value
}

fn hash_hex(bytes: &[u8]) -> String {
    let mut hex = String::with_capacity(64);
    for byte in digest(&SHA256, bytes).as_ref() {
        let _ = write!(hex, "{byte:02x}");
    }
    hex
}

fn valid_handle(text: &str) -> bool {
    (1..=15).contains(&text.len())
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
}

fn required_text<'a>(values: &'a Map<String, Value>, key: &str) -> Result<&'a str, CollectError> {
    values
        .get(key)
        .and_then(Value::as_str)
        .ok_or(CollectError::Invalid)
}

fn integer(
    values: &Map<String, Value>,
    key: &str,
    fallback: usize,
    range: RangeInclusive<usize>,
) -> Result<usize, CollectError> {
    let Some(value) = values.get(key) else {
        return Ok(fallback);
    };
    let number = signed_integer(value).ok_or(CollectError::Invalid)?;
    usize::try_from(number)
        .ok()
        .filter(|number| range.contains(number))
        .ok_or(CollectError::Invalid)
}

pub(super) fn signed_integer(value: &Value) -> Option<i64> {
    value.as_i64().or_else(|| {
        let value = value.as_f64()?;
        let upper_exclusive = -(i64::MIN as f64);
        (value.fract() == 0.0 && (i64::MIN as f64..upper_exclusive).contains(&value))
            .then_some(value as i64)
    })
}

fn boolean(values: &Map<String, Value>, key: &str, fallback: bool) -> Result<bool, CollectError> {
    values.get(key).map_or(Ok(fallback), |value| {
        value.as_bool().ok_or(CollectError::Invalid)
    })
}

fn object(values: &Map<String, Value>, key: &str) -> Result<Map<String, Value>, CollectError> {
    values.get(key).map_or_else(
        || Ok(Map::new()),
        |value| value.as_object().cloned().ok_or(CollectError::Invalid),
    )
}

fn leaves(names: &[&str]) -> Map<String, Value> {
    names
        .iter()
        .map(|name| ((*name).to_owned(), Value::Bool(true)))
        .collect()
}

fn default_post_fields(level: u8, depth: u8, links: bool, coverage: bool) -> Map<String, Value> {
    let mut fields = leaves(&["id", "text", "createdAt"]);
    fields.insert(
        "author".into(),
        Value::Object(leaves(&["id", "username", "name"])),
    );
    fields.insert(
        "media".into(),
        Value::Object(leaves(&[
            "kind",
            "contentType",
            "sourceUrl",
            "previewImageUrl",
        ])),
    );
    if level == 0 || level < depth {
        fields.insert(
            "references".into(),
            Value::Object(leaves(&["id", "relation"])),
        );
    }
    if level < depth {
        let nested = Value::Object(default_post_fields(level + 1, depth, links, coverage));
        fields.insert("quote".into(), nested.clone());
        fields.insert("repost".into(), nested);
    }
    if links {
        fields.insert(
            "urlEntities".into(),
            Value::Object(leaves(&["url", "expandedUrl", "displayUrl", "source"])),
        );
    }
    if coverage {
        fields.extend(leaves(&[
            "mediaCoverageComplete",
            "referenceCoverageComplete",
        ]));
        fields.insert(
            "mediaAvailability".into(),
            Value::Object(leaves(&["mediaKey", "status", "reason"])),
        );
        fields.insert(
            "referenceAvailability".into(),
            Value::Object(leaves(&["postId", "relation", "status", "reason"])),
        );
    }
    fields
}

/// Foundation JSONEncoder uses shortest float digits with a signed,
/// two-digit exponent. It also emits integral decoded numbers without ".0".
struct SignatureFormatter;

impl serde_json::ser::Formatter for SignatureFormatter {
    fn write_f64<W: ?Sized + io::Write>(&mut self, writer: &mut W, value: f64) -> io::Result<()> {
        // serde_json supplies shortest nearest-even digits. Foundation uses
        // scientific notation for a few small values serde_json writes in full.
        let encoded = serde_json::to_string(&value).map_err(io::Error::other)?;
        if let Some((fraction, exponent)) = encoded.split_once('e') {
            let exponent = exponent.parse::<i32>().map_err(io::Error::other)?;
            return write!(writer, "{fraction}e{exponent:+03}");
        }
        let absolute = value.abs();
        if absolute > 0.0 && absolute < 0.0001 {
            let unsigned = encoded.strip_prefix('-').unwrap_or(&encoded);
            let fraction = unsigned
                .strip_prefix("0.")
                .ok_or_else(|| io::Error::other("invalid decimal JSON number"))?;
            let significant = fraction.trim_start_matches('0');
            let exponent = -((fraction.len() - significant.len()) as i32 + 1);
            let Some((first, rest)) = significant.split_at_checked(1) else {
                return Err(io::Error::other("missing significant digit"));
            };
            let sign = if value.is_sign_negative() { "-" } else { "" };
            write!(writer, "{sign}{first}")?;
            if !rest.is_empty() {
                write!(writer, ".{rest}")?;
            }
            write!(writer, "e{exponent:+03}")
        } else {
            writer.write_all(encoded.strip_suffix(".0").unwrap_or(&encoded).as_bytes())
        }
    }

    fn write_u64<W: ?Sized + io::Write>(&mut self, writer: &mut W, value: u64) -> io::Result<()> {
        if let Ok(value) = i64::try_from(value) {
            self.write_i64(writer, value)
        } else {
            self.write_f64(writer, value as f64)
        }
    }
}

fn serialize_sorted<S: serde::Serializer>(value: &Value, serializer: S) -> Result<S::Ok, S::Error> {
    struct Sorted<'a>(&'a Value);
    impl Serialize for Sorted<'_> {
        fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
            serialize_sorted(self.0, serializer)
        }
    }

    match value {
        Value::Array(items) => serializer.collect_seq(items.iter().map(Sorted)),
        Value::Object(object) => {
            let ordered: BTreeMap<_, _> = object
                .iter()
                .map(|(key, value)| (key, Sorted(value)))
                .collect();
            serializer.collect_map(ordered)
        }
        Value::Number(_) => match signed_integer(value) {
            Some(integer) => serializer.serialize_i64(integer),
            None => value.serialize(serializer),
        },
        _ => value.serialize(serializer),
    }
}

#[cfg(test)]
mod tests;
