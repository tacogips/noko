use noko_bot::{
    ids::{BotId, SuggestionId},
    suggestions::{SqliteSuggestionStore, SuggestionError, SuggestionStatus},
};
use std::sync::{Arc, Barrier};

fn store(path: &std::path::Path) -> SqliteSuggestionStore {
    SqliteSuggestionStore::new(noko_bot::schema::open(path, &noko_clock::SystemClock).unwrap())
}
fn ids() -> (BotId, SuggestionId) {
    (
        uuid::Uuid::now_v7().try_into().unwrap(),
        uuid::Uuid::now_v7().try_into().unwrap(),
    )
}

#[test]
fn suggestion_lifecycle_transitions() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private/bot.sqlite"),
    );
    let (bot, id) = ids();
    s.open(id, bot, "a suggestion").unwrap();
    assert!(matches!(
        s.decide(id, SuggestionStatus::Started),
        Err(SuggestionError::SuggestionTransition)
    ));
    assert_eq!(s.get(id).unwrap().unwrap().status, SuggestionStatus::Open);
    s.decide(id, SuggestionStatus::Accepted).unwrap();
    assert!(matches!(
        s.decide(id, SuggestionStatus::Dismissed),
        Err(SuggestionError::SuggestionTransition)
    ));
    s.decide(id, SuggestionStatus::Started).unwrap();
    assert!(matches!(
        s.decide(id, SuggestionStatus::Started),
        Err(SuggestionError::SuggestionTransition)
    ));
    assert_eq!(
        s.get(id).unwrap().unwrap().status,
        SuggestionStatus::Started
    );
    let (_, dismissed) = ids();
    s.open(dismissed, bot, "another").unwrap();
    s.decide(dismissed, SuggestionStatus::Dismissed).unwrap();
    assert!(matches!(
        s.decide(dismissed, SuggestionStatus::Accepted),
        Err(SuggestionError::SuggestionTransition)
    ));
}

#[test]
fn suggestion_decide_once_concurrent() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/bot.sqlite");
    let (bot, id) = ids();
    store(&path).open(id, bot, "choose").unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let handles: Vec<_> = [SuggestionStatus::Accepted, SuggestionStatus::Dismissed]
        .into_iter()
        .map(|decision| {
            let mut s = store(&path);
            let barrier = Arc::clone(&barrier);
            std::thread::spawn(move || {
                barrier.wait();
                s.decide(id, decision)
            })
        })
        .collect();
    let results: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
    assert_eq!(
        results
            .iter()
            .filter(|r| matches!(r, Err(SuggestionError::SuggestionTransition)))
            .count(),
        1
    );
    assert_ne!(
        store(&path).get(id).unwrap().unwrap().status,
        SuggestionStatus::Open
    );
}
