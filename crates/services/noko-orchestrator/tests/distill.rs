use std::sync::Arc;

use noko_bot::{
    activity::{ActivityKind, ActivityQuery, SqliteActivityStore},
    ids::BotId,
    jobs::SqliteJobLedger,
};
use noko_clock::SystemClock;
use noko_knowledge::{
    KnowledgeStore, NoteCategory, NoteId, Provenance, SqliteKnowledgeStore, UpsertNote,
};
use noko_orchestrator::{
    db,
    distill::Distiller,
    ids::ThreadRef,
    knowledge_bot::{ResearchThreadStore, ThreadClosedHook, TurnRole},
    launcher::{TurnKind, testing::ScriptedTurnRunner},
};
use noko_redact::Redactor;
use noko_tasks::TopicId;
use serde_json::{Value, json};

struct Noop;
impl ThreadClosedHook for Noop {
    fn thread_closed(&self, _: ThreadRef, _: NoteId) {}
}

struct Fixture {
    _dir: tempfile::TempDir,
    threads: Arc<ResearchThreadStore>,
    knowledge: Arc<SqliteKnowledgeStore>,
    turns: Arc<ScriptedTurnRunner>,
    db_path: std::path::PathBuf,
    bot_path: std::path::PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let root_path = dir.path().canonicalize().unwrap();
        let db_path = root_path.join("private/orchestrator.db");
        let clock = Arc::new(SystemClock);
        let threads = ResearchThreadStore::new(
            db::open(&db_path, clock.as_ref()).unwrap(),
            clock.clone(),
            Redactor::new(),
        )
        .unwrap();
        let knowledge = SqliteKnowledgeStore::open(
            root_path.join("knowledge.db"),
            noko_fsafe::Root::open(&root_path, true, None).unwrap(),
            Redactor::new(),
            clock,
        )
        .unwrap();
        Self {
            _dir: dir,
            threads: Arc::new(threads),
            knowledge: Arc::new(knowledge),
            turns: Arc::new(ScriptedTurnRunner::default()),
            db_path,
            bot_path: root_path.join("bot/bot.db"),
        }
    }
    fn distiller(&self) -> Arc<Distiller> {
        Distiller::new(
            db::open(&self.db_path, &SystemClock).unwrap(),
            self.threads.clone(),
            self.knowledge.clone(),
            self.turns.clone(),
            Redactor::new(),
        )
        .unwrap()
    }
    fn thread(&self) -> (ThreadRef, NoteId) {
        let topic = TopicId::new("topic:alpha").unwrap();
        let thread = self.threads.create(&topic).unwrap();
        self.threads
            .append(thread, TurnRole::User, "research transcript", &[], None)
            .unwrap();
        let note = self
            .threads
            .close(thread, self.knowledge.as_ref(), &Noop)
            .unwrap();
        (thread, note)
    }
    fn script(&self, value: Value) {
        self.turns.results.lock().unwrap().push_back(Ok(value));
    }
    fn seed(&self, provenance: Provenance) -> noko_knowledge::NoteRecord {
        self.knowledge
            .upsert_note(UpsertNote {
                id: None,
                library: "research".into(),
                notebook: "book".into(),
                body_markdown: "# Useful Insight\nOriginal".into(),
                provenance,
                tags: vec![],
                topic: Some("topic:alpha".into()),
                expected_revision: None,
                actor: provenance,
                human_override: false,
            })
            .unwrap()
    }
}
fn proposal() -> Value {
    json!({"title":"Useful Insight", "notebook":"book", "body_markdown":"# Useful Insight\nDistilled finding", "tags":[]})
}
fn answer() -> Value {
    json!({"proposals":[proposal()]})
}

#[tokio::test]
async fn distill_updates_existing_ai_note_by_key() {
    let f = Fixture::new();
    let existing = f.seed(Provenance::Ai);
    let (thread, source) = f.thread();
    f.script(answer());
    let counts = f.distiller().distill(thread, source).await.unwrap();
    assert_eq!(counts.updated, 1);
    let after = f.knowledge.get_note(existing.id).unwrap().unwrap();
    assert_eq!(after.revision, existing.revision + 1);
    assert!(after.body_markdown.contains("Distilled finding"));
}

#[tokio::test]
async fn distill_skips_human_note() {
    let f = Fixture::new();
    let existing = f.seed(Provenance::Human);
    let (thread, source) = f.thread();
    f.script(answer());
    let counts = f.distiller().distill(thread, source).await.unwrap();
    assert_eq!(counts.skipped, 1);
    assert_eq!(f.knowledge.get_note(existing.id).unwrap(), Some(existing));
}

#[tokio::test]
async fn distill_creates_new_with_derived_from() {
    let f = Fixture::new();
    let (thread, source) = f.thread();
    f.script(answer());
    let counts = f.distiller().distill(thread, source).await.unwrap();
    assert_eq!(counts.created, 1);
    let note = f
        .knowledge
        .list_notes()
        .unwrap()
        .into_iter()
        .find(|n| n.category == NoteCategory::Knowledge)
        .unwrap();
    assert_eq!(note.provenance, Provenance::Ai);
    assert!(
        f.knowledge
            .list_note_links(note.id)
            .unwrap()
            .iter()
            .any(|l| l.dst == source && l.kind == "derived-from")
    );
}

#[tokio::test]
async fn distill_rerun_idempotent_via_ledger() {
    let f = Fixture::new();
    let (thread, source) = f.thread();
    f.script(answer());
    f.script(answer());
    let d = f.distiller();
    assert_eq!(d.distill(thread, source).await.unwrap().created, 1);
    let note = f
        .knowledge
        .list_notes()
        .unwrap()
        .into_iter()
        .find(|n| n.category == NoteCategory::Knowledge)
        .unwrap();
    let counts = d.distill(thread, source).await.unwrap();
    assert_eq!(counts.created + counts.updated, 0);
    assert_eq!(f.knowledge.get_note(note.id).unwrap(), Some(note));
}

#[tokio::test]
async fn distill_proposals_validated_and_capped() {
    let f = Fixture::new();
    let (thread, source) = f.thread();
    f.script(json!({"proposals":vec![proposal(); 9]}));
    assert!(f.distiller().distill(thread, source).await.is_err());
    assert_eq!(f.knowledge.list_notes().unwrap().len(), 1);
    let mut invalid = proposal();
    invalid["title"] = json!("x".repeat(201));
    f.script(json!({"proposals":[invalid]}));
    assert!(f.distiller().distill(thread, source).await.is_err());
    assert_eq!(f.knowledge.list_notes().unwrap().len(), 1);
    let valid: Vec<_> = (0..8)
        .map(|i| {
            let mut value = proposal();
            value["title"] = json!(format!("Finding {i}"));
            value
        })
        .collect();
    f.script(json!({"proposals": valid}));
    assert_eq!(
        f.distiller().distill(thread, source).await.unwrap().created,
        8
    );
}

#[tokio::test]
async fn distill_upkeep_catches_up_closed_threads() {
    let f = Fixture::new();
    let (thread, _) = f.thread();
    let closed = f.threads.get(thread).unwrap().unwrap().closed_at.unwrap();
    f.script(answer());
    let ledger = SqliteJobLedger::new(noko_bot::schema::open(&f.bot_path, &SystemClock).unwrap());
    let bot = BotId::try_from(uuid::Uuid::now_v7()).unwrap();
    let period = closed[..10].to_owned();
    let d = f.distiller();
    assert_eq!(
        d.upkeep(std::slice::from_ref(&period), &ledger, bot)
            .await
            .unwrap()
            .created,
        1
    );
    assert_eq!(d.upkeep(&[period], &ledger, bot).await.unwrap().created, 0);
}

#[tokio::test]
async fn distill_upkeep_continues_after_thread_failure() {
    let f = Fixture::new();
    let (first, _) = f.thread();
    let (second, _) = f.thread();
    let db = db::open(&f.db_path, &SystemClock).unwrap();
    db.connection()
        .execute(
            "UPDATE research_threads SET closed_at='2020-01-01T00:00:00Z' WHERE thread_ref=?1",
            [first.to_string()],
        )
        .unwrap();
    db.connection()
        .execute(
            "UPDATE research_threads SET closed_at='2020-01-02T00:00:00Z' WHERE thread_ref=?1",
            [second.to_string()],
        )
        .unwrap();
    f.script(json!({"invalid": true}));
    f.script(answer());
    let ledger = SqliteJobLedger::new(noko_bot::schema::open(&f.bot_path, &SystemClock).unwrap());
    let bot = BotId::try_from(uuid::Uuid::now_v7()).unwrap();
    let counts = f
        .distiller()
        .upkeep(&["2020-01-03".into()], &ledger, bot)
        .await
        .unwrap();
    assert_eq!(counts.failed, 1);
    assert_eq!(counts.created, 1);
    assert_eq!(f.turns.inputs.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn distill_empty_output_is_processed_once() {
    let f = Fixture::new();
    f.thread();
    f.script(json!({"proposals": []}));
    let ledger = SqliteJobLedger::new(noko_bot::schema::open(&f.bot_path, &SystemClock).unwrap());
    let bot = BotId::try_from(uuid::Uuid::now_v7()).unwrap();
    let counts = f
        .distiller()
        .upkeep(&["9999-12-30".into(), "9999-12-31".into()], &ledger, bot)
        .await
        .unwrap();
    assert_eq!(counts.failed, 0);
    assert_eq!(f.turns.inputs.lock().unwrap().len(), 1);
}

#[test]
fn distill_thread_closed_hook_creates_linked_note() {
    let f = Fixture::new();
    let thread = f
        .threads
        .create(&TopicId::new("topic:alpha").unwrap())
        .unwrap();
    f.threads
        .append(thread, TurnRole::User, "research transcript", &[], None)
        .unwrap();
    f.script(answer());
    let source = f
        .threads
        .close(thread, f.knowledge.as_ref(), &f.distiller())
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let db = db::open(&f.db_path, &SystemClock).unwrap();
        let outcome: String = db
            .connection()
            .query_row(
                "SELECT outcome FROM research_close_hooks WHERE thread_ref=?1",
                [thread.to_string()],
                |row| row.get(0),
            )
            .unwrap();
        if outcome == "complete" {
            break;
        }
        assert_eq!(outcome, "pending");
        assert!(std::time::Instant::now() < deadline);
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    let note = f
        .knowledge
        .list_notes()
        .unwrap()
        .into_iter()
        .find(|n| n.category == NoteCategory::Knowledge)
        .unwrap();
    assert!(
        f.knowledge
            .list_note_links(note.id)
            .unwrap()
            .iter()
            .any(|l| l.dst == source && l.kind == "derived-from")
    );
}

#[tokio::test]
async fn distill_output_not_in_main_context() {
    let f = Fixture::new();
    let bot = BotId::try_from(uuid::Uuid::now_v7()).unwrap();
    let journal = SqliteActivityStore::new(
        noko_bot::schema::open(&f.bot_path, &SystemClock).unwrap(),
        Arc::new(SystemClock),
        Redactor::new(),
    );
    journal
        .append(
            bot,
            1_u64.try_into().unwrap(),
            ActivityKind::UserMessage,
            "Main Bot request",
        )
        .unwrap();
    let query = || ActivityQuery {
        bot_id: bot,
        after_sequence: 0,
        limit: None,
        wait_ms: 0,
    };
    let before = journal.read(query()).unwrap();
    assert_eq!(before.len(), 1);
    let (thread, source) = f.thread();
    f.script(answer());
    f.distiller().distill(thread, source).await.unwrap();
    let after = journal.read(query()).unwrap();
    assert_eq!(after, before);
    assert!(
        !serde_json::to_string(&after)
            .unwrap()
            .contains("Distilled finding")
    );
    let inputs = f.turns.inputs.lock().unwrap();
    assert_eq!(inputs.len(), 1);
    assert!(matches!(inputs[0].kind, TurnKind::Distill));
    assert!(inputs[0].input.to_string().contains("research transcript"));
}

#[tokio::test]
async fn upkeep_retries_remaining_proposals_after_mid_thread_failure() {
    let f = Fixture::new();
    let (thread, _) = f.thread();
    let d = f.distiller();
    let db = db::open(&f.db_path, &SystemClock).unwrap();
    db.connection()
        .execute(
            "UPDATE research_threads SET closed_at='2020-01-01T00:00:00Z' WHERE thread_ref=?1",
            [thread.to_string()],
        )
        .unwrap();
    db.connection().execute_batch(
        "CREATE TRIGGER fail_second_ledger BEFORE INSERT ON distill_ledger WHEN EXISTS (SELECT 1 FROM distill_ledger WHERE thread_ref=NEW.thread_ref) BEGIN SELECT RAISE(ABORT, 'injected ledger failure'); END;"
    ).unwrap();
    let mut second = proposal();
    second["title"] = json!("Second Finding");
    second["body_markdown"] = json!("# Second Finding\nAnother finding");
    f.script(json!({"proposals": [proposal(), second]}));
    let ledger = SqliteJobLedger::new(noko_bot::schema::open(&f.bot_path, &SystemClock).unwrap());
    let bot = BotId::try_from(uuid::Uuid::now_v7()).unwrap();
    let first = d
        .upkeep(&["2020-01-02".into()], &ledger, bot)
        .await
        .unwrap();
    assert_eq!(first.failed, 1);
    let first_ledger_rows: i64 = db
        .connection()
        .query_row("SELECT count(*) FROM distill_ledger", [], |r| r.get(0))
        .unwrap();
    assert_eq!(first_ledger_rows, 1);
    db.connection()
        .execute_batch("DROP TRIGGER fail_second_ledger")
        .unwrap();
    let retried = d
        .upkeep(&["2020-01-03".into()], &ledger, bot)
        .await
        .unwrap();
    assert_eq!(retried.failed, 0);
    let notes: Vec<_> = f
        .knowledge
        .list_notes()
        .unwrap()
        .into_iter()
        .filter(|n| n.category == NoteCategory::Knowledge)
        .collect();
    assert_eq!(notes.len(), 2);
    assert_eq!(
        notes
            .iter()
            .find(|n| n.title == "Useful Insight")
            .unwrap()
            .revision,
        1
    );
    assert_eq!(
        f.turns.inputs.lock().unwrap().len(),
        1,
        "retry must use the persisted proposals"
    );
    let rows: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM distill_ledger WHERE proposal_sha256 != 'complete'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(rows, 2);
}

#[tokio::test]
async fn interrupted_ledger_commit_reapplies_as_guarded_update() {
    let f = Fixture::new();
    let (thread, source) = f.thread();
    let d = f.distiller();
    let db = db::open(&f.db_path, &SystemClock).unwrap();
    db.connection().execute_batch("CREATE TRIGGER fail_ledger BEFORE INSERT ON distill_ledger BEGIN SELECT RAISE(ABORT, 'injected crash'); END;").unwrap();
    f.script(answer());
    assert!(d.distill(thread, source).await.is_err());
    let written = f
        .knowledge
        .list_notes()
        .unwrap()
        .into_iter()
        .find(|n| n.category == NoteCategory::Knowledge)
        .unwrap();
    let rows: i64 = db
        .connection()
        .query_row("SELECT count(*) FROM distill_ledger", [], |r| r.get(0))
        .unwrap();
    assert_eq!(rows, 0);
    db.connection()
        .execute_batch("DROP TRIGGER fail_ledger")
        .unwrap();
    let counts = d.distill(thread, source).await.unwrap();
    assert_eq!(counts.updated, 1);
    assert_eq!(counts.created, 0);
    let notes: Vec<_> = f
        .knowledge
        .list_notes()
        .unwrap()
        .into_iter()
        .filter(|n| n.category == NoteCategory::Knowledge)
        .collect();
    assert_eq!(notes.len(), 1);
    assert_eq!(notes[0].id, written.id);
    assert_eq!(notes[0].revision, written.revision + 1);
    assert_eq!(notes[0].body_markdown, written.body_markdown);
}

struct IndexedOnly(Arc<SqliteKnowledgeStore>);

impl KnowledgeStore for IndexedOnly {
    fn get_note(&self, id: NoteId) -> noko_knowledge::Result<Option<noko_knowledge::NoteRecord>> {
        self.0.get_note(id)
    }
    fn find_note_by_key(
        &self,
        library: &str,
        notebook: &str,
        topic: Option<&str>,
        slug: &str,
    ) -> noko_knowledge::Result<Option<noko_knowledge::NoteRecord>> {
        self.0.find_note_by_key(library, notebook, topic, slug)
    }
    fn list_notes(&self) -> noko_knowledge::Result<Vec<noko_knowledge::NoteRecord>> {
        panic!("distillation must use indexed lookup rather than list_notes")
    }
    fn distill_into_category(
        &self,
        request: noko_knowledge::DistillRequest,
    ) -> noko_knowledge::Result<noko_knowledge::DistillOutcome> {
        self.0.distill_into_category(request)
    }
    fn upsert_note(&self, note: UpsertNote) -> noko_knowledge::Result<noko_knowledge::NoteRecord> {
        self.0.upsert_note(note)
    }
    fn delete_note(
        &self,
        id: NoteId,
        expected_revision: Option<u64>,
        actor: Provenance,
        human_override: bool,
    ) -> noko_knowledge::Result<()> {
        self.0
            .delete_note(id, expected_revision, actor, human_override)
    }
    fn list_note_links(
        &self,
        src: NoteId,
    ) -> noko_knowledge::Result<Vec<noko_knowledge::NoteLink>> {
        self.0.list_note_links(src)
    }
    fn add_link(&self, src: NoteId, dst: NoteId, kind: &str) -> noko_knowledge::Result<()> {
        self.0.add_link(src, dst, kind)
    }
    fn attach(&self, bytes: &[u8], media_type: &str) -> noko_knowledge::Result<String> {
        self.0.attach(bytes, media_type)
    }
    fn attach_to_note(
        &self,
        note: NoteId,
        bytes: &[u8],
        media_type: &str,
        actor: Provenance,
    ) -> noko_knowledge::Result<String> {
        self.0.attach_to_note(note, bytes, media_type, actor)
    }
    fn archive_chat_log(
        &self,
        archive: noko_knowledge::ChatLogArchive,
    ) -> noko_knowledge::Result<NoteId> {
        self.0.archive_chat_log(archive)
    }
    fn changes_since(
        &self,
        seq: u64,
        limit: usize,
    ) -> noko_knowledge::Result<Vec<noko_knowledge::Change>> {
        self.0.changes_since(seq, limit)
    }
}

#[tokio::test]
async fn distill_uses_indexed_note_lookup_without_listing() {
    let f = Fixture::new();
    let existing = f.seed(Provenance::Ai);
    let (thread, source) = f.thread();
    f.script(answer());
    let indexed = Arc::new(IndexedOnly(f.knowledge.clone()));
    let d = Distiller::new(
        db::open(&f.db_path, &SystemClock).unwrap(),
        f.threads.clone(),
        indexed,
        f.turns.clone(),
        Redactor::new(),
    )
    .unwrap();
    let counts = d.distill(thread, source).await.unwrap();
    assert_eq!(counts.updated, 1);
    assert_eq!(
        f.knowledge.get_note(existing.id).unwrap().unwrap().revision,
        existing.revision + 1
    );
}

#[tokio::test]
async fn distill_redacts_transcript_before_turn() {
    let f = Fixture::new();
    let topic = TopicId::new("topic:alpha").unwrap();
    let thread = f.threads.create(&topic).unwrap();
    f.threads
        .append(thread, TurnRole::User, "private-token-value", &[], None)
        .unwrap();
    let note = f
        .threads
        .close(thread, f.knowledge.as_ref(), &Noop)
        .unwrap();
    let mut redactor = Redactor::new();
    redactor.register_secret("private-token-value");
    let d = Distiller::new(
        db::open(&f.db_path, &SystemClock).unwrap(),
        f.threads.clone(),
        f.knowledge.clone(),
        f.turns.clone(),
        redactor,
    )
    .unwrap();
    f.script(json!({"proposals":[]}));
    d.distill(thread, note).await.unwrap();
    let input = f.turns.inputs.lock().unwrap()[0].input.to_string();
    assert!(!input.contains("private-token-value"));
    assert!(input.contains("[REDACTED]"));
}

#[tokio::test]
async fn distill_finds_existing_note_when_redaction_expands_title() {
    let f = Fixture::new();
    let mut redactor = Redactor::new();
    redactor.register_secret("X");
    let d = Distiller::new(
        db::open(&f.db_path, &SystemClock).unwrap(),
        f.threads.clone(),
        f.knowledge.clone(),
        f.turns.clone(),
        redactor,
    )
    .unwrap();
    let mut proposal = proposal();
    proposal["title"] = json!(format!("{}X", "a".repeat(196)));
    let (first, first_note) = f.thread();
    f.script(json!({"proposals":[proposal.clone()]}));
    assert_eq!(d.distill(first, first_note).await.unwrap().created, 1);
    let (second, second_note) = f.thread();
    f.script(json!({"proposals":[proposal]}));
    assert_eq!(d.distill(second, second_note).await.unwrap().updated, 1);
}

#[test]
fn pending_close_hook_recovers_and_records_failure() {
    let f = Fixture::new();
    let (thread, note) = f.thread();
    let db = db::open(&f.db_path, &SystemClock).unwrap();
    db.connection()
        .execute(
            "UPDATE research_close_hooks SET outcome='pending' WHERE thread_ref=?1",
            [thread.to_string()],
        )
        .unwrap();
    // The runner has no scripted response, so the recovered turn records a failure.
    let _distiller = f.distiller();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let (outcome, error): (String, Option<String>) = db
            .connection()
            .query_row(
                "SELECT outcome,error FROM research_close_hooks WHERE thread_ref=?1 AND note_id=?2",
                rusqlite::params![thread.to_string(), note.0.to_string()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        if outcome == "failed" {
            assert!(error.is_some());
            break;
        }
        assert_eq!(outcome, "pending");
        assert!(std::time::Instant::now() < deadline);
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
}
