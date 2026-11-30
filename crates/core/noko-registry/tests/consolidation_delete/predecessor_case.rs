use super::*;

fn directory_id(path: &Path) -> (u64, u64) {
    let metadata = fs::metadata(path).unwrap();
    (metadata.dev(), metadata.ino())
}

#[test]
fn predecessor_history_uses_pinned_default_identity_for_mixed_case_paths() {
    let f = Fixture::new();
    let probe = f.root.join("CaseProbe");
    fs::create_dir(&probe).unwrap();
    let case_alias = f.root.join("caseprobe");
    let case_insensitive = case_alias.exists();
    if case_insensitive {
        assert_eq!(directory_id(&probe), directory_id(&case_alias));
    }
    println!(
        "fixture filesystem is {}",
        if case_insensitive {
            "case-insensitive"
        } else {
            "case-sensitive"
        }
    );

    let legacy = activate_history_defaults(&f);
    let preferred = f.home.join("history/.noko/workflow-history");
    if !case_insensitive {
        fs::create_dir_all(&preferred).unwrap();
    }
    fs::write(
        f.candidate.join("workflow.json"),
        br#"{"id":"replacement","loop":{"selfEvolution":{"historyRoot":".NOKO/workflow-history"}}}"#,
    )
    .unwrap();
    let sources = f.sources();
    f.set_activation(origin(&sources[0]), "preserve prior activation");
    let activation_file = f.home.join("workflow-state/activation.json");
    let prior_activation = fs::read(&activation_file).unwrap();
    let original_sources = SOURCES.map(|name| directory_id(&f.registry.join(name)));
    f.stop_at(f.request(&sources), Event::Phase(Phase::RetiringSources));
    remove_durable_selection(&f);

    // A predecessor could create this path before publishing its first-writer anchor.
    let alternate = f.home.join("history/.NOKO/workflow-history");
    let replacement_history = alternate.join("replacement");
    fs::create_dir_all(&replacement_history).unwrap();
    let journal = fs::read(f.journal()).unwrap();

    if case_insensitive {
        assert_eq!(directory_id(&alternate), directory_id(&preferred));
        let history_id = directory_id(&replacement_history);
        for _ in 0..2 {
            assert!(matches!(
                f.owner().open("replacement", &|_| true),
                Err(MutableError::RecoveryRequired)
            ));
            assert_eq!(fs::read(f.journal()).unwrap(), journal);
            assert_eq!(fs::read(&activation_file).unwrap(), prior_activation);
            assert_eq!(
                SOURCES.map(|name| directory_id(&f.registry.join(name))),
                original_sources
            );
            for name in ["alpha", "beta", "replacement"] {
                assert!(
                    !f.registry
                        .join(format!(".registry-state/history-root-{name}.json"))
                        .exists()
                );
            }
            assert_eq!(directory_id(&replacement_history), history_id);
            assert_eq!(fs::read_dir(&replacement_history).unwrap().count(), 0);
            assert_eq!(fs::read_dir(&legacy).unwrap().count(), 0);
        }
        fs::remove_dir(replacement_history).unwrap();
        fs::remove_dir(alternate).unwrap();
        assert!(f.owner().open("replacement", &|_| true).is_ok());
        assert_source_history_legacy(&f, &legacy);
    } else {
        assert_ne!(directory_id(&alternate), directory_id(&preferred));
        assert!(f.owner().open("replacement", &|_| true).is_ok());
        for name in SOURCES {
            let anchor = f
                .registry
                .join(format!(".registry-state/history-root-{name}.json"));
            let anchor: serde_json::Value =
                serde_json::from_slice(&fs::read(anchor).unwrap()).unwrap();
            assert_eq!(anchor["relativeHistoryRoot"], ".noko/workflow-history");
            assert_eq!(
                fs::read_dir(preferred.join(name).join("snapshots"))
                    .unwrap()
                    .count(),
                1
            );
        }
        assert_eq!(fs::read_dir(legacy).unwrap().count(), 0);
        f.assert_clean();
    }
}
