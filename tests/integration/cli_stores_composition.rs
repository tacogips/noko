use noko::composition::{env, stores};
use noko_tasks::{TaskStore, TopicConfig, TopicId, TopicKind, TopicSandboxCeiling};
use std::process::Command;

fn isolated(name: &str, check: impl FnOnce(&noko::composition::Composition)) {
    const CHILD: &str = "NOKO_STORE_COMPOSITION_CHILD";
    if std::env::var_os(CHILD).is_some() {
        check(&env::capture().unwrap());
        return;
    }
    let home = tempfile::tempdir().unwrap();
    let path = home.path().canonicalize().unwrap();
    let output = Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg(format!("cli_stores_composition::{name}"))
        .arg("--nocapture")
        .env("HOME", path)
        .env(CHILD, "1")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("1 passed"));
}

#[test]
fn store_paths_under_app_root_private() {
    isolated("store_paths_under_app_root_private", |composition| {
        let paths = stores::StorePaths::from(composition);
        assert_eq!(paths.tasks, composition.app_root.join("tasks/tasks.sqlite"));
        assert_eq!(
            paths.knowledge,
            composition.app_root.join("knowledge/knowledge.sqlite")
        );
        assert_eq!(
            paths.attachments,
            composition.app_root.join("knowledge/attachments")
        );
        assert_eq!(
            paths.search_index,
            composition.app_root.join("search-index")
        );
    });
}

#[test]
fn open_creates_private_dirs() {
    isolated("open_creates_private_dirs", |composition| {
        let paths = stores::StorePaths::from(composition);
        let tasks = stores::open_tasks(composition).unwrap();
        let knowledge = stores::open_knowledge(composition).unwrap();
        let mut index = stores::open_search(composition).unwrap();
        stores::sync_index(&mut index, &tasks, &knowledge).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for path in [
                composition.app_root.as_path(),
                paths.tasks.parent().unwrap(),
                paths.knowledge.parent().unwrap(),
                paths.attachments.as_path(),
                paths.search_index.as_path(),
            ] {
                assert_eq!(
                    std::fs::metadata(path).unwrap().permissions().mode() & 0o777,
                    0o700
                );
            }
        }
    });
}

#[test]
fn local_scope_includes_all_topics() {
    isolated("local_scope_includes_all_topics", |composition| {
        let tasks = stores::open_tasks(composition).unwrap();
        tasks
            .create_topic(TopicConfig {
                id: TopicId::new("topic:example").unwrap(),
                kind: TopicKind::General,
                memory_id: "topic-example".into(),
                delegatable_tags: vec![],
                allow_delegate_nodes: None,
                sandbox_ceiling: TopicSandboxCeiling::default(),
                preferred_workflows: vec![],
                autonomous_pool: None,
            })
            .unwrap();
        assert_eq!(
            stores::local_owner_scope(&tasks).unwrap(),
            ["owner:local", "topic:example", "topic:general"]
        );
    });
}

#[test]
fn general_topic_created_on_first_open() {
    isolated("general_topic_created_on_first_open", |composition| {
        let tasks = stores::open_tasks(composition).unwrap();
        let general = tasks
            .get_topic(&TopicId::new("topic:general").unwrap())
            .unwrap()
            .unwrap();
        assert_eq!(general.kind, TopicKind::General);
        drop(tasks);
        let reopened = stores::open_tasks(composition).unwrap();
        assert_eq!(reopened.list_topics().unwrap().len(), 1);
    });
}
