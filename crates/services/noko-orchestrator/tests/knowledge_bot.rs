use noko_clock::SystemClock;
use noko_knowledge::{KnowledgeStore, NoteCategory, Provenance, SqliteKnowledgeStore, UpsertNote};
use noko_orchestrator::{
    db,
    ids::ThreadRef,
    knowledge_bot::{KnowledgeBot, ResearchThreadStore, ThreadClosedHook, ThreadStatus, TurnRole},
    launcher::testing::ScriptedTurnRunner,
};
use noko_redact::Redactor;
use noko_search::SearchIndex;
use noko_tasks::{SqliteTaskStore, TopicId};
use serde_json::json;
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

fn stores(
    path: &std::path::Path,
    redactor: Redactor,
) -> (
    ResearchThreadStore,
    SqliteKnowledgeStore,
    SqliteTaskStore,
    SearchIndex,
) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let path = path.canonicalize().unwrap();
    let path = path.as_path();
    let clock = Arc::new(SystemClock);
    let threads = ResearchThreadStore::new(
        db::open(&path.join("private/orchestrator.db"), clock.as_ref()).unwrap(),
        clock.clone(),
        redactor,
    )
    .unwrap();
    let root = noko_fsafe::Root::open(path, true, None).unwrap();
    let knowledge = SqliteKnowledgeStore::open(
        path.join("knowledge.db"),
        root,
        Redactor::new(),
        clock.clone(),
    )
    .unwrap();
    let tasks = SqliteTaskStore::open(&path.join("tasks.db"), clock).unwrap();
    let index = SearchIndex::open(path).unwrap();
    (threads, knowledge, tasks, index)
}
fn topic() -> TopicId {
    TopicId::new("topic:alpha").unwrap()
}
fn runner() -> Arc<ScriptedTurnRunner> {
    let runner = Arc::new(ScriptedTurnRunner::default());
    runner.results.lock().unwrap().push_back(Ok(json!({"answer_markdown":"answer", "cited_doc_keys":[], "needs_research_drone":false, "research_plan":""})));
    runner
}
fn seed(store: &SqliteKnowledgeStore, topic: &str, body: &str) {
    store
        .upsert_note(UpsertNote {
            id: None,
            library: "library".into(),
            notebook: "book".into(),
            body_markdown: body.into(),
            provenance: Provenance::Human,
            tags: vec![],
            topic: Some(topic.into()),
            expected_revision: None,
            actor: Provenance::Human,
            human_override: false,
        })
        .unwrap();
}
#[tokio::test]
async fn research_answer_uses_authorized_topics_only() {
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, tasks, mut search) = stores(dir.path(), Redactor::new());
    seed(&knowledge, "topic:alpha", "# Test\nneedle authorized");
    seed(&knowledge, "topic:other", "# Test\nneedle forbidden");
    search.sync_from_stores(&tasks, &knowledge).unwrap();
    let turns = runner();
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns: turns.clone(),
        redactor: Redactor::new(),
        drones: None,
    };
    bot.ask(
        None,
        &topic(),
        "needle",
        &[topic(), TopicId::new("topic:other").unwrap()],
    )
    .await
    .unwrap();
    let calls = turns.inputs.lock().unwrap();
    let input = calls[0].input.to_string();
    assert!(input.contains("authorized"));
    assert!(!input.contains("forbidden"));
}
#[tokio::test]
async fn thread_continuation_appends_turns() {
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, tasks, search) = stores(dir.path(), Redactor::new());
    let turns = runner();
    turns.results.lock().unwrap().push_back(Ok(json!({"answer_markdown":"again", "cited_doc_keys":[], "needs_research_drone":false, "research_plan":""})));
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns,
        redactor: Redactor::new(),
        drones: None,
    };
    let first = bot.ask(None, &topic(), "hello", &[topic()]).await.unwrap();
    bot.ask(Some(first.thread_ref), &topic(), "next", &[topic()])
        .await
        .unwrap();
    let turns = threads.turns(first.thread_ref).unwrap();
    assert_eq!(turns.len(), 4);
    assert_eq!(
        turns.iter().map(|t| t.seq).collect::<Vec<_>>(),
        vec![1, 2, 3, 4]
    );
}
struct Hook(AtomicUsize);
impl ThreadClosedHook for Hook {
    fn thread_closed(&self, _: ThreadRef, _: noko_knowledge::NoteId) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}
#[test]
fn close_archives_immutable_chat_log() {
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, _, _) = stores(dir.path(), Redactor::new());
    let id = threads.create(&topic()).unwrap();
    threads
        .append(id, TurnRole::User, "hello", &[], None)
        .unwrap();
    let output = uuid::Uuid::now_v7().to_string();
    let drone = uuid::Uuid::now_v7().try_into().unwrap();
    threads
        .append(id, TurnRole::DroneRef, &output, &[], Some(drone))
        .unwrap();
    let note = threads
        .close(id, &knowledge, &Hook(AtomicUsize::new(0)))
        .unwrap();
    let note = knowledge.get_note(note).unwrap().unwrap();
    assert!(note.body_markdown.contains(&output));
    assert!(note.body_markdown.contains("DroneRef"));
    assert!(note.read_only);
    assert_eq!(note.category, NoteCategory::ChatLog);
    assert_eq!(note.provenance, Provenance::System);
    assert_eq!(note.topic.as_deref(), Some("topic:alpha"));
    assert!(
        threads
            .append(id, TurnRole::Bot, "later", &[], None)
            .is_err()
    );
    assert_eq!(
        threads.get(id).unwrap().unwrap().status,
        ThreadStatus::Closed
    );
}
#[test]
fn close_invokes_hook_once() {
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, _, _) = stores(dir.path(), Redactor::new());
    let id = threads.create(&topic()).unwrap();
    let hook = Hook(AtomicUsize::new(0));
    let a = threads.close(id, &knowledge, &hook).unwrap();
    let b = threads.close(id, &knowledge, &hook).unwrap();
    assert_eq!(a, b);
    assert_eq!(hook.0.load(Ordering::SeqCst), 1);
}
#[tokio::test]
async fn turn_snippets_redacted() {
    let dir = tempfile::tempdir().unwrap();
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    let (threads, knowledge, tasks, mut search) = stores(dir.path(), redactor.clone());
    seed(&knowledge, "topic:alpha", "# Test\nneedle secret-value");
    search.sync_from_stores(&tasks, &knowledge).unwrap();
    let turns = runner();
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns: turns.clone(),
        redactor,
        drones: None,
    };
    let result = bot
        .ask(None, &topic(), "needle secret-value", &[topic()])
        .await
        .unwrap();
    let input = turns.inputs.lock().unwrap()[0].input.to_string();
    assert!(!input.contains("secret-value"));
    assert!(input.contains("[REDACTED]"));
    assert!(
        !threads.turns(result.thread_ref).unwrap()[0]
            .text
            .contains("secret-value")
    );
}

#[test]
fn main_handoff_returns_ref_only() {
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, tasks, search) = stores(dir.path(), Redactor::new());
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns: runner(),
        redactor: Redactor::new(),
        drones: None,
    };
    let reference: ThreadRef = bot.handoff(&topic(), "Research this").unwrap();
    assert_eq!(threads.turns(reference).unwrap()[0].text, "Research this");
}

#[test]
fn promote_creates_linked_work_item() {
    use noko_orchestrator::{
        inbox::{Inbox, InboxCommand},
        knowledge_bot::promote,
    };
    use noko_tasks::{
        CreateWorkItem, KanbanStatus, TaskStore, TopicConfig, TopicKind, WorkItemKind,
    };
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, tasks, _) = stores(dir.path(), Redactor::new());
    let id = topic();
    tasks
        .create_topic(TopicConfig {
            id: id.clone(),
            kind: TopicKind::General,
            memory_id: "topic-alpha".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: Default::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    tasks
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "Alpha".into(),
                parent: None,
                status: KanbanStatus::Backlog,
            },
            &id,
        )
        .unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/orchestrator.db");
    let inbox = Inbox::new(
        db::open(&path, &SystemClock).unwrap(),
        Arc::new(SystemClock),
    )
    .unwrap();
    let thread = threads.create(&id).unwrap();
    threads
        .append(thread, TurnRole::User, "Question", &[], None)
        .unwrap();
    let item = promote(&threads, &knowledge, &tasks, &inbox, thread, "Result").unwrap();
    let again = promote(&threads, &knowledge, &tasks, &inbox, thread, "Result").unwrap();
    assert_eq!(again, item);
    let note = threads.get(thread).unwrap().unwrap().chat_log_note.unwrap();
    assert_eq!(
        tasks.list_note_links(&item).unwrap(),
        vec![note.0.to_string()]
    );
    let entry = inbox.claim_next(uuid::Uuid::now_v7()).unwrap().unwrap();
    assert!(
        matches!(entry.command,InboxCommand::Send(send) if send.text == format!("[board:{}] Result",item.0))
    );
}

fn research_fixture(
    path: &std::path::Path,
    count: usize,
) -> (
    noko_orchestrator::knowledge_bot::ResearchDrones,
    Arc<noko_orchestrator::launcher::testing::ScriptedLauncher>,
    noko_tasks::TopicConfig,
) {
    use noko_orchestrator::{
        launcher::{LaunchOutcome, OutputPayload, testing::ScriptedLauncher},
        monitor::DroneSupervisor,
        output_ref::OutputStore,
        receipt::DroneTerminalStatus,
        state::DroneStore,
    };
    use noko_tasks::{TopicConfig, TopicKind};
    let path = path.canonicalize().unwrap().join("private");
    let dbpath = path.join("orchestrator.db");
    let clock = Arc::new(SystemClock);
    let store = DroneStore::new(
        db::open(&dbpath, clock.as_ref()).unwrap(),
        clock.clone(),
        Redactor::new(),
    );
    let supervisor_outputs =
        OutputStore::open(&path, db::open(&dbpath, clock.as_ref()).unwrap()).unwrap();
    let outputs = OutputStore::open(&path, db::open(&dbpath, clock.as_ref()).unwrap()).unwrap();
    let launcher = Arc::new(ScriptedLauncher::default());
    let output = path.join("research-output.txt");
    std::fs::write(&output, "research findings").unwrap();
    for _ in 0..count {
        launcher.scripts.lock().unwrap().push_back((
            vec![noko_orchestrator::launcher::DroneSignal::Event(
                noko_orchestrator::state::DroneEvent::FirstProgress,
            )],
            Ok(LaunchOutcome {
                terminal: DroneTerminalStatus::Completed,
                exit_code: Some(0),
                steps_completed: 1,
                artifacts: vec![],
                output: OutputPayload {
                    media_type: "text/plain".into(),
                    path: output.clone(),
                },
            }),
        ));
    }
    let (tx, _rx) = tokio::sync::mpsc::channel(32);
    let supervisor =
        DroneSupervisor::new(store, supervisor_outputs, launcher.clone(), None, tx, clock);
    let config = TopicConfig {
        id: topic(),
        kind: TopicKind::General,
        memory_id: "topic-alpha".into(),
        delegatable_tags: vec![],
        allow_delegate_nodes: None,
        sandbox_ceiling: Default::default(),
        preferred_workflows: vec![],
        autonomous_pool: None,
    };
    (
        noko_orchestrator::knowledge_bot::ResearchDrones::new(
            supervisor,
            outputs,
            Default::default(),
            Default::default(),
        ),
        launcher,
        config,
    )
}
#[tokio::test]
async fn research_drone_spawned_read_only() {
    use noko_orchestrator::archetypes::ArchetypeKind;
    let dir = tempfile::tempdir().unwrap();
    let (_threads, _knowledge, _tasks, _search) = stores(dir.path(), Redactor::new());
    let (drones, launcher, config) = research_fixture(dir.path(), 1);
    let (_, _, output) = drones
        .run(config, "find evidence", ArchetypeKind::ReadonlyQa)
        .await
        .unwrap();
    assert_eq!(output, "research findings");
    let plans = launcher.plans.lock().unwrap();
    assert_eq!(plans.len(), 1);
    assert!(!plans[0].caps.is_mutating());
    assert!(!noko_orchestrator::resolver::derive_caps(&plans[0].definition).is_mutating());
}
#[tokio::test]
async fn research_drone_mutating_archetype_refused() {
    use noko_orchestrator::archetypes::ArchetypeKind;
    let dir = tempfile::tempdir().unwrap();
    let (_threads, _knowledge, _tasks, _search) = stores(dir.path(), Redactor::new());
    let (drones, launcher, config) = research_fixture(dir.path(), 1);
    struct EmptyCatalog;
    impl noko_orchestrator::launcher::WorkflowCatalogPort for EmptyCatalog {
        fn list(&self) -> Vec<noko_orchestrator::launcher::CatalogEntry> {
            vec![]
        }
        fn load(&self, _: &str) -> Option<(serde_json::Value, String)> {
            None
        }
    }
    let workflow =
        noko_orchestrator::resolver::resolve(noko_orchestrator::resolver::ResolveRequest {
            topic: config.clone(),
            workflow_hint: None,
            route: Some(noko_orchestrator::archetypes::RouteDecision {
                kind: noko_orchestrator::archetypes::RouteKind::Task,
                archetype: Some(ArchetypeKind::CodeTask),
                workflow_hint: None,
                generate: false,
                followup_of: vec![],
                needs_mutation: true,
            }),
            persona_allow_generation: false,
            catalog: &EmptyCatalog,
            generated: None,
        })
        .unwrap();
    assert!(workflow.caps.is_mutating());
    assert!(noko_orchestrator::resolver::derive_caps(&workflow.definition).is_mutating());
    assert!(
        drones
            .run(config.clone(), "change code", ArchetypeKind::CodeTask)
            .await
            .is_err()
    );
    let mut restricted = config;
    restricted.sandbox_ceiling.allowed_executables = Some(vec![]);
    assert!(
        drones
            .run(restricted, "read", ArchetypeKind::ReadonlyQa)
            .await
            .is_err()
    );
    assert_eq!(launcher.scripts.lock().unwrap().len(), 1);
}
#[tokio::test]
async fn agentic_rounds_bounded() {
    use noko_tasks::TaskStore;
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, tasks, search) = stores(dir.path(), Redactor::new());
    let (drones, launcher, config) = research_fixture(dir.path(), 2);
    tasks.create_topic(config).unwrap();
    let turns = Arc::new(ScriptedTurnRunner::default());
    for _ in 0..3 {
        turns.results.lock().unwrap().push_back(Ok(json!({"answer_markdown":"", "cited_doc_keys":[], "needs_research_drone":true, "research_plan":"find evidence"})));
    }
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns: turns.clone(),
        redactor: Redactor::new(),
        drones: Some(&drones),
    };
    assert!(matches!(
        bot.ask(None, &topic(), "question", &[topic()]).await,
        Err(noko_orchestrator::knowledge_bot::AskError::RoundLimit)
    ));
    assert_eq!(turns.inputs.lock().unwrap().len(), 3);
    assert_eq!(launcher.scripts.lock().unwrap().len(), 0);
    let db = db::open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private/orchestrator.db"),
        &SystemClock,
    )
    .unwrap();
    let id: String = db
        .connection()
        .query_row(
            "SELECT thread_ref FROM research_thread_failures",
            [],
            |row| row.get(0),
        )
        .unwrap();
    let id: ThreadRef = id.parse().unwrap();
    assert_eq!(
        threads.get(id).unwrap().unwrap().status,
        ThreadStatus::Failed
    );
    let records = threads.turns(id).unwrap();
    assert_eq!(
        records
            .iter()
            .filter(|r| r.role == TurnRole::DroneRef)
            .count(),
        2
    );
}

#[tokio::test]
async fn drone_output_boundary_masks_secret_prefix() {
    use noko_tasks::TaskStore;
    let dir = tempfile::tempdir().unwrap();
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    let (threads, knowledge, tasks, search) = stores(dir.path(), redactor.clone());
    let (drones, _, config) = research_fixture(dir.path(), 1);
    tasks.create_topic(config).unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/research-output.txt");
    std::fs::write(path, format!("{}secret-value", "x".repeat(32 * 1024 - 6))).unwrap();
    let turns = Arc::new(ScriptedTurnRunner::default());
    turns.results.lock().unwrap().push_back(Ok(json!({"answer_markdown":"", "cited_doc_keys":[], "needs_research_drone":true, "research_plan":"find"})));
    turns.results.lock().unwrap().push_back(Ok(json!({"answer_markdown":"done", "cited_doc_keys":[], "needs_research_drone":false, "research_plan":""})));
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns: turns.clone(),
        redactor,
        drones: Some(&drones),
    };
    bot.ask(None, &topic(), "question", &[topic()])
        .await
        .unwrap();
    let calls = turns.inputs.lock().unwrap();
    let output = calls[1].input["drone_outputs"][0].as_str().unwrap();
    assert!(!output.contains("secret"));
    assert!(output.ends_with("[REDAC"));
    assert!(output.len() <= 32 * 1024);
}

#[tokio::test]
async fn handoff_then_ask_records_question_once() {
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, tasks, search) = stores(dir.path(), Redactor::new());
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns: runner(),
        redactor: Redactor::new(),
        drones: None,
    };
    let id = bot.handoff(&topic(), "question").unwrap();
    bot.ask(Some(id), &topic(), "question", &[topic()])
        .await
        .unwrap();
    let turns = threads.turns(id).unwrap();
    assert_eq!(turns.len(), 2);
    assert_eq!(turns[0].role, TurnRole::User);
    assert_eq!(turns[1].role, TurnRole::Bot);
}

#[tokio::test]
async fn failed_new_question_does_not_create_empty_thread() {
    let dir = tempfile::tempdir().unwrap();
    let (threads, knowledge, tasks, search) = stores(dir.path(), Redactor::new());
    let turns = Arc::new(ScriptedTurnRunner::default());
    turns.results.lock().unwrap().push_back(Ok(json!({"answer_markdown":"", "cited_doc_keys":["missing"], "needs_research_drone":false, "research_plan":""})));
    let bot = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge,
        turns,
        redactor: Redactor::new(),
        drones: None,
    };
    assert!(
        bot.ask(None, &topic(), "question", &[topic()])
            .await
            .is_err()
    );
    let db = db::open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private/orchestrator.db"),
        &SystemClock,
    )
    .unwrap();
    let count: i64 = db
        .connection()
        .query_row("SELECT count(*) FROM research_threads", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 0);
}
