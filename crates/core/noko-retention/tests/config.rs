use noko_retention::config::{ConfigError, EnvMap, load_effective_policy};

#[test]
fn defaults_project_and_environment_precedence() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let defaults = load_effective_policy(home.path(), project.path(), &EnvMap::new()).unwrap();
    assert_eq!(defaults.results.max_age_days, Some(30));
    assert!(defaults.messages.is_none());
    std::fs::create_dir(home.path().join(".noko")).unwrap();
    std::fs::create_dir(project.path().join(".noko")).unwrap();
    std::fs::write(
        home.path().join(".noko/config.json"),
        r#"{"retention":{"automatic":false,"results":{"maxAgeDays":8}}}"#,
    )
    .unwrap();
    std::fs::write(
        project.path().join(".noko/config.json"),
        r#"{"retention":{"results":{"maxAgeDays":5}}}"#,
    )
    .unwrap();
    let policy = load_effective_policy(home.path(), project.path(), &EnvMap::new()).unwrap();
    assert!(!policy.automatic);
    assert_eq!(policy.results.max_age_days, Some(5));
    let env = EnvMap::from([(
        "NOKO_RETENTION".into(),
        r#"{"logs":{"maxAgeDays":3}}"#.into(),
    )]);
    let policy = load_effective_policy(home.path(), project.path(), &env).unwrap();
    // The override replaces only what it names.
    assert!(!policy.automatic);
    assert_eq!(policy.results.max_age_days, Some(5));
    assert_eq!(policy.logs.max_age_days, Some(3));
}

#[test]
fn removed_and_out_of_range_values_fail_closed() {
    let root = tempfile::tempdir().unwrap();
    let mut env = EnvMap::from([("NOKO_GC_RETENTION_DAYS".into(), "3".into())]);
    assert!(matches!(
        load_effective_policy(root.path(), root.path(), &env),
        Err(ConfigError::RemovedKey(_))
    ));
    env.clear();
    env.insert(
        "NOKO_RETENTION".into(),
        r#"{"minIntervalMinutes":0}"#.into(),
    );
    assert!(matches!(
        load_effective_policy(root.path(), root.path(), &env),
        Err(ConfigError::Invalid(_))
    ));
}

#[test]
fn legacy_config_directory_and_environment_names_are_ignored() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    for base in [home.path(), project.path()] {
        std::fs::create_dir(base.join(".riela")).unwrap();
        std::fs::write(
            base.join(".riela/config.json"),
            r#"{"gc":{},"retention":{"automatic":false,"results":{"maxAgeDays":5}}}"#,
        )
        .unwrap();
    }
    let env = EnvMap::from([
        ("RIELA_GC_RETENTION_DAYS".into(), "3".into()),
        (
            "RIELA_RETENTION".into(),
            r#"{"logs":{"maxAgeDays":3}}"#.into(),
        ),
        ("RIELA_RETENTION_AUTOMATIC".into(), "false".into()),
    ]);
    let policy = load_effective_policy(home.path(), project.path(), &env).unwrap();
    assert!(policy.automatic);
    assert_eq!(policy.results.max_age_days, Some(30));
    assert_eq!(policy.logs.max_age_days, Some(30));
}
