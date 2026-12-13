//! Read-only TUI snapshots from host-owned storage.
use serde_json::{Value, json};
use std::path::Path;

pub(crate) fn plugins(app_root: &Path) -> Result<Value, String> {
    let home = app_root
        .parent()
        .filter(|p| p.file_name().is_some_and(|n| n == ".noko"))
        .and_then(Path::parent)
        .ok_or("invalid host application root")?;
    let path = home.join(".noko/plugins");
    if !path.exists() {
        return Ok(json!([]));
    }
    let store = noko_plugin::registry::PluginStore::open(&path).map_err(|e| e.to_string())?;
    let snapshot = store.read().map_err(|e| e.to_string())?;
    Ok(json!(snapshot.records().map(|record| json!({
        "id": record.id().as_str(), "name": record.id().as_str(), "enabled": record.enabled()
    })).collect::<Vec<_>>()))
}

pub(crate) fn settings(app_root: &Path) -> Result<Value, String> {
    let dir = app_root.join("profiles");
    let mut profiles = Vec::new();
    if dir.exists() {
        for entry in std::fs::read_dir(dir).map_err(|e| e.to_string())? {
            let entry = entry.map_err(|e| e.to_string())?;
            if entry.file_type().map_err(|e| e.to_string())?.is_dir()
                && let Some(name) = entry.file_name().to_str()
            {
                profiles.push(name.to_owned());
            }
        }
    }
    profiles.sort();
    let profile = super::profile::resolve(app_root, None)?;
    let interval = super::tui_control::monitor_interval(app_root)?.map_or_else(
        || "per instance".to_owned(),
        |seconds| format!("{seconds}s"),
    );
    Ok(json!({"profiles": profiles, "current_profile": profile, "monitor_interval": interval}))
}

/// Read one consistent SQLite snapshot, including the task's primary edge and lease.
pub(crate) fn tasks(app_root: &Path) -> Result<Value, String> {
    use noko_app_core::tui_bridge::TaskSnapshot;
    use std::sync::Arc;

    let dir = app_root.join("tasks");
    noko_fsafe::ensure_private_dir(&dir, &Default::default()).map_err(|e| e.to_string())?;
    let path = dir.join("tasks.sqlite");
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let _store = noko_tasks::SqliteTaskStore::open(&path, clock).map_err(|e| e.to_string())?;
    // `tasks.sqlite` stays on the legacy SQLite engine until the task-store
    // wave migrates it; one engine per live file.
    let handle = noko_sqlitex::Database::open(
        &path,
        noko_sqlitex::OpenMode::StrictReadOnly,
        &noko_sqlitex::SqliteOptions::read_only_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .map_err(|e| e.to_string())?;
    let db = handle.connection();
    let mut query = db.prepare("SELECT w.id,w.kind,w.title,w.status,w.revision,w.created_at,w.updated_at,e.parent_id,a.origin,a.drone,a.epoch,a.leased_until FROM work_items w LEFT JOIN work_item_edges e ON e.child_id=w.id AND e.is_primary=1 LEFT JOIN autonomous_tasks a ON a.item_id=w.id ORDER BY w.id").map_err(|e| e.to_string())?;
    let mut rows = query.query([]).map_err(|e| e.to_string())?;
    let mut tasks = Vec::<TaskSnapshot>::new();
    while let Some(row) = rows.next().map_err(|e| e.to_string())? {
        let get = |index| row.get::<_, String>(index).map_err(|e| e.to_string());
        let id = get(0)?;
        let kind: Value = serde_json::from_str(&get(1)?).map_err(|e| e.to_string())?;
        let status: Value = serde_json::from_str(&get(3)?).map_err(|e| e.to_string())?;
        let revision: i64 = row.get(4).map_err(|e| e.to_string())?;
        let item = serde_json::from_value(json!({
            "id": id, "kind": kind, "title": get(2)?, "status": status,
            "revision": revision, "created_at": get(5)?, "updated_at": get(6)?
        }))
        .map_err(|e| format!("invalid task: {e}"))?;
        let parent: Option<String> = row.get(7).map_err(|e| e.to_string())?;
        let parent = parent
            .map(|id| serde_json::from_value(json!(id)))
            .transpose()
            .map_err(|e| format!("invalid parent: {e}"))?;
        let origin: Option<String> = row.get(8).map_err(|e| e.to_string())?;
        let origin = origin
            .map(|raw| serde_json::from_str(&raw))
            .transpose()
            .map_err(|e| format!("invalid origin: {e}"))?;
        let drone: Option<String> = row.get(9).map_err(|e| e.to_string())?;
        let epoch: Option<i64> = row.get(10).map_err(|e| e.to_string())?;
        let until: Option<i64> = row.get(11).map_err(|e| e.to_string())?;
        let lease = match (drone, epoch, until) {
            (None, _, None) => None,
            (Some(drone_id), Some(epoch), Some(leased_until_ms)) => Some(noko_tasks::TaskLease {
                drone_id,
                attempt_epoch: u64::try_from(epoch).map_err(|e| e.to_string())?,
                leased_until_ms,
            }),
            _ => return Err("inconsistent task lease".into()),
        };
        tasks.push(TaskSnapshot {
            item,
            parent,
            origin,
            lease,
        });
    }
    serde_json::to_value(tasks).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_tasks::{CreateWorkItem, KanbanStatus, TaskStore, WorkItemKind};
    use std::sync::Arc;

    #[test]
    fn settings_reports_the_host_active_profile() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::create_dir_all(root.join("profiles/selected")).unwrap();
        super::super::profile::activate(&root, "selected").unwrap();
        let snapshot = settings(&root).unwrap();
        assert_eq!(snapshot["current_profile"], "selected");
        assert_eq!(snapshot["profiles"], json!(["selected"]));
    }

    #[test]
    fn task_snapshot_contains_primary_parent_origin_and_lease() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        tasks(&root).unwrap();
        let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
        let path = root.join("tasks/tasks.sqlite");
        let store = noko_tasks::SqliteTaskStore::open(&path, clock).unwrap();
        store
            .create_topic(noko_tasks::TopicConfig {
                id: noko_tasks::TopicId::new("topic:synthetic").unwrap(),
                kind: noko_tasks::TopicKind::General,
                memory_id: "topic-synthetic".into(),
                delegatable_tags: vec![],
                allow_delegate_nodes: None,
                sandbox_ceiling: Default::default(),
                preferred_workflows: vec![],
                autonomous_pool: None,
            })
            .unwrap();
        let make = |title: &str, parent| {
            store
                .create_item(CreateWorkItem {
                    kind: WorkItemKind::Task,
                    title: title.into(),
                    parent,
                    status: KanbanStatus::Todo,
                })
                .unwrap()
        };
        let parent = make("parent", None);
        let child = make("child", Some(parent.id));
        let handle = noko_sqlitex::Database::open(
            &path,
            noko_sqlitex::OpenMode::ReadWriteExisting,
            &noko_sqlitex::SqliteOptions::writable_default(),
            tokio_util::sync::CancellationToken::new(),
        )
        .unwrap();
        handle.connection().execute("INSERT INTO autonomous_tasks(item_id,topic,repo_id,category,priority,deps,zones,approved,origin,epoch,max_attempts,max_merge_failures,drone,leased_until) VALUES (?1,'topic:synthetic','repo','cat',0,'[]','[]',1,?2,4,1,1,'drone',12345)", [child.id.0.to_string(), serde_json::to_string(&noko_tasks::TaskOrigin::Discovery { cycle: 2, drone_id: "drone".into() }).unwrap()]).unwrap();
        let output: Vec<noko_app_core::tui_bridge::TaskSnapshot> =
            serde_json::from_value(tasks(&root).unwrap()).unwrap();
        let actual = output
            .iter()
            .find(|entry| entry.item.id == child.id)
            .unwrap();
        assert_eq!(actual.parent, Some(parent.id));
        assert_eq!(
            actual.origin,
            Some(noko_tasks::TaskOrigin::Discovery {
                cycle: 2,
                drone_id: "drone".into()
            })
        );
        assert_eq!(
            actual.lease,
            Some(noko_tasks::TaskLease {
                drone_id: "drone".into(),
                attempt_epoch: 4,
                leased_until_ms: 12345
            })
        );
    }
}
