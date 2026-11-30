use noko_registry::compact::{Card, CompactCatalog, CompactError};

fn card(id: &str) -> Card {
    Card {
        scope: "user".into(),
        origin_id: "origin".into(),
        workflow_id: id.into(),
        short_summary: "summary".into(),
        tags: vec!["tag".into()],
        domain: "domain".into(),
    }
}

#[test]
fn compact_card_limits_are_enforced() {
    let mut item = card("first");
    item.short_summary = "あ".repeat(240);
    assert!(CompactCatalog::new(vec![item.clone()]).is_ok());
    item.short_summary.push('あ');
    assert!(matches!(
        CompactCatalog::new(vec![item]),
        Err(CompactError::InvalidCard)
    ));
    let mut item = card("first");
    item.tags = vec!["x".into(); 9];
    assert!(matches!(
        CompactCatalog::new(vec![item]),
        Err(CompactError::InvalidCard)
    ));
    let mut item = card("first");
    item.tags = vec!["x".repeat(33)];
    assert!(matches!(
        CompactCatalog::new(vec![item]),
        Err(CompactError::InvalidCard)
    ));
    let mut item = card("first");
    item.domain = "x".repeat(65);
    assert!(matches!(
        CompactCatalog::new(vec![item]),
        Err(CompactError::InvalidCard)
    ));
}

#[test]
fn compact_cursor_pages_are_sorted_and_bounded() {
    let catalog = CompactCatalog::new(vec![card("c"), card("a"), card("b")]).unwrap();
    let first = catalog.page(None, Some(2)).unwrap();
    assert_eq!(
        first
            .cards
            .iter()
            .map(|c| c.workflow_id.as_str())
            .collect::<Vec<_>>(),
        ["a", "b"]
    );
    let second = catalog.page(first.next_cursor.as_deref(), Some(2)).unwrap();
    assert_eq!(second.cards[0].workflow_id, "c");
    assert_eq!(second.next_cursor, None);
    assert_eq!(catalog.page(None, Some(0)), Err(CompactError::InvalidPage));
    assert_eq!(
        catalog.page(None, Some(201)),
        Err(CompactError::InvalidPage)
    );
    assert_eq!(
        catalog.page(Some("missing"), None),
        Err(CompactError::InvalidPage)
    );
    assert!(matches!(
        CompactCatalog::new(vec![card("a"), card("a")]),
        Err(CompactError::DuplicateCard)
    ));
}

#[test]
fn compact_cache_roundtrip_and_validation() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let catalog = CompactCatalog::new(vec![card("b"), card("a")]).unwrap();
    catalog.save(dir.path()).unwrap();
    let loaded = CompactCatalog::load(dir.path()).unwrap();
    assert_eq!(
        loaded.page(None, None).unwrap(),
        catalog.page(None, None).unwrap()
    );
    std::fs::write(dir.path().join(".noko/specialist-catalog.json"), b"{}").unwrap();
    assert!(CompactCatalog::load(dir.path()).is_err());
}

#[test]
fn compact_oversized_save_preserves_cache_and_does_not_create_directory() {
    use noko_registry::compact::CompactStorageError;

    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let empty = dir.path().join("empty");
    let existing = dir.path().join("existing");
    std::fs::create_dir(&empty).unwrap();
    std::fs::create_dir(&existing).unwrap();
    CompactCatalog::new(vec![card("good")])
        .unwrap()
        .save(&existing)
        .unwrap();
    let cache = existing.join(".noko/specialist-catalog.json");
    let original = std::fs::read(&cache).unwrap();
    let oversized = CompactCatalog::new(
        (0..25_000)
            .map(|n| {
                let mut item = card(&n.to_string());
                item.short_summary = "あ".repeat(240);
                item
            })
            .collect(),
    )
    .unwrap();
    assert!(matches!(
        oversized.save(&empty),
        Err(CompactStorageError::CacheTooLarge)
    ));
    assert!(!empty.join(".noko").exists());
    assert!(matches!(
        oversized.save(&existing),
        Err(CompactStorageError::CacheTooLarge)
    ));
    assert_eq!(std::fs::read(cache).unwrap(), original);
}

#[cfg(unix)]
#[test]
fn compact_closure_revision_tracks_content_and_execute_bit() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    std::fs::write(dir.path().join("asset"), b"hello").unwrap();
    std::fs::set_permissions(
        dir.path().join("asset"),
        std::fs::Permissions::from_mode(0o644),
    )
    .unwrap();
    let first = noko_registry::compact::closure_revision(dir.path()).unwrap();
    let mut outer = ring::digest::Context::new(&ring::digest::SHA256);
    outer.update(b"asset\0");
    outer.update(ring::digest::digest(&ring::digest::SHA256, b"hello").as_ref());
    outer.update(&[0, 0]);
    let expected = format!(
        "sha256:{}",
        outer
            .finish()
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>()
    );
    assert_eq!(first, expected);
    std::fs::set_permissions(
        dir.path().join("asset"),
        std::fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    assert_ne!(
        first,
        noko_registry::compact::closure_revision(dir.path()).unwrap()
    );
    std::os::unix::fs::symlink("asset", dir.path().join("link")).unwrap();
    assert!(noko_registry::compact::closure_revision(dir.path()).is_err());
}

#[test]
fn compact_closure_file_limit() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    for n in 0..512 {
        std::fs::write(dir.path().join(format!("{n:03}")), b"x").unwrap();
    }
    assert!(noko_registry::compact::closure_revision(dir.path()).is_ok());
    std::fs::write(dir.path().join("512"), b"x").unwrap();
    assert!(noko_registry::compact::closure_revision(dir.path()).is_err());
}

#[test]
fn compact_cursor_orders_prefix_sharing_origins_as_tuples() {
    let mut a = card("z");
    a.origin_id = "a".into();
    let mut ab = card("a");
    ab.origin_id = "ab".into();
    let catalog = CompactCatalog::new(vec![ab.clone(), a.clone()]).unwrap();
    let first = catalog.page(None, Some(1)).unwrap();
    assert_eq!(first.cards, vec![a]);
    let second = catalog.page(first.next_cursor.as_deref(), Some(1)).unwrap();
    assert_eq!(second.cards, vec![ab]);
    assert!(catalog.page(Some("user|a|z|extra"), None).is_err());
}

#[cfg(unix)]
#[test]
fn compact_closure_matches_independent_multifile_golden() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    std::fs::create_dir(dir.path().join("assets")).unwrap();
    for (name, bytes, mode) in [
        (".hidden", b"hidden\n".as_slice(), 0o644),
        ("assets/a.txt", b"test asset\n".as_slice(), 0o644),
        ("run.sh", b"#!/bin/sh\nexit 0\n".as_slice(), 0o755),
        (
            "workflow.json",
            b"{\"id\":\"sample\",\"nodes\":[]}".as_slice(),
            0o644,
        ),
    ] {
        let path = dir.path().join(name);
        std::fs::write(&path, bytes).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    }
    assert_eq!(
        noko_registry::compact::closure_revision(dir.path()).unwrap(),
        "sha256:bea8b00482481a914647ca357a1fa29e44690b10130668efd8428fc6660b0d52"
    );
    std::fs::set_permissions(
        dir.path().join("run.sh"),
        std::fs::Permissions::from_mode(0o644),
    )
    .unwrap();
    assert_eq!(
        noko_registry::compact::closure_revision(dir.path()).unwrap(),
        "sha256:90c69cb274f4ba54222522680c943edd6e1035aa0262554bf73869c01afd92f5"
    );
}
