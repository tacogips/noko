use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.SocialWebApple.XAuthorCollection",
        function: "canSearch",
        kind: AdapterKind::Direct { call: can_search },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.XAuthorCollection",
        function: "reusableCoverage",
        kind: AdapterKind::Direct {
            call: reusable_coverage,
        },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.XAuthorCollection",
        function: "savedSince",
        kind: AdapterKind::Direct { call: saved_since },
    },
];

// Exercise the public collector with synthetic responses and count search dispatches.
fn can_search(input: &Value) -> Result<Value, AdapterError> {
    use noko_clock::{FakeClock, InstantUtc};
    use noko_plugin_x_read::{
        account_me::AccountProfile,
        collect::AuthorCollection,
        recent_search::execute::{ReadOutcome, ReadPage, RecentSearchError},
        sdk_reader::ReadPlan,
    };
    use std::time::Duration;
    use tokio::time::Instant;
    use tokio_util::sync::CancellationToken;

    let gate = &input["gate"];
    let flag = |name: &str| {
        gate[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let owner_verified = flag("ownerVerified")?;
    let cursor_valid = flag("cursorPreflight")?;
    let budget_available = flag("budgetAvailable")?;
    let deadline_available = flag("deadlineAvailable")?;
    if !budget_available {
        return Err(AdapterError::Domain(
            "budget exhaustion is outside this collector fixture".into(),
        ));
    }
    let mut config = json!({
        "expectedHandle":"fixture_owner", "authorHandles":["fixture_amber"],
        "start":"2026-10-22T00:00:00+00:00", "end":"2026-10-22T01:00:00+00:00",
        "earliest":"2026-10-14T15:00:00+00:00", "pageSize":25,
        "maxPosts":100,
        "select":{"posts":{"id":true,"text":true,"createdAt":true},"pageInfo":{"nextToken":true}}
    });
    if !cursor_valid {
        config["previous"] = json!({"account_id":"7", "author_query":"from:fixture_amber", "since_id":"50",
            "pending_scan":{"start":"2026-10-22T00:00:00+00:00", "end":"2026-10-22T01:00:00+00:00",
                "since_id":"50", "max_id":"90", "next_token":"opaque", "page_size":0, "page_count":1,
                "visited_tokens":["a".repeat(64)], "recent_ids":["90"],
                "wire_start":"2026-10-22T00:00:00Z", "wire_end":"2026-10-22T01:00:00Z"}});
    }
    let collector = AuthorCollection::parse(&config, 8_000_000)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let clock = FakeClock::new(
        "2026-10-23T00:00:00Z"
            .parse::<InstantUtc>()
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut searched = false;
    runtime.block_on(async {
        let deadline = if deadline_available {
            Instant::now() + Duration::from_secs(5)
        } else {
            Instant::now()
        };
        let _outcome = collector
            .collect_with(
                &clock,
                deadline,
                &CancellationToken::new(),
                async |plan| match plan {
                    ReadPlan::AccountMe(_) => {
                        Ok(ReadOutcome::Page(ReadPage::AccountMe(AccountProfile {
                            id: "7".into(),
                            username: if owner_verified {
                                "fixture_owner"
                            } else {
                                "other"
                            }
                            .into(),
                            name: "Fixture".into(),
                        })))
                        .into()
                    }
                    ReadPlan::RecentSearch(_) => {
                        searched = true;
                        Err(RecentSearchError::Transport).into()
                    }
                    _ => Err(RecentSearchError::Transport).into(),
                },
            )
            .await;
    });
    Ok(json!(searched))
}

// Inspect the suspended scan's runtime-computed skipped interval after a mock
// transport failure. The fixture keeps the requested window's suffix open.
fn reusable_coverage(input: &Value) -> Result<Value, AdapterError> {
    use noko_clock::{FakeClock, InstantUtc};
    use noko_plugin_x_read::{
        account_me::AccountProfile,
        collect::AuthorCollection,
        recent_search::execute::{ReadOutcome, ReadPage, RecentSearchError},
        sdk_reader::ReadPlan,
    };
    use std::time::Duration;
    use tokio::time::Instant;
    use tokio_util::sync::CancellationToken;

    let number = |v: &Value| {
        v.as_str()
            .and_then(|s| s.parse::<i64>().ok())
            .ok_or_else(|| AdapterError::Decode("invalid window endpoint".into()))
    };
    let request_start = number(&input["request"]["start"])?;
    let request_stop = number(&input["request"]["stop"])?;
    let covered_start = number(&input["covered"]["start"])?;
    let covered_stop = number(&input["covered"]["stop"])?;
    let day = number(&input["utcDayStart"])?;
    let example = request_start == 10
        && request_stop == 20
        && covered_start == 5
        && covered_stop == 15
        && [10, 13].contains(&day);
    let standard = request_start == 1_792_627_200
        && request_stop == 1_792_717_200
        && day == 1_792_713_600
        && [
            (1_792_540_800, 1_792_627_200),
            (1_792_627_200, 1_792_670_400),
            (1_792_670_400, 1_792_717_200),
        ]
        .contains(&(covered_start, covered_stop));
    if !example && !standard {
        return Err(AdapterError::Domain("unsupported coverage fixture".into()));
    }
    // Affine mapping preserves interval ordering and anchors the model billing
    // day to the fake clock's real midnight.
    let scale = if example { 60 } else { 1 };
    let offset = if example {
        1_792_713_600 - day * scale
    } else {
        0
    };
    let format_time = |seconds| {
        chrono::DateTime::from_timestamp(seconds, 0)
            .map(|v| v.to_rfc3339())
            .ok_or_else(|| AdapterError::Domain("timestamp".into()))
    };
    let config = json!({"expectedHandle":"fixture_owner", "authorHandles":["fixture_amber"],
        "start":format_time(request_start * scale + offset)?, "end":format_time(request_stop * scale + offset)?,
        "earliest":"2026-10-14T15:00:00+00:00", "pageSize":25, "maxPosts":100,
        "select":{"posts":{"id":true,"text":true,"createdAt":true},"pageInfo":{"nextToken":true}},
        "previous":{"account_id":"7", "author_query":"from:fixture_amber", "coverage":{
            "account_id":"7", "complete":true, "start":format_time(covered_start * scale + offset)?, "end":format_time(covered_stop * scale + offset)?}}});
    let collector = AuthorCollection::parse(&config, 8_000_000)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let clock = FakeClock::new(
        "2026-10-23T02:00:00Z"
            .parse::<InstantUtc>()
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = runtime
        .block_on(collector.collect_with(
            &clock,
            Instant::now() + Duration::from_secs(5),
            &CancellationToken::new(),
            async |plan| {
                match plan {
                    ReadPlan::AccountMe(_) => {
                        Ok(ReadOutcome::Page(ReadPage::AccountMe(AccountProfile {
                            id: "7".into(),
                            username: "fixture_owner".into(),
                            name: "Fixture".into(),
                        })))
                        .into()
                    }
                    _ => Err(RecentSearchError::Transport).into(),
                }
            },
        ))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let skip = &output.payload["checkpoint"]["pending_scan"]["skip"];
    if skip.is_null() {
        return Ok(Value::Null);
    }
    let timestamp = |key: &str| {
        skip[key]
            .as_str()
            .ok_or_else(|| AdapterError::Rust("missing skip timestamp".into()))?
            .parse::<chrono::DateTime<chrono::FixedOffset>>()
            .map(|v| ((v.timestamp() - offset) / scale).to_string())
            .map_err(|e| AdapterError::Rust(e.to_string()))
    };
    Ok(json!({"start":timestamp("start")?, "stop":timestamp("end")?}))
}

// Run one successful, partial, or failed page through the real collector checkpoint.
fn saved_since(input: &Value) -> Result<Value, AdapterError> {
    use noko_clock::{FakeClock, InstantUtc};
    use noko_plugin_x_read::{
        account_me::AccountProfile,
        collect::AuthorCollection,
        recent_search::{
            PageInfo, RecentSearchPage,
            execute::{ReadOutcome, ReadPage, RecentSearchError},
        },
        sdk_reader::ReadPlan,
    };
    use std::time::Duration;
    use tokio::time::Instant;
    use tokio_util::sync::CancellationToken;

    let symbolic = input["previous"] == "old" && input["highWater"] == "new";
    if !symbolic && (input["previous"] != "50" || input["highWater"] != "101") {
        return Err(AdapterError::Domain(
            "watermark fixture supports previous 50 and high-water 101".into(),
        ));
    }
    let finished = input["finished"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("finished".into()))?;
    let failed = input["failed"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("failed".into()))?;
    let config = json!({
        "expectedHandle":"fixture_owner", "authorHandles":["fixture_amber"],
        "start":"2026-10-22T00:00:00+00:00", "end":"2026-10-22T01:00:00+00:00",
        "earliest":"2026-10-14T15:00:00+00:00", "pageSize":25, "maxPosts":100, "maxPages":1,
        "select":{"posts":{"id":true,"text":true,"createdAt":true},"pageInfo":{"nextToken":true}},
        "previous":{"account_id":"7", "author_query":"from:fixture_amber", "since_id":"50"}
    });
    let collector = AuthorCollection::parse(&config, 8_000_000)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let clock = FakeClock::new(
        "2026-10-23T00:00:00Z"
            .parse::<InstantUtc>()
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = runtime.block_on(collector.collect_with(&clock, Instant::now() + Duration::from_secs(5), &CancellationToken::new(), async |plan| {
        match plan {
            ReadPlan::AccountMe(_) => Ok(ReadOutcome::Page(ReadPage::AccountMe(AccountProfile {
                id:"7".into(), username:"fixture_owner".into(), name:"Fixture".into()
            }))).into(),
            ReadPlan::RecentSearch(_) if !failed => Ok(ReadOutcome::Page(ReadPage::RecentSearch(RecentSearchPage {
                posts: vec![json!({"id":"101", "text":"fixture", "createdAt":"2026-10-22T00:30:00Z"})],
                page_info: PageInfo { result_count: 1, next_token: (!finished).then(|| "opaque".into()), previous_token: None, newest_id: None, oldest_id: None },
            }))).into(),
            _ => Err(RecentSearchError::Transport).into(),
        }
    })).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = &output.payload["checkpoint"]["since_id"];
    if symbolic {
        match result.as_str() {
            Some("50") => Ok(json!("old")),
            Some("101") => Ok(json!("new")),
            _ => Err(AdapterError::Rust("unexpected runtime watermark".into())),
        }
    } else {
        Ok(result.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::{can_search, reusable_coverage, saved_since};
    use serde_json::json;

    #[test]
    fn collector_reuses_covered_interval_before_billing_day() {
        for (start, stop, expected) in [
            ("1792540800", "1792627200", serde_json::Value::Null),
            (
                "1792627200",
                "1792670400",
                json!({"start":"1792627200","stop":"1792670400"}),
            ),
            (
                "1792670400",
                "1792717200",
                json!({"start":"1792670400","stop":"1792713600"}),
            ),
        ] {
            let input = json!({"request":{"start":"1792627200","stop":"1792717200"},
                "covered":{"start":start,"stop":stop},"utcDayStart":"1792713600"});
            assert_eq!(
                reusable_coverage(&input).expect("coverage fixture"),
                expected,
                "{input}"
            );
        }
    }

    #[test]
    fn oracle_examples_use_runtime_mappings() {
        for (day, expected) in [
            ("13", json!({"start":"10", "stop":"13"})),
            ("10", serde_json::Value::Null),
        ] {
            let input = json!({"request":{"start":"10","stop":"20"}, "covered":{"start":"5","stop":"15"}, "utcDayStart":day});
            assert_eq!(
                reusable_coverage(&input).expect("example coverage"),
                expected
            );
        }
        for failed in [false, true] {
            let input =
                json!({"previous":"old", "highWater":"new", "finished":true, "failed":failed});
            assert_eq!(
                saved_since(&input).expect("example watermark"),
                json!(if failed { "old" } else { "new" })
            );
        }
    }

    #[test]
    fn collector_watermark_requires_finished_success() {
        for finished in [false, true] {
            for failed in [false, true] {
                let input = json!({"previous":"50", "highWater":"101", "finished":finished, "failed":failed});
                assert_eq!(
                    saved_since(&input).expect("checkpoint fixture"),
                    json!(if finished && !failed { "101" } else { "50" }),
                    "{input}"
                );
            }
        }
    }

    #[test]
    fn collector_search_requires_every_preflight_gate() {
        for bits in 0..8 {
            let input = json!({"gate": {"ownerVerified":bits & 1 != 0,
                "cursorPreflight":bits & 2 != 0, "budgetAvailable":true,
                "deadlineAvailable":bits & 4 != 0}});
            assert_eq!(
                can_search(&input).expect("collector fixture"),
                json!(bits == 7),
                "{input}"
            );
        }
    }
}
