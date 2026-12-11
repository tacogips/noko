use noko_bot::{
    ids::MemoryPartition,
    memory::{Authority, BotMemory, MemoryEntry, MemoryError, SqliteMemoryStore},
};

fn entry(id: &str, text: &str) -> MemoryEntry {
    MemoryEntry {
        id: id.into(),
        text: text.into(),
    }
}
fn open(path: &std::path::Path) -> SqliteMemoryStore {
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("synthetic-secret");
    SqliteMemoryStore::new(
        noko_bot::schema::open(path, &noko_clock::SystemClock).unwrap(),
        redactor,
    )
}
fn partition() -> MemoryPartition {
    "topic-noko".parse().unwrap()
}

#[test]
fn memory_roundtrip_and_audit() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("bot.sqlite"),
    );
    let memory = BotMemory {
        instructions: vec![entry("a", "line one\n## Notes\n- hi")],
        notes: vec![entry("b", "synthetic-secret")],
        ..Default::default()
    };
    assert_eq!(
        BotMemory::decode(&memory.encode().unwrap()).unwrap(),
        memory
    );
    assert_eq!(
        store
            .save(&partition(), 0, Authority::User, &memory)
            .unwrap(),
        1
    );
    let loaded = store.load(&partition()).unwrap();
    assert_eq!(loaded.memory.notes[0].text, "[REDACTED]");
    let changes = store.history(&partition()).unwrap();
    assert_eq!(changes.len(), 1);
    assert_eq!(changes[0].authority, Authority::User);
    assert_eq!(changes[0].before, BotMemory::default());
    assert_eq!(changes[0].after, loaded.memory);
    assert!(
        !store
            .render_prompt(&partition())
            .unwrap()
            .contains("synthetic-secret")
    );
    let mut next = loaded.memory;
    next.notes.push(entry("c", "a pending change"));
    store
        .stage_intent(&partition(), 1, Authority::Review, &next)
        .unwrap();
    assert!(store.reconcile_intent(&partition()).unwrap());
    assert!(!store.reconcile_intent(&partition()).unwrap());
    let changes = store.history(&partition()).unwrap();
    assert_eq!(changes.len(), 2);
    assert_eq!(changes[1].authority, Authority::Review);
    assert_eq!(changes[1].before, changes[0].after);
    assert_eq!(changes[1].after, next);
}
#[test]
fn memory_entry_and_total_limits() {
    let mut memory = BotMemory::default();
    memory.notes.push(entry("a", &"a".repeat(4001)));
    assert!(matches!(memory.encode(), Err(MemoryError::Limit)));
    memory.notes = (0..501).map(|i| entry(&i.to_string(), "x")).collect();
    assert!(matches!(memory.encode(), Err(MemoryError::Limit)));
    memory.notes.clear();
    memory.history = (0..51).map(|i| entry(&i.to_string(), "x")).collect();
    assert!(matches!(memory.encode(), Err(MemoryError::Limit)));
    let dir = tempfile::tempdir().unwrap();
    let mut store = open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("bot.sqlite"),
    );
    memory.history.clear();
    memory.notes = (0..5)
        .map(|i| entry(&i.to_string(), &"é".repeat(2000)))
        .collect();
    store
        .save(&partition(), 0, Authority::User, &memory)
        .unwrap();
    let prompt = store.render_prompt(&partition()).unwrap();
    assert!(prompt.len() <= 16000);
    assert!(prompt.is_char_boundary(prompt.len()));
    assert!(BotMemory::decode(&prompt).is_ok());
    let long = "x".repeat(4000);
    let memory = BotMemory {
        instructions: vec![entry("i1", &long), entry("i2", &long)],
        notes: vec![entry("n1", &long), entry("n2", &long)],
        history: vec![entry("h1", &long), entry("h2", &long)],
        ..Default::default()
    };
    store
        .save(&partition(), 1, Authority::User, &memory)
        .unwrap();
    let rendered = BotMemory::decode(&store.render_prompt(&partition()).unwrap()).unwrap();
    assert_eq!(rendered.instructions, memory.instructions);
    assert_eq!(rendered.notes, memory.notes[1..]);
    assert!(rendered.history.is_empty());
}
#[test]
fn only_user_or_correction_changes_instructions() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("bot.sqlite"),
    );
    let mut memory = BotMemory {
        instructions: vec![entry("a", "first")],
        ..Default::default()
    };
    for source in [Authority::Upkeep, Authority::Review, Authority::External] {
        assert!(matches!(
            store.save(&partition(), 0, source, &memory),
            Err(MemoryError::Authority)
        ));
    }
    store
        .save(&partition(), 0, Authority::User, &memory)
        .unwrap();
    memory.instructions[0].text = "corrected".into();
    store
        .save(&partition(), 1, Authority::Correction, &memory)
        .unwrap();
    assert_eq!(store.history(&partition()).unwrap().len(), 2);
}
#[test]
fn memory_stale_revision_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("bot.sqlite");
    let mut one = open(&path);
    let mut two = open(&path);
    one.save(&partition(), 0, Authority::User, &BotMemory::default())
        .unwrap();
    let before = one.load(&partition()).unwrap();
    let history = one.history(&partition()).unwrap();
    assert!(matches!(
        two.save(&partition(), 0, Authority::User, &BotMemory::default()),
        Err(MemoryError::StaleRevision)
    ));
    assert_eq!(one.load(&partition()).unwrap(), before);
    assert_eq!(one.history(&partition()).unwrap(), history);
}

#[test]
fn stale_and_unauthorized_intents_can_be_replaced() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("bot.sqlite"),
    );
    let partition: MemoryPartition = "bot-main".parse().unwrap();
    let empty = BotMemory::default();
    store
        .stage_intent(&partition, 0, Authority::User, &empty)
        .unwrap();
    store.save(&partition, 0, Authority::User, &empty).unwrap();
    assert!(matches!(
        store.reconcile_intent(&partition),
        Err(MemoryError::StaleRevision)
    ));
    let mut changed = empty.clone();
    changed.instructions.push(entry("i", "instruction"));
    store
        .stage_intent(&partition, 1, Authority::Review, &changed)
        .unwrap();
    assert!(matches!(
        store.reconcile_intent(&partition),
        Err(MemoryError::Authority)
    ));
    store
        .stage_intent(&partition, 1, Authority::User, &changed)
        .unwrap();
    assert!(store.reconcile_intent(&partition).unwrap());
}

#[test]
fn prompt_trimming_matches_greedy_encoding() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("bot.sqlite"),
    );
    for (revision, count) in [0, 3, 4, 8, 12].into_iter().enumerate() {
        let text = format!("{}\n\"é", "x".repeat(1990));
        let memory = BotMemory {
            instructions: (0..count).map(|i| entry(&format!("i{i}"), &text)).collect(),
            preferences: (0..count).map(|i| entry(&format!("p{i}"), &text)).collect(),
            notes: (0..count).map(|i| entry(&format!("n{i}"), &text)).collect(),
            history: (0..count).map(|i| entry(&format!("h{i}"), &text)).collect(),
        };
        store
            .save(&partition(), revision as u64, Authority::User, &memory)
            .unwrap();
        let mut expected = memory;
        let mut encoded = expected.encode().unwrap();
        while encoded.len() > 16000 {
            let entries = if !expected.history.is_empty() {
                &mut expected.history
            } else if !expected.notes.is_empty() {
                &mut expected.notes
            } else if !expected.preferences.is_empty() {
                &mut expected.preferences
            } else {
                &mut expected.instructions
            };
            entries.remove(0);
            encoded = expected.encode().unwrap();
        }
        assert_eq!(store.render_prompt(&partition()).unwrap(), encoded);
    }
}

#[test]
fn prompt_trimming_preserves_exact_and_below_limit() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("bot.sqlite"),
    );
    for (revision, target) in [15_999, 16_000].into_iter().enumerate() {
        let mut memory = BotMemory {
            notes: (0..5)
                .map(|i| entry(&format!("n{i}"), &"x".repeat(3_000)))
                .collect(),
            ..Default::default()
        };
        let padding = target - memory.encode().unwrap().len();
        memory.notes[0].text.push_str(&"x".repeat(padding));
        let expected = memory.encode().unwrap();
        assert_eq!(expected.len(), target);
        store
            .save(&partition(), revision as u64, Authority::User, &memory)
            .unwrap();
        assert_eq!(store.render_prompt(&partition()).unwrap(), expected);
    }
}
