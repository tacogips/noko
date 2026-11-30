//! One author's query window and its unacknowledged collection state.

use std::{collections::HashSet, fmt::Write as _};

use chrono::SecondsFormat;
use noko_clock::InstantUtc;
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::{
    collect::{CollectError, MAX_POST_BYTES, instant},
    post_details::valid_id,
};

const MAX_HISTORY_PAGES: usize = 10_000;
const MAX_RECENT_IDS: usize = 100;
const MAX_CURSOR_BYTES: usize = 8192;
const RECORD_RESERVE: usize = 512;
const X_EPOCH_MILLIS: u64 = 1_288_834_974_657;

type Object = Map<String, Value>;

#[derive(Clone, Debug)]
pub(super) struct WindowOptions {
    pub(super) expected: String,
    pub(super) start: String,
    pub(super) end: String,
    pub(super) earliest: String,
    pub(super) bounded: bool,
    pub(super) maximum: usize,
    pub(super) page_size: usize,
    pub(super) depth_identity: Option<u8>,
    pub(super) billing_day_start: Option<InstantUtc>,
}

#[derive(Debug)]
pub(super) struct CollectionWindow {
    pub(super) checkpoint: Object,
    pub(super) options: WindowOptions,
    pub(super) query: String,
    pub(super) account: String,
    pub(super) start: String,
    pub(super) end: String,
    pub(super) posts: Vec<Value>,
    pub(super) pages: usize,
    pub(super) fetched: usize,
    pub(super) bytes: usize,
    pub(super) failed: bool,
    scan: Scan,
}

impl CollectionWindow {
    pub(super) fn new(
        options: WindowOptions,
        query: String,
        account: String,
        mut previous: Object,
    ) -> Result<Self, CollectError> {
        let bounds = Bounds::parse(&options.start, &options.end)?;
        if time(&options.earliest)? > bounds.start
            || options.maximum < 5
            || !(10..=100).contains(&options.page_size)
            || options.depth_identity.is_some_and(|depth| depth > 1)
        {
            return Err(CollectError::Invalid);
        }
        let previous_depth = match previous.get("reference_depth") {
            None => 2,
            Some(depth) if depth.as_u64() == Some(0) => 0,
            Some(depth) if depth.as_u64() == Some(1) => 1,
            _ => return Err(CollectError::Invalid),
        };
        if previous_depth != options.depth_identity.unwrap_or(2)
            || previous.get("account_id").and_then(Value::as_str) != Some(account.as_str())
            || previous.get("author_query").and_then(Value::as_str) != Some(query.as_str())
        {
            previous.retain(|key, _| key == "config_key");
        }
        previous.insert("author_query".to_owned(), json!(query));
        let since = optional_id(previous.get("since_id"))?;
        let scan = match previous.get("pending_scan") {
            Some(saved) => Scan::resume(saved, &options, since.as_deref())?,
            None => Scan::fresh(&options, &previous, &account, since)?,
        };
        previous.remove("fresh_head");
        Ok(Self {
            options,
            query,
            account,
            start: scan.start.clone(),
            end: scan.end.clone(),
            posts: Vec::new(),
            pages: 0,
            fetched: 0,
            bytes: 0,
            failed: false,
            checkpoint: previous,
            scan,
        })
    }

    pub(super) fn needs_request(&self) -> bool {
        if let Some(segment) = self.scan.segment {
            segment != Segment::Done && (self.scan.page_count == 0 || self.cursor().is_some())
        } else {
            self.pages == 0 || self.cursor().is_some()
        }
    }

    pub(super) fn cursor(&self) -> Option<&str> {
        self.scan.next_token.as_deref()
    }

    pub(super) fn size(&self) -> usize {
        self.scan.page_size
    }

    pub(super) fn arguments(&self) -> Result<Object, CollectError> {
        self.scan.current_token_hash()?;
        let mut args = Object::from_iter([
            ("query".into(), json!(self.query)),
            ("maxResults".into(), json!(self.size().max(10))),
            ("startTime".into(), json!(wire(&self.start, false)?)),
            ("endTime".into(), json!(wire(&self.end, true)?)),
        ]);
        if let Some(skip) = &self.scan.skip {
            match self.scan.segment {
                Some(Segment::Suffix) => {
                    let start = self
                        .scan
                        .search_start
                        .as_ref()
                        .ok_or(CollectError::Invalid)?;
                    args.insert("startTime".into(), json!(start));
                }
                Some(Segment::Prefix) => {
                    args.insert("endTime".into(), json!(wire(&skip.start, true)?));
                }
                _ => return Err(CollectError::Invalid),
            }
        } else if let Some(since) = &self.scan.since_id {
            if let Some(start) = &self.scan.search_start {
                args.insert("startTime".into(), json!(start));
            } else {
                args.remove("startTime");
                args.insert("sinceId".into(), json!(since));
            }
        }
        if let Some(cursor) = self.cursor() {
            args.insert("nextToken".into(), json!(cursor));
        }
        Ok(args)
    }

    /// Validate the whole selected page before mutating cursor, IDs, or posts.
    pub(super) fn accept(
        &mut self,
        response: &Object,
        timestamp: &str,
    ) -> Result<(), CollectError> {
        let rows = response
            .get("posts")
            .and_then(Value::as_array)
            .filter(|rows| rows.len() <= self.size())
            .ok_or(CollectError::Invalid)?;
        let page = response
            .get("pageInfo")
            .and_then(Value::as_object)
            .ok_or(CollectError::Invalid)?;
        let token = match page.get("nextToken") {
            None | Some(Value::Null) => None,
            Some(Value::String(token)) if token.is_empty() => None,
            Some(Value::String(token)) if token.len() <= MAX_CURSOR_BYTES => Some(token),
            _ => return Err(CollectError::Invalid),
        };
        let mut scan = self.scan.clone();
        let current_hash = scan.current_token_hash()?;
        if token.is_some_and(|token| {
            let hash = sha256(token);
            hash == current_hash || scan.visited_tokens.contains(&hash)
        }) {
            return Err(CollectError::Invalid);
        }
        let bounds = scan.active_bounds()?;
        let since = scan
            .since_id
            .as_deref()
            .filter(|_| scan.segment != Some(Segment::Prefix));
        let mut seen: HashSet<String> = scan
            .recent_ids
            .iter()
            .cloned()
            .chain(
                self.posts
                    .iter()
                    .filter_map(|post| post["id"].as_str())
                    .map(str::to_owned),
            )
            .collect();
        let mut accepted = Vec::new();
        let mut recent = Vec::with_capacity(rows.len());
        let mut bytes = self.bytes;
        let mut maximum = scan.max_id.take();
        for row in rows {
            let post = row.as_object().ok_or(CollectError::Invalid)?;
            let id = optional_id(post.get("id"))?.ok_or(CollectError::Invalid)?;
            let created = post
                .get("createdAt")
                .and_then(Value::as_str)
                .ok_or(CollectError::Invalid)?;
            let created = time(created)?;
            if !post.get("text").is_some_and(Value::is_string) {
                return Err(CollectError::Invalid);
            }
            let identity = decimal(&id);
            recent.push(identity.to_owned());
            if created < bounds.start
                || created >= bounds.end
                || since.is_some_and(|since| !greater(identity, decimal(since)))
                || !seen.insert(identity.to_owned())
            {
                continue;
            }
            let size = serde_json::to_vec(post)
                .map_err(|_| CollectError::Invalid)?
                .len();
            bytes = bytes
                .checked_add(size + RECORD_RESERVE)
                .ok_or(CollectError::Invalid)?;
            if self.posts.len() + accepted.len() >= self.options.maximum || bytes > MAX_POST_BYTES {
                return Err(CollectError::Invalid);
            }
            accepted.push(project_post(post, identity, timestamp, &self.account));
            let previous = maximum.as_deref().map_or("0", decimal);
            maximum = Some(
                if greater(identity, previous) {
                    identity
                } else {
                    previous
                }
                .to_owned(),
            );
        }
        scan.max_id = maximum;
        scan.record_page(recent, current_hash, token.cloned())?;
        self.scan = scan;
        self.posts.extend(accepted);
        self.pages += 1;
        self.fetched += rows.len();
        self.bytes = bytes;
        Ok(())
    }

    pub(super) fn result(&self, timestamp: &str) -> Result<Object, CollectError> {
        let mut result = self.checkpoint.clone();
        if let Some(depth) = self.options.depth_identity {
            result.insert("reference_depth".into(), json!(depth));
        } else {
            result.remove("reference_depth");
        }
        let growth = time(&self.end)? < time(&self.options.end)?;
        result.extend([
            ("account_id".into(), json!(self.account)),
            ("expected_handle".into(), json!(self.options.expected)),
            ("checked_at".into(), json!(timestamp)),
            ("window_start".into(), json!(self.start)),
            ("window_end".into(), json!(self.end)),
            ("page_count".into(), json!(self.pages)),
            ("scan_page_count".into(), json!(self.scan.page_count)),
            (
                "catchup_pending".into(),
                json!(growth || (self.failed && self.pages == 0)),
            ),
        ]);
        let finished = match self.scan.segment {
            Some(segment) => segment == Segment::Done,
            None => self.cursor().is_none(),
        };
        if !finished {
            let pending = serde_json::to_value(&self.scan).map_err(|_| CollectError::Invalid)?;
            result.insert("pending_scan".into(), pending);
            result.insert(
                "scan_stop_reason".into(),
                json!(if self.failed {
                    "gateway-failure"
                } else {
                    "page-budget"
                }),
            );
        } else if self.failed && self.pages == 0 {
            result.insert("scan_stop_reason".into(), json!("gateway-failure"));
        } else {
            result.insert("since_id".into(), json!(self.scan.max_id));
            result.remove("pending_scan");
            if growth {
                result.insert("scan_stop_reason".into(), json!("window-growth"));
            } else {
                result.remove("scan_stop_reason");
            }
        }
        result.insert(
            "coverage".into(),
            json!({
                "version": 1,
                "account_id": self.account,
                "expected_handle": self.options.expected.to_ascii_lowercase(),
                "start": self.start,
                "end": self.end,
                "complete": !self.failed && finished && !growth,
            }),
        );
        Ok(result)
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Scan {
    start: String,
    end: String,
    since_id: Option<String>,
    max_id: Option<String>,
    next_token: Option<String>,
    page_size: usize,
    page_count: usize,
    visited_tokens: Vec<String>,
    recent_ids: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    wire_start: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    wire_end: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    search_start: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    skip: Option<Skip>,
    #[serde(skip_serializing_if = "Option::is_none")]
    segment: Option<Segment>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Skip {
    start: String,
    end: String,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
enum Segment {
    Prefix,
    Suffix,
    Done,
}

impl Scan {
    fn resume(
        saved: &Value,
        options: &WindowOptions,
        since: Option<&str>,
    ) -> Result<Self, CollectError> {
        const REQUIRED: &[&str] = &[
            "start",
            "end",
            "since_id",
            "max_id",
            "next_token",
            "page_size",
            "page_count",
            "visited_tokens",
            "recent_ids",
        ];
        let fields = saved.as_object().ok_or(CollectError::Invalid)?;
        if REQUIRED.iter().any(|key| !fields.contains_key(*key)) {
            return Err(CollectError::Invalid);
        }
        let scan: Scan =
            serde_json::from_value(saved.clone()).map_err(|_| CollectError::Invalid)?;
        let bounds = Bounds::parse(&scan.start, &scan.end)?;
        let segmented = fields.contains_key("skip");
        let wire_bounds = fields.contains_key("wire_start") && fields.contains_key("wire_end");
        if fields.contains_key("wire_start") != fields.contains_key("wire_end")
            || fields.contains_key("segment") != segmented
            || segmented && (!wire_bounds || scan.skip.is_none() || scan.segment.is_none())
            || fields.contains_key("search_start") && (!wire_bounds || scan.search_start.is_none())
            || scan.since_id.as_deref() != since
            || scan.max_id.as_deref().is_some_and(|id| !valid_id(id))
            || time(&options.earliest)? > bounds.start
            || time(&options.end)? < bounds.end
            || options.bounded && time(&options.start)? != bounds.start
            || !(5..=100).contains(&scan.page_size)
            || scan.page_size > options.maximum
            || scan.page_count > MAX_HISTORY_PAGES
            || !segmented && scan.page_count == 0
            || scan.recent_ids.len() > MAX_RECENT_IDS
            || !scan.recent_ids.iter().all(|id| valid_id(id))
        {
            return Err(CollectError::Invalid);
        }
        scan.validate_tokens()?;
        if wire_bounds
            && (scan.wire_start.as_deref() != Some(wire(&scan.start, false)?.as_str())
                || scan.wire_end.as_deref() != Some(wire(&scan.end, true)?.as_str()))
        {
            return Err(CollectError::Invalid);
        }
        scan.validate_segments(bounds)?;
        Ok(scan)
    }

    fn validate_tokens(&self) -> Result<(), CollectError> {
        let mut seen = HashSet::new();
        if self.visited_tokens.len() != self.page_count
            || !self
                .visited_tokens
                .iter()
                .all(|hash| valid_hash(hash) && seen.insert(hash.as_str()))
        {
            return Err(CollectError::Invalid);
        }
        match &self.next_token {
            None if self.page_count == 0 => Ok(()),
            Some(token)
                if self.page_count > 0
                    && (1..=MAX_CURSOR_BYTES).contains(&token.len())
                    && !seen.contains(sha256(token).as_str()) =>
            {
                Ok(())
            }
            _ => Err(CollectError::Invalid),
        }
    }

    fn validate_segments(&self, bounds: Bounds) -> Result<(), CollectError> {
        if let Some(skip) = &self.skip {
            let skipped = Bounds::parse(&skip.start, &skip.end)?;
            if skipped.start < bounds.start || skipped.end > bounds.end {
                return Err(CollectError::Invalid);
            }
            match self.segment {
                Some(Segment::Suffix) if skipped.end < bounds.end => {
                    let expected = search_start(self.since_id.as_deref(), &skip.end, &self.end)?;
                    if self.search_start.as_ref() != Some(&expected) {
                        return Err(CollectError::Invalid);
                    }
                }
                Some(Segment::Prefix)
                    if bounds.start < skipped.start && self.search_start.is_none() => {}
                _ => return Err(CollectError::Invalid),
            }
        } else if let Some(start) = &self.search_start {
            let since = self.since_id.as_deref().ok_or(CollectError::Invalid)?;
            if *start != search_start(Some(since), &self.start, &self.end)? {
                return Err(CollectError::Invalid);
            }
        }
        Ok(())
    }

    fn fresh(
        options: &WindowOptions,
        previous: &Object,
        account: &str,
        since: Option<String>,
    ) -> Result<Self, CollectError> {
        let mut scan = Self {
            start: options.start.clone(),
            end: options.end.clone(),
            max_id: since.clone(),
            since_id: since,
            next_token: None,
            page_size: options.page_size.min(options.maximum),
            page_count: 0,
            visited_tokens: Vec::new(),
            recent_ids: Vec::new(),
            wire_start: Some(wire(&options.start, false)?),
            wire_end: Some(wire(&options.end, true)?),
            search_start: None,
            skip: None,
            segment: None,
        };
        if let Some(since) = scan.since_id.as_deref() {
            scan.search_start = Some(search_start(Some(since), &scan.start, &scan.end)?);
        }
        if let (Some(billing_day), Some(coverage)) = (
            options.billing_day_start,
            previous.get("coverage").and_then(Value::as_object),
        ) {
            scan.reuse_coverage(billing_day, coverage, account)?;
        }
        Ok(scan)
    }

    fn reuse_coverage(
        &mut self,
        billing_day: InstantUtc,
        coverage: &Object,
        account: &str,
    ) -> Result<(), CollectError> {
        if coverage.get("complete").and_then(Value::as_bool) != Some(true)
            || coverage.get("account_id").and_then(Value::as_str) != Some(account)
        {
            return Ok(());
        }
        let Some(previous_start) = coverage.get("start").and_then(Value::as_str) else {
            return Ok(());
        };
        let Some(previous_end) = coverage.get("end").and_then(Value::as_str) else {
            return Ok(());
        };
        let Ok(previous) = Bounds::parse(previous_start, previous_end) else {
            return Ok(());
        };
        let current = Bounds::parse(&self.start, &self.end)?;
        let start = previous.start.max(current.start);
        let end = previous.end.min(current.end).min(billing_day);
        if start >= end {
            return Ok(());
        }
        let skip = Skip {
            start: if start == previous.start {
                previous_start.into()
            } else {
                self.start.clone()
            },
            end: if end == previous.end {
                previous_end.into()
            } else if end == current.end {
                self.end.clone()
            } else {
                end.to_rfc3339_opts(SecondsFormat::Secs, true)
            },
        };
        if end < current.end {
            self.segment = Some(Segment::Suffix);
            self.search_start = Some(search_start(
                self.since_id.as_deref(),
                &skip.end,
                &self.end,
            )?);
        } else {
            self.segment = Some(if current.start < start {
                Segment::Prefix
            } else {
                Segment::Done
            });
            self.search_start = None;
        }
        self.skip = Some(skip);
        Ok(())
    }

    fn active_bounds(&self) -> Result<Bounds, CollectError> {
        match (self.segment, &self.skip) {
            (Some(Segment::Suffix), Some(skip)) => Bounds::parse(&skip.end, &self.end),
            (Some(Segment::Prefix), Some(skip)) => Bounds::parse(&self.start, &skip.start),
            (None, None) => Bounds::parse(&self.start, &self.end),
            _ => Err(CollectError::Invalid),
        }
    }

    fn current_token_hash(&self) -> Result<String, CollectError> {
        let hash = sha256(self.next_token.as_deref().unwrap_or(""));
        if self.visited_tokens.len() >= MAX_HISTORY_PAGES || self.visited_tokens.contains(&hash) {
            return Err(CollectError::Invalid);
        }
        Ok(hash)
    }

    fn record_page(
        &mut self,
        recent: Vec<String>,
        current_hash: String,
        token: Option<String>,
    ) -> Result<(), CollectError> {
        let mut known = HashSet::new();
        let mut history: Vec<_> = self
            .recent_ids
            .drain(..)
            .chain(recent)
            .filter(|id| known.insert(id.clone()))
            .collect();
        history.drain(..history.len().saturating_sub(MAX_RECENT_IDS));
        self.recent_ids = history;
        self.visited_tokens.push(current_hash);
        self.page_count += 1;
        self.next_token = token;
        if self.next_token.is_none()
            && let Some(skip) = &self.skip
        {
            if self.segment == Some(Segment::Suffix) && time(&self.start)? < time(&skip.start)? {
                self.segment = Some(Segment::Prefix);
                self.page_count = 0;
                self.visited_tokens.clear();
                self.search_start = None;
            } else {
                self.segment = Some(Segment::Done);
            }
        }
        Ok(())
    }
}

#[derive(Clone, Copy)]
struct Bounds {
    start: InstantUtc,
    end: InstantUtc,
}

impl Bounds {
    fn parse(start: &str, end: &str) -> Result<Self, CollectError> {
        let bounds = Self {
            start: time(start)?,
            end: time(end)?,
        };
        (bounds.start < bounds.end)
            .then_some(bounds)
            .ok_or(CollectError::Invalid)
    }
}

fn optional_id(value: Option<&Value>) -> Result<Option<String>, CollectError> {
    match value {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) if valid_id(value) => Ok(Some(value.clone())),
        _ => Err(CollectError::Invalid),
    }
}

fn decimal(id: &str) -> &str {
    let id = id.trim_start_matches('0');
    if id.is_empty() { "0" } else { id }
}

fn greater(left: &str, right: &str) -> bool {
    left.len() > right.len() || left.len() == right.len() && left > right
}

fn time(raw: &str) -> Result<InstantUtc, CollectError> {
    instant(raw).ok_or(CollectError::Invalid)
}

pub(super) fn wire(raw: &str, upper: bool) -> Result<String, CollectError> {
    let instant = time(raw)?;
    let seconds = instant
        .timestamp()
        .checked_add(i64::from(upper && instant.timestamp_subsec_nanos() != 0))
        .ok_or(CollectError::Invalid)?;
    format_seconds(seconds)
}

fn format_seconds(seconds: i64) -> Result<String, CollectError> {
    InstantUtc::from_timestamp(seconds, 0)
        .map(|instant| instant.to_rfc3339_opts(SecondsFormat::Secs, true))
        .ok_or(CollectError::Invalid)
}

fn search_start(since: Option<&str>, start: &str, end: &str) -> Result<String, CollectError> {
    let lower = wire(start, false)?;
    let Some(id) = since.and_then(|since| since.parse::<u64>().ok()) else {
        return Ok(lower);
    };
    let seconds = (((id >> 22) + X_EPOCH_MILLIS) / 1000) as i64;
    let cutoff = InstantUtc::from_timestamp(seconds, 0).ok_or(CollectError::Invalid)?;
    if cutoff < time(&lower)? || cutoff >= time(&wire(end, true)?)? {
        return Ok(lower);
    }
    format_seconds(seconds)
}

fn project_post(post: &Object, id: &str, timestamp: &str, account: &str) -> Value {
    const FIELDS: &[&str] = &[
        "text",
        "createdAt",
        "author",
        "media",
        "quote",
        "repost",
        "references",
        "urlEntities",
        "mediaAvailability",
        "mediaCoverageComplete",
        "referenceAvailability",
        "referenceCoverageComplete",
    ];
    let mut result: Object = post
        .iter()
        .filter(|(key, _)| FIELDS.contains(&key.as_str()))
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    result.extend([
        ("id".into(), json!(id)),
        ("_fetched_at".into(), json!(timestamp)),
        ("_account_id".into(), json!(account)),
    ]);
    Value::Object(result)
}

fn sha256(text: &str) -> String {
    let mut hash = String::with_capacity(64);
    for byte in digest(&SHA256, text.as_bytes()).as_ref() {
        let _ = write!(hash, "{byte:02x}");
    }
    hash
}

fn valid_hash(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

#[cfg(test)]
#[path = "window/tests.rs"]
mod tests;
