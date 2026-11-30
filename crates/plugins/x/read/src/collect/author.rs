//! Orchestrate bounded searches over verified account, author shards, and samples.

mod options;
mod sampling;
mod window;

use std::{
    collections::{BTreeMap, HashSet},
    time::Duration,
};

use chrono::SecondsFormat;
use noko_clock::{Clock, InstantUtc};
use serde_json::{Map, Value, json};
use tokio::time::{Instant, sleep_until};
use tokio_util::sync::CancellationToken;

use crate::{
    graphql_read::Projection,
    post_details::valid_id,
    recent_search::{
        RecentSearchRequest,
        execute::{ReadOutcome, ReadPage, ReadReport},
    },
    sdk_reader::{AccountMePlan, ReadPlan, RecentSearchPlan, search_projection},
};

use super::{
    CollectError, MAX_OUTPUT_BYTES, MAX_POST_BYTES, call, check_cancel, diagnostics, encoded_len,
    read_code, remaining_policy,
};
use options::{AuthorOptions, parse_instant, query};
use sampling::{SamplingState, SamplingWindow, day, draw_value};
use window::{CollectionWindow, WindowOptions, wire};

const SEARCH_END_LAG: Duration = Duration::from_secs(11);

/// A default-mode author collection turn prepared from one bounded configuration.
pub struct AuthorCollection {
    options: AuthorOptions,
    projection: Projection,
    output_budget: usize,
    sampling: Option<SamplingState>,
}

/// Author collection output and the read ordinals eligible for author cache commits.
pub struct AuthorCollectionOutput {
    pub payload: Value,
    pub accepted_reads: Vec<usize>,
}

impl AuthorCollection {
    /// Validate author options, output budget, projection and persisted sampling state.
    pub fn parse(config: &Value, output_budget: usize) -> Result<Self, CollectError> {
        if !(1..=MAX_OUTPUT_BYTES).contains(&output_budget) {
            return Err(CollectError::Invalid);
        }
        let options = AuthorOptions::parse(config)?;
        let projection =
            search_projection(&options.selection).map_err(|_| CollectError::Invalid)?;
        let sampling = options
            .author_daily_post_threshold
            .is_some()
            .then(|| SamplingState::new(&options))
            .transpose()?;
        Ok(Self {
            options,
            projection,
            output_budget,
            sampling,
        })
    }

    /// A fresh account read is required before searching any shard or sample.
    pub async fn collect_with(
        self,
        clock: &dyn Clock,
        deadline: Instant,
        cancel: &CancellationToken,
        mut read: impl AsyncFnMut(ReadPlan) -> ReadReport,
    ) -> Result<AuthorCollectionOutput, CollectError> {
        check_cancel(cancel)?;
        let now = clock.now();
        if parse_instant(&self.options.end)? > now {
            return Err(CollectError::Invalid);
        }
        let options = &self.options;
        let mut sampling = self.sampling;
        let mut probabilities = options.author_sampling.clone().unwrap_or_default();
        if let Some(state) = &sampling {
            for (handle, entry) in &state.auto {
                probabilities
                    .entry(handle.clone())
                    .or_insert(entry.probability);
            }
        }
        let (regular, samples) = split_handles(&options.handles, &probabilities);
        let mut regular_options = options.clone();
        regular_options.handles = regular;
        let groups = if regular_options.handles.is_empty() {
            Vec::new()
        } else {
            regular_options.groups()
        };
        if let Some(state) = &mut sampling {
            state.retain_pending(&groups.iter().map(|group| query(group)).collect::<Vec<_>>());
        }
        let mut previous = options.previous.clone();
        previous.remove("author_sampling");

        let policy = remaining_policy(deadline)?;
        let owner = call(
            ReadPlan::AccountMe(AccountMePlan { policy }),
            deadline,
            cancel,
            &mut read,
        )
        .await?;
        let Ok(ReadOutcome::Page(ReadPage::AccountMe(owner_profile))) = &owner.result else {
            return Err(CollectError::OwnerRead(read_code(&owner)));
        };
        if !valid_id(&owner_profile.id)
            || !owner_profile
                .username
                .eq_ignore_ascii_case(&options.expected)
        {
            return Err(CollectError::AccountMismatch);
        }
        let account = &owner_profile.id;
        let billing_day = now
            .date_naive()
            .and_hms_opt(0, 0, 0)
            .ok_or(CollectError::Invalid)?
            .and_utc();
        let mut regular_windows =
            build_windows(&regular_options, &groups, &previous, account, billing_day)?;
        let (mut sample_metadata, sample_windows) = prepare_samples(
            options,
            &samples,
            &probabilities,
            sampling.as_ref(),
            account,
        )?;

        let mut turn = ReadTurn {
            clock,
            deadline,
            cancel,
            read,
            projection: &self.projection,
            failures: Vec::new(),
            requests: 1,
            accepted_reads: Vec::new(),
        };
        let mut posts = Vec::new();
        let mut checkpoints = Map::new();
        for (index, shard) in regular_windows.iter_mut().enumerate() {
            let Shard {
                options,
                handles,
                window,
            } = shard;
            if options.fresh
                && window.checkpoint.contains_key("pending_scan")
                && parse_instant(&window.end)? < parse_instant(&options.end)?
                && let Some(head_posts) = turn.read_head(window, options, index).await?
            {
                posts.extend(head_posts);
            }
            let had_pending = window.checkpoint.contains_key("pending_scan");
            let success = turn
                .read_window(window, options.max_pages, index, "page")
                .await?;
            let checkpoint = window.result(&timestamp(clock.now()))?;
            update_sampling(
                &mut sampling,
                window,
                &checkpoint,
                handles,
                had_pending,
                false,
                success,
            )?;
            posts.append(&mut window.posts);
            checkpoints.insert(index.to_string(), Value::Object(checkpoint));
        }

        let sampled_group_count = sample_windows.len();
        for (index, (handles, mut window)) in sample_windows.into_iter().enumerate() {
            let success = turn.read_window(&mut window, 1, index, "sampled").await?;
            let checkpoint = window.result(&timestamp(clock.now()))?;
            update_sampling(
                &mut sampling,
                &window,
                &checkpoint,
                &handles,
                false,
                true,
                success,
            )?;
            for handle in &handles {
                let key = handle.to_ascii_lowercase();
                if let Some(row) = sample_metadata.get_mut(&key) {
                    let count = window
                        .posts
                        .iter()
                        .filter(|post| {
                            post["author"]["username"]
                                .as_str()
                                .is_some_and(|name| name.eq_ignore_ascii_case(handle))
                        })
                        .count();
                    row["fetchedCount"] = json!(count);
                    row["truncated"] = json!(window.cursor().is_some());
                }
            }
            posts.append(&mut window.posts);
        }
        check_cancel(cancel)?;
        let mut seen = HashSet::new();
        posts.retain(|post| {
            post["id"]
                .as_str()
                .is_some_and(|id| !id.is_empty() && seen.insert(id.to_owned()))
        });
        if posts.len() > options.maximum + options.page_size * sampled_group_count
            || encoded_len(&posts)? > MAX_POST_BYTES
        {
            return Err(CollectError::Invalid);
        }
        let mut checkpoint = combined_checkpoint(
            &regular_options,
            account,
            &previous,
            checkpoints,
            clock.now(),
        )?;
        if let Some(state) = sampling {
            checkpoint["author_sampling"] = state.to_json();
        }
        let complete = checkpoint["coverage"]["complete"] == true;
        let mut output = json!({
            "posts": posts, "checkpoint": checkpoint, "complete": complete, "failures": turn.failures
        });
        if options.author_sampling.is_some() || options.author_daily_post_threshold.is_some() {
            output["sampling"] = json!({
                "version": 1, "threshold": options.author_daily_post_threshold,
                "day": day(&options.end, options.timezone)?,
                "handles": sample_metadata.into_values().collect::<Vec<_>>(),
            });
        }
        if encoded_len(&output)? > self.output_budget {
            return Err(CollectError::Invalid);
        }
        Ok(AuthorCollectionOutput {
            payload: output,
            accepted_reads: turn.accepted_reads,
        })
    }
}

struct Shard<'a> {
    options: AuthorOptions,
    handles: &'a [String],
    window: CollectionWindow,
}

fn build_windows<'a>(
    options: &AuthorOptions,
    groups: &'a [Vec<String>],
    previous: &Map<String, Value>,
    account: &str,
    billing_day: InstantUtc,
) -> Result<Vec<Shard<'a>>, CollectError> {
    let previous_shards = previous
        .get("author_scope")
        .and_then(Value::as_str)
        .filter(|scope| *scope == options.scope())
        .and_then(|_| previous.get("author_shards").and_then(Value::as_object));
    groups
        .iter()
        .enumerate()
        .map(|(index, handles)| {
            let mut child = options.clone();
            child.handles.clone_from(handles);
            child.maximum /= groups.len();
            if let Some(settings) = child
                .signature_context
                .get_mut("settings")
                .and_then(Value::as_object_mut)
            {
                settings.insert("author_handles".to_owned(), json!(handles));
                if groups.len() > 1 {
                    settings.insert("max_posts".to_owned(), json!(child.maximum));
                }
            }
            if child.maximum < 5 || (child.fresh && child.maximum < 2 * child.page_size) {
                return Err(CollectError::Invalid);
            }
            let child_previous = if groups.len() == 1 {
                previous.clone()
            } else {
                previous_shards
                    .and_then(|shards| shards.get(&index.to_string()))
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default()
            };
            let window = CollectionWindow::new(
                window_options(&child, Some(billing_day)),
                query(handles),
                account.to_owned(),
                child_previous,
            )?;
            if child.fresh
                && window.checkpoint.contains_key("pending_scan")
                && parse_instant(&window.end)? < parse_instant(&child.end)?
                && child.maximum < window.size() + child.page_size
            {
                return Err(CollectError::Invalid);
            }
            Ok(Shard {
                options: child,
                handles,
                window,
            })
        })
        .collect()
}

fn window_options(options: &AuthorOptions, billing_day_start: Option<InstantUtc>) -> WindowOptions {
    WindowOptions {
        expected: options.expected.clone(),
        start: options.start.clone(),
        end: options.end.clone(),
        earliest: options.earliest.clone(),
        bounded: options.bounded,
        maximum: options.maximum,
        page_size: options.page_size,
        depth_identity: options.depth_identity(),
        billing_day_start,
    }
}

fn split_handles(
    handles: &[String],
    probabilities: &BTreeMap<String, f64>,
) -> (Vec<String>, Vec<String>) {
    handles
        .iter()
        .cloned()
        .partition(|handle| !probabilities.contains_key(&handle.to_ascii_lowercase()))
}

type SampleTurn = (
    BTreeMap<String, Value>,
    Vec<(Vec<String>, CollectionWindow)>,
);

fn prepare_samples(
    options: &AuthorOptions,
    handles: &[String],
    probabilities: &BTreeMap<String, f64>,
    state: Option<&SamplingState>,
    account: &str,
) -> Result<SampleTurn, CollectError> {
    let mut metadata = BTreeMap::new();
    let mut sampled_options = options.clone();
    sampled_options.handles.clear();
    sampled_options.fresh = false;
    sampled_options.maximum = options.page_size;
    for handle in handles {
        let key = handle.to_ascii_lowercase();
        let Some(probability) = probabilities.get(&key).copied() else {
            continue;
        };
        let drawn = probability >= 1.0
            || (probability > 0.0 && draw_value(&key, &options.end)? < probability);
        if drawn {
            sampled_options.handles.push(handle.clone());
        }
        let explicit = options
            .author_sampling
            .as_ref()
            .is_some_and(|values| values.contains_key(&key));
        let volume = state.and_then(|state| state.volume(&key));
        metadata.insert(
            key.clone(),
            json!({
                "handle": key, "source": if explicit {"explicit"} else {"auto"},
                "probability": probability, "observedDailyVolume": volume,
                "status": if drawn {"drawn"} else {"skipped"}, "fetchedCount":0, "truncated":false,
            }),
        );
    }
    let groups = if sampled_options.handles.is_empty() {
        Vec::new()
    } else {
        sampled_options.groups()
    };
    let windows = groups
        .into_iter()
        .map(|handles| {
            let window = CollectionWindow::new(
                window_options(&sampled_options, None),
                query(&handles),
                account.to_owned(),
                Map::new(),
            )?;
            Ok((handles, window))
        })
        .collect::<Result<_, CollectError>>()?;
    Ok((metadata, windows))
}

fn update_sampling(
    sampling: &mut Option<SamplingState>,
    window: &CollectionWindow,
    checkpoint: &Map<String, Value>,
    handles: &[String],
    had_pending_scan: bool,
    sampled: bool,
    success: bool,
) -> Result<(), CollectError> {
    if let Some(state) = sampling {
        state.apply(SamplingWindow {
            start: &window.start,
            end: &window.end,
            query: &window.query,
            options_end: &window.options.end,
            handles,
            posts: &window.posts,
            had_pending_scan,
            has_pending_scan: checkpoint.contains_key("pending_scan"),
            complete: checkpoint
                .get("coverage")
                .is_some_and(|value| value["complete"] == true),
            truncated: window.cursor().is_some(),
            sampled,
            success,
        })?;
    }
    Ok(())
}

fn combined_checkpoint(
    options: &AuthorOptions,
    account: &str,
    previous: &Map<String, Value>,
    mut checkpoints: Map<String, Value>,
    now: InstantUtc,
) -> Result<Value, CollectError> {
    if let Some(single) = (checkpoints.len() == 1)
        .then(|| checkpoints.remove("0"))
        .flatten()
    {
        return Ok(single);
    }
    let expected = options.expected.to_ascii_lowercase();
    let mut start = None;
    let mut end = None;
    let mut page_count = 0;
    let mut scan_page_count = 0;
    let mut complete = true;
    for child in checkpoints.values() {
        page_count += child["page_count"].as_u64().unwrap_or_default();
        scan_page_count += child["scan_page_count"].as_u64().unwrap_or_default();
        complete &= child["coverage"]["complete"] == true;
        let first = covered_bound(child, "start")?;
        let last = covered_bound(child, "end")?;
        if start.is_none_or(|(time, _)| first.0 > time) {
            start = Some(first);
        }
        if end.is_none_or(|(time, _)| last.0 < time) {
            end = Some(last);
        }
    }
    let coverage = json!({
        "version":1, "account_id":account, "expected_handle":expected,
        "start":start.map_or(options.start.as_str(), |(_, raw)| raw),
        "end":end.map_or(options.end.as_str(), |(_, raw)| raw), "complete":complete
    });
    let mut result = json!({
        "account_id":account, "expected_handle":options.expected, "checked_at":timestamp(now),
        "coverage":coverage,
    });
    if checkpoints.is_empty() {
        result["author_query"] = json!("");
    } else {
        result["author_scope"] = json!(options.scope());
        result["author_shards"] = json!(checkpoints);
        result["page_count"] = json!(page_count);
        result["scan_page_count"] = json!(scan_page_count);
        if !complete {
            result["pending_scan"] = json!({"author_shards":true});
            result["scan_stop_reason"] = json!("author-shard-pending");
        }
        if let Some(key) = previous.get("config_key") {
            result["config_key"] = key.clone();
        }
    }
    Ok(result)
}

fn covered_bound<'a>(child: &'a Value, field: &str) -> Result<(InstantUtc, &'a str), CollectError> {
    let raw = child["coverage"][field]
        .as_str()
        .ok_or(CollectError::Invalid)?;
    Ok((parse_instant(raw)?, raw))
}

struct ReadTurn<'a, R> {
    clock: &'a dyn Clock,
    deadline: Instant,
    cancel: &'a CancellationToken,
    read: R,
    projection: &'a Projection,
    failures: Vec<Value>,
    requests: usize,
    accepted_reads: Vec<usize>,
}

impl<R: AsyncFnMut(ReadPlan) -> ReadReport> ReadTurn<'_, R> {
    async fn read_window(
        &mut self,
        window: &mut CollectionWindow,
        max_pages: usize,
        shard: usize,
        stage: &'static str,
    ) -> Result<bool, CollectError> {
        while window.pages < max_pages
            && window.needs_request()
            && window.options.maximum.saturating_sub(window.fetched) >= window.size()
        {
            check_cancel(self.cancel)?;
            let mut failure = json!({"shard":shard, "stage":stage, "code":"page-unavailable"});
            match self.read_page(window).await {
                Ok(report) => {
                    if let Ok(ReadOutcome::Page(page @ ReadPage::RecentSearch(_))) = report.result {
                        if let Ok(projected) = self.projection.project(page)
                            && let Some(page) = projected["data"]["searchPosts"].as_object()
                            && window.accept(page, &timestamp(self.clock.now())).is_ok()
                        {
                            self.accepted_reads.push(self.requests);
                            continue;
                        }
                    } else {
                        failure["diagnostics"] = diagnostics(&report);
                    }
                }
                Err(CollectError::Cancelled) => return Err(CollectError::Cancelled),
                Err(CollectError::TimedOut) => {
                    failure["diagnostics"] = json!({"code":"NETWORK_FAILURE"})
                }
                Err(_) => {}
            }
            window.failed = true;
            self.failures.push(failure);
            return Ok(false);
        }
        Ok(true)
    }

    async fn read_page(&mut self, window: &CollectionWindow) -> Result<ReadReport, CollectError> {
        let arguments = window.arguments()?;
        let wire_end = parse_instant(&wire(&window.end, true)?)?;
        let future = wire_end.signed_duration_since(self.clock.now());
        if future > chrono::Duration::seconds(1) {
            return Err(CollectError::Invalid);
        }
        let lag = chrono::Duration::from_std(SEARCH_END_LAG).map_err(|_| CollectError::Invalid)?;
        if let Ok(delay) = (future + lag).to_std()
            && !delay.is_zero()
        {
            let wake = Instant::now() + delay;
            if wake >= self.deadline {
                return Err(CollectError::TimedOut);
            }
            tokio::select! {
                biased;
                () = self.cancel.cancelled() => return Err(CollectError::Cancelled),
                () = sleep_until(self.deadline) => return Err(CollectError::TimedOut),
                () = self.clock.sleep(delay) => {}
            }
        }
        let policy = remaining_policy(self.deadline)?;
        let request =
            RecentSearchRequest::for_collection(&arguments, self.projection.post_fields())
                .map_err(|_| CollectError::Invalid)?;
        self.requests += 1;
        call(
            ReadPlan::RecentSearch(RecentSearchPlan { request, policy }),
            self.deadline,
            self.cancel,
            &mut self.read,
        )
        .await
    }

    async fn read_head(
        &mut self,
        window: &mut CollectionWindow,
        options: &AuthorOptions,
        shard: usize,
    ) -> Result<Option<Vec<Value>>, CollectError> {
        let signature = options.head_signature(&window.account, &window.checkpoint, &window.end)?;
        let receipt = window
            .checkpoint
            .get("fresh_head_receipt")
            .and_then(Value::as_object);
        if options.closed(self.clock.now())
            && let Some(receipt) = receipt
            && receipt.get("version").and_then(Value::as_u64) == Some(1)
            && receipt.get("signature").and_then(Value::as_str) == Some(&signature)
            && let Some(status @ ("complete" | "partial")) =
                receipt.get("status").and_then(Value::as_str)
            && let Some(returned) = receipt
                .get("returned_count")
                .and_then(Value::as_u64)
                .filter(|count| *count <= 100)
        {
            window.checkpoint.insert(
                "fresh_head".to_owned(),
                json!({
                    "status":status, "page_count":0, "accepted_count":0, "reused":true,
                    "prior_accepted_count":returned
                }),
            );
            return Ok(None);
        }
        let mut head_options = window.options.clone();
        head_options.start.clone_from(&window.end);
        head_options.maximum = head_options.page_size;
        let mut previous = Map::from_iter([
            ("account_id".to_owned(), json!(window.account)),
            ("author_query".to_owned(), json!(window.query)),
            (
                "since_id".to_owned(),
                window
                    .checkpoint
                    .get("since_id")
                    .cloned()
                    .unwrap_or(Value::Null),
            ),
        ]);
        if let Some(depth) = head_options.depth_identity {
            previous.insert("reference_depth".to_owned(), json!(depth));
        }
        let mut head = CollectionWindow::new(
            head_options,
            window.query.clone(),
            window.account.clone(),
            previous,
        )?;
        let success = self.read_window(&mut head, 1, shard, "head").await?;
        let status = if !success {
            "failed"
        } else if head.cursor().is_none() {
            "complete"
        } else {
            "partial"
        };
        window.checkpoint.insert(
            "fresh_head".to_owned(),
            json!({
                "status":status, "page_count":head.pages, "accepted_count":head.posts.len()
            }),
        );
        if success && options.closed(self.clock.now()) {
            window.checkpoint.insert("fresh_head_receipt".to_owned(), json!({
                "version":1, "signature":signature, "status":status, "returned_count":head.posts.len()
            }));
        }
        Ok(Some(head.posts))
    }
}

fn timestamp(now: InstantUtc) -> String {
    now.to_rfc3339_opts(SecondsFormat::Secs, true)
}
