use noko_bot::{
    activity::{ActivityEvent, ActivityKind, ActivityQuery, SqliteActivityStore, reduce},
    ids::{BotId, EpochNo},
};
use noko_clock::{Clock, InstantUtc};
use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
    time::Duration,
};

fn bot_id() -> BotId {
    uuid::Uuid::now_v7().try_into().unwrap()
}
fn epoch(value: u64) -> EpochNo {
    value.try_into().unwrap()
}
fn store(
    path: &std::path::Path,
    clock: Arc<dyn Clock>,
    redactor: noko_redact::Redactor,
) -> SqliteActivityStore {
    SqliteActivityStore::new(
        noko_bot::schema::open(path, &noko_clock::SystemClock).unwrap(),
        clock,
        redactor,
    )
}
fn query(bot_id: BotId, after_sequence: i64, limit: Option<i64>, wait_ms: i64) -> ActivityQuery {
    ActivityQuery {
        bot_id,
        after_sequence,
        limit,
        wait_ms,
    }
}
fn event(bot_id: BotId, seq: i64, kind: ActivityKind) -> ActivityEvent {
    ActivityEvent {
        seq: seq.try_into().unwrap(),
        bot_id,
        epoch: epoch(0),
        kind,
        text: String::new(),
        at: 0,
    }
}
#[test]
fn sequence_starts_at_one_and_is_monotonic() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("activity.sqlite"),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let bot = bot_id();
    let a = journal
        .append(bot, epoch(0), ActivityKind::UserMessage, "one")
        .unwrap();
    let b = journal
        .append(bot, epoch(1), ActivityKind::BotMessage, "two")
        .unwrap();
    let other = journal
        .append(bot_id(), epoch(0), ActivityKind::UserMessage, "other")
        .unwrap();
    assert_eq!(
        (i64::from(a.seq), i64::from(b.seq), i64::from(other.seq)),
        (1, 2, 1)
    );
    assert_eq!(journal.read(query(bot, 0, None, 0)).unwrap(), vec![a, b]);
}
#[test]
fn retention_caps_2000_per_epoch() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("activity.sqlite");
    let journal = store(
        &path,
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let bot = bot_id();
    for _ in 0..2002 {
        journal
            .append(bot, epoch(0), ActivityKind::UserMessage, "x")
            .unwrap();
    }
    journal
        .append(bot, epoch(1), ActivityKind::UserMessage, "other")
        .unwrap();
    let db = noko_bot::schema::open(&path, &noko_clock::SystemClock).unwrap();
    let (count, min): (i64, i64) = db
        .connection()
        .query_row(
            "SELECT count(*), min(seq) FROM activity_events WHERE bot_id=?1 AND epoch=0",
            [bot.to_string()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!((count, min), (2000, 3));
    assert_eq!(journal.read(query(bot, 2002, None, 0)).unwrap().len(), 1);
}
#[test]
fn text_truncated_at_8192_on_char_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("activity.sqlite"),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let result = journal
        .append(
            bot_id(),
            epoch(0),
            ActivityKind::UserMessage,
            &format!("a{}", "é".repeat(5000)),
        )
        .unwrap();
    assert_eq!(result.text.len(), 8191);
    assert!(result.text.is_char_boundary(result.text.len()));
}
struct AdvancingClock(Mutex<InstantUtc>);
impl Clock for AdvancingClock {
    fn now(&self) -> InstantUtc {
        *self.0.lock().unwrap()
    }
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        *self.0.lock().unwrap() += duration;
        Box::pin(async {})
    }
    fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        *self.0.lock().unwrap() = deadline;
        Box::pin(async {})
    }
}
#[test]
fn query_clamps_limit_and_wait() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(AdvancingClock(Mutex::new(noko_clock::SystemClock.now())));
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("activity.sqlite"),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let bot = bot_id();
    for _ in 0..501 {
        journal
            .append(bot, epoch(0), ActivityKind::BotMessage, "x")
            .unwrap();
    }
    assert_eq!(journal.read(query(bot, -10, Some(0), -1)).unwrap().len(), 1);
    assert_eq!(journal.read(query(bot, 0, None, 0)).unwrap().len(), 200);
    assert_eq!(
        journal.read(query(bot, 0, Some(900), 0)).unwrap().len(),
        500
    );
}
#[test]
fn reducer_caps_200_tool_calls_including_nonterminal() {
    let bot = bot_id();
    let mut events = vec![event(
        bot,
        1,
        ActivityKind::ToolCallStarted {
            call_id: "active".into(),
        },
    )];
    for i in 0..220 {
        events.push(event(
            bot,
            i + 2,
            ActivityKind::ToolCallFinished {
                call_id: format!("done-{i}"),
                status: "success".into(),
            },
        ));
    }
    let state = reduce(&events);
    assert_eq!(state.tool_calls.len(), 200);
    assert!(
        state
            .tool_calls
            .iter()
            .any(|call| call.call_id == "active" && call.status == "running")
    );
    assert!(
        state
            .tool_calls
            .iter()
            .any(|call| call.call_id == "done-219")
    );
}
#[test]
fn reducer_never_downgrades_terminal() {
    let bot = bot_id();
    let events = vec![
        event(
            bot,
            1,
            ActivityKind::ToolCallStarted {
                call_id: "call".into(),
            },
        ),
        event(
            bot,
            2,
            ActivityKind::ToolCallFinished {
                call_id: "call".into(),
                status: "success".into(),
            },
        ),
        event(
            bot,
            3,
            ActivityKind::ToolCallStarted {
                call_id: "call".into(),
            },
        ),
        event(
            bot,
            4,
            ActivityKind::ToolCallFinished {
                call_id: "call".into(),
                status: "failure".into(),
            },
        ),
    ];
    assert_eq!(reduce(&events).tool_calls[0].status, "success");
}
#[test]
fn activity_text_redacted() {
    let dir = tempfile::tempdir().unwrap();
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("synthetic-secret");
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("activity.sqlite"),
        Arc::new(noko_clock::SystemClock),
        redactor,
    );
    let bot = bot_id();
    let result = journal
        .append(
            bot,
            epoch(0),
            ActivityKind::UserMessage,
            "value synthetic-secret",
        )
        .unwrap();
    assert_eq!(result.text, "value [REDACTED]");
    assert_eq!(
        journal.read(query(bot, 0, None, 0)).unwrap()[0].text,
        result.text
    );
}

#[test]
fn system_clock_wait_works_without_runtime() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private/activity.sqlite"),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let started = std::time::Instant::now();
    assert!(
        journal
            .read(query(bot_id(), 0, None, 10))
            .unwrap()
            .is_empty()
    );
    assert!(started.elapsed() >= Duration::from_millis(10));
}

#[test]
fn injected_clock_wait_works_inside_and_outside_runtime() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(AdvancingClock(Mutex::new(noko_clock::SystemClock.now())));
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private/activity.sqlite"),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let start = clock.now();
    assert!(
        journal
            .read(query(bot_id(), 0, None, 100))
            .unwrap()
            .is_empty()
    );
    assert_eq!((clock.now() - start).num_milliseconds(), 100);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .unwrap();
    runtime.block_on(async {
        let start = clock.now();
        assert!(
            journal
                .read(query(bot_id(), 0, None, 100))
                .unwrap()
                .is_empty()
        );
        assert_eq!((clock.now() - start).num_milliseconds(), 100);
    });
}

#[test]
fn stored_kind_fields_are_bounded_on_character_boundaries() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private/activity.sqlite"),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let bot = bot_id();
    let event = journal
        .append(
            bot,
            epoch(0),
            ActivityKind::ToolCallFinished {
                call_id: "é".repeat(1000),
                status: "é".repeat(100),
            },
            "",
        )
        .unwrap();
    match event.kind {
        ActivityKind::ToolCallFinished { call_id, status } => {
            assert_eq!(call_id.len(), 1024);
            assert_eq!(status.len(), 128);
        }
        _ => panic!("wrong kind"),
    }
    let event = journal
        .append(
            bot,
            epoch(0),
            ActivityKind::DroneReceipt {
                drone_id: "é".repeat(1000),
                status: "é".repeat(100),
            },
            "",
        )
        .unwrap();
    match event.kind {
        ActivityKind::DroneReceipt { drone_id, status } => {
            assert_eq!(drone_id.len(), 1024);
            assert_eq!(status.len(), 128);
        }
        _ => panic!("wrong kind"),
    }
}

#[test]
fn persisted_state_is_compact_and_never_restarts_evicted_terminal_call() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/activity.sqlite");
    let journal = store(
        &path,
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let bot = bot_id();
    let snapshot = || {
        let db = noko_bot::schema::open(&path, &noko_clock::SystemClock).unwrap();
        db.connection().query_row("SELECT (SELECT COALESCE(SUM(length(kind_json)+length(text)),0) FROM activity_events WHERE bot_id=?1), (SELECT COALESCE(SUM(length(state_json)),0) FROM activity_states WHERE bot_id=?1), (SELECT COALESCE(SUM(length(call_id)),0) FROM activity_tool_calls WHERE bot_id=?1)", [bot.to_string()], |r| Ok((r.get::<_, i64>(0)?,r.get::<_, i64>(1)?,r.get::<_, i64>(2)?))).unwrap()
    };
    let mut halfway = (0, 0, 0);
    for i in 0..4000 {
        journal
            .append(
                bot,
                epoch(0),
                ActivityKind::ToolCallFinished {
                    call_id: format!("call-{i}"),
                    status: "success".into(),
                },
                "",
            )
            .unwrap();
        if i == 1999 {
            halfway = snapshot();
        }
    }
    let full = snapshot();
    assert!(full.0 <= halfway.0 + 4000);
    assert!(full.1 <= halfway.1 + 400);
    assert!(full.2 <= halfway.2 + 2000);
    journal
        .append(
            bot,
            epoch(0),
            ActivityKind::ToolCallStarted {
                call_id: "call-2000".into(),
            },
            "",
        )
        .unwrap();
    let db = noko_bot::schema::open(&path, &noko_clock::SystemClock).unwrap();
    let (rows, event_bytes): (i64, i64) = db.connection().query_row("SELECT COUNT(*), SUM(length(kind_json)+length(text)) FROM activity_events WHERE bot_id=?1", [bot.to_string()], |r| Ok((r.get(0)?,r.get(1)?))).unwrap();
    let (state_rows, state_json): (i64, String) = db
        .connection()
        .query_row(
            "SELECT count(*), state_json FROM activity_states WHERE bot_id=?1 AND epoch=0",
            [bot.to_string()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(rows, 2000);
    let (call_rows, call_bytes): (i64, i64) = db
        .connection()
        .query_row(
            "SELECT COUNT(*), SUM(length(call_id)) FROM activity_tool_calls WHERE bot_id=?1",
            [bot.to_string()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(call_rows, 2000);
    assert!(call_bytes < 20_000);
    assert!(event_bytes < 200_000, "event payload bytes: {event_bytes}");
    assert_eq!(state_rows, 1);
    assert!(state_json.len() < 20_000);
    let state: noko_bot::activity::SessionState = serde_json::from_str(&state_json).unwrap();
    assert_eq!(state.tool_calls.len(), 200);
    assert!(!state.tool_calls.iter().any(|c| c.call_id == "call-2000"));
}

#[test]
fn needs_you_activity_round_trips_as_a_distinct_kind() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("activity.sqlite"),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let bot = bot_id();
    journal
        .append(
            bot,
            epoch(0),
            ActivityKind::NeedsYou,
            "Permission requested",
        )
        .unwrap();
    let events = journal.read(query(bot, 0, None, 0)).unwrap();
    assert_eq!(events[0].kind, ActivityKind::NeedsYou);
    assert_eq!(events[0].text, "Permission requested");
}
