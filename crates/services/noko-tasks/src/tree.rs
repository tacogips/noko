//! Graph checks correspond to Lean's `add_work_edge_rejects_self_loop`,
//! `add_work_edge_rejects_state_bounded_cycle`, and `add_work_edge_enforces_location_cap`.
use crate::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskError, TopicId, WorkItem, WorkItemId,
    WorkItemKind,
};
use noko_sqlitex::TransactionBehavior;
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

pub(crate) fn decode(row: &rusqlite::Row<'_>) -> rusqlite::Result<WorkItem> {
    fn convert<T: serde::de::DeserializeOwned>(s: String, col: usize) -> rusqlite::Result<T> {
        serde_json::from_str(&s).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(col, rusqlite::types::Type::Text, Box::new(e))
        })
    }
    let id: String = row.get(0)?;
    let id = Uuid::parse_str(&id).map_err(|e| {
        rusqlite::Error::FromSqlConversionFailure(0, rusqlite::types::Type::Text, Box::new(e))
    })?;
    let created: String = row.get(5)?;
    let updated: String = row.get(6)?;
    Ok(WorkItem {
        id: WorkItemId(id),
        kind: convert(row.get(1)?, 1)?,
        title: row.get(2)?,
        status: convert(row.get(3)?, 3)?,
        revision: u64::try_from(row.get::<_, i64>(4)?).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(
                4,
                rusqlite::types::Type::Integer,
                Box::new(e),
            )
        })?,
        created_at: created.parse().map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(5, rusqlite::types::Type::Text, Box::new(e))
        })?,
        updated_at: updated.parse().map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(6, rusqlite::types::Type::Text, Box::new(e))
        })?,
    })
}
pub(crate) fn fetch(conn: &Connection, id: &WorkItemId) -> Result<WorkItem, TaskError> {
    conn.query_row(
        "SELECT id,kind,title,status,revision,created_at,updated_at FROM work_items WHERE id=?1",
        [id.0.to_string()],
        decode,
    )
    .optional()?
    .ok_or(TaskError::NotFound)
}

pub(crate) fn find_topic(
    conn: &Connection,
    config: &TopicId,
) -> Result<Option<WorkItem>, TaskError> {
    Ok(conn.query_row(
        r#"SELECT id,kind,title,status,revision,created_at,updated_at FROM work_items WHERE kind = '"Topic"' AND topic_config_id = ?1 AND topic_config_id IS NOT NULL"#,
        [config.as_str()], decode,
    ).optional()?)
}

pub(crate) fn list_items(
    store: &SqliteTaskStore,
    status: Option<KanbanStatus>,
) -> Result<Vec<WorkItem>, TaskError> {
    let db = store.lock()?;
    let (sql, value) = match status {
        Some(status) => (
            "SELECT id,kind,title,status,revision,created_at,updated_at FROM work_items WHERE status = ?1 ORDER BY id",
            Some(serde_json::to_string(&status)?),
        ),
        None => (
            "SELECT id,kind,title,status,revision,created_at,updated_at FROM work_items WHERE ?1 IS NULL ORDER BY id",
            None,
        ),
    };
    let mut stmt = db.connection().prepare(sql)?;
    let rows = stmt.query_map([value], decode)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

pub(crate) fn primary_ancestor_topic(
    store: &SqliteTaskStore,
    id: &WorkItemId,
) -> Result<Option<WorkItemId>, TaskError> {
    let db = store.lock()?;
    let value: Option<String> = db.connection().query_row(
        "WITH RECURSIVE ancestors(id, depth) AS (SELECT parent_id, 1 FROM work_item_edges WHERE child_id=?1 AND is_primary=1 UNION ALL SELECT e.parent_id, a.depth+1 FROM work_item_edges e JOIN ancestors a ON e.child_id=a.id WHERE e.is_primary=1) SELECT a.id FROM ancestors a JOIN work_items w ON w.id=a.id WHERE w.kind=?2 ORDER BY a.depth LIMIT 1",
        params![id.0.to_string(), serde_json::to_string(&WorkItemKind::Topic)?], |row| row.get(0),
    ).optional()?;
    value
        .map(|id| {
            Uuid::parse_str(&id).map(WorkItemId).map_err(|error| {
                rusqlite::Error::FromSqlConversionFailure(
                    0,
                    rusqlite::types::Type::Text,
                    Box::new(error),
                )
                .into()
            })
        })
        .transpose()
}

// A primary-parent change also changes the topic of all primary descendants.
fn record_descendants(conn: &Connection, id: &WorkItemId) -> Result<(), TaskError> {
    conn.execute("INSERT INTO change_log(entity_kind,entity_id,op) WITH RECURSIVE descendants(id) AS (SELECT child_id FROM work_item_edges WHERE parent_id=?1 AND is_primary=1 UNION SELECT e.child_id FROM work_item_edges e JOIN descendants d ON e.parent_id=d.id WHERE e.is_primary=1) SELECT 'item',id,'upsert' FROM descendants", [id.0.to_string()])?;
    Ok(())
}

pub(crate) fn insert(
    conn: &Connection,
    spec: CreateWorkItem,
    now: noko_clock::InstantUtc,
) -> Result<WorkItem, TaskError> {
    if spec.kind == WorkItemKind::Topic && spec.parent.is_some() {
        return Err(TaskError::TopicCannotBeChild);
    }
    let item = WorkItem {
        id: WorkItemId(Uuid::now_v7()),
        kind: spec.kind,
        title: spec.title,
        status: spec.status,
        revision: 0,
        created_at: now,
        updated_at: now,
    };
    conn.execute(
        "INSERT INTO work_items(id,kind,title,status,revision,created_at,updated_at) VALUES (?1,?2,?3,?4,0,?5,?5)",
        params![
            item.id.0.to_string(),
            serde_json::to_string(&item.kind)?,
            item.title,
            serde_json::to_string(&item.status)?,
            now.to_rfc3339()
        ],
    )?;
    if let Some(parent) = spec.parent {
        check_edge(conn, &item.id, &parent)?;
        insert_edge(conn, &item.id, &parent, true)?;
    }
    Ok(item)
}
pub(crate) fn create(store: &SqliteTaskStore, item: CreateWorkItem) -> Result<WorkItem, TaskError> {
    let now = store.clock.now();
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            insert(tx.connection(), item, now)
        })
}
fn check_edge(conn: &Connection, id: &WorkItemId, parent: &WorkItemId) -> Result<(), TaskError> {
    if id == parent {
        return Err(TaskError::CycleDetected);
    }
    if fetch(conn, id)?.kind == WorkItemKind::Topic {
        return Err(TaskError::TopicCannotBeChild);
    }
    fetch(conn, parent)?;
    let cycle: bool = conn.query_row("WITH RECURSIVE descendants(id) AS (SELECT child_id FROM work_item_edges WHERE parent_id=?1 UNION SELECT e.child_id FROM work_item_edges e JOIN descendants d ON e.parent_id=d.id) SELECT EXISTS(SELECT 1 FROM descendants WHERE id=?2)", params![id.0.to_string(), parent.0.to_string()], |r| r.get(0))?;
    if cycle {
        return Err(TaskError::CycleDetected);
    }
    Ok(())
}
fn insert_edge(
    conn: &Connection,
    id: &WorkItemId,
    parent: &WorkItemId,
    primary: bool,
) -> Result<(), TaskError> {
    conn.execute("INSERT INTO work_item_edges(parent_id,child_id,is_primary,position) VALUES (?1,?2,?3,COALESCE((SELECT MAX(position)+1 FROM work_item_edges WHERE parent_id=?1),0))", params![parent.0.to_string(),id.0.to_string(),primary])?;
    Ok(())
}
pub(crate) fn add_location(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    parent: &WorkItemId,
) -> Result<(), TaskError> {
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            check_edge(c, id, parent)?;
            let count: u32 = c.query_row(
                "SELECT COUNT(*) FROM work_item_edges WHERE child_id=?1",
                [id.0.to_string()],
                |r| r.get(0),
            )?;
            let exists: bool = c.query_row(
                "SELECT EXISTS(SELECT 1 FROM work_item_edges WHERE child_id=?1 AND parent_id=?2)",
                params![id.0.to_string(), parent.0.to_string()],
                |r| r.get(0),
            )?;
            if exists {
                return Ok(());
            }
            if count >= crate::MAX_ITEM_LOCATIONS {
                return Err(TaskError::LocationLimitExceeded);
            }
            insert_edge(c, id, parent, count == 0)?;
            if count == 0 {
                record_descendants(c, id)?;
            }
            Ok(())
        })
}
pub(crate) fn move_item(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    parent: Option<&WorkItemId>,
) -> Result<(), TaskError> {
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| { let c = tx.connection(); fetch(c,id)?; if let Some(p) = parent { check_edge(c,id,p)?; }
        c.execute("DELETE FROM work_item_edges WHERE child_id=?1 AND is_primary=1", [id.0.to_string()])?;
        if let Some(p) = parent { let changed = c.execute("UPDATE work_item_edges SET is_primary=1 WHERE child_id=?1 AND parent_id=?2",params![id.0.to_string(),p.0.to_string()])?; if changed == 0 { insert_edge(c,id,p,true)?; } }
        else { c.execute("UPDATE work_item_edges SET is_primary=1 WHERE rowid=(SELECT rowid FROM work_item_edges WHERE child_id=?1 ORDER BY position,parent_id LIMIT 1)", [id.0.to_string()])?; } record_descendants(c,id)?; Ok(())
    })
}
pub(crate) fn remove_location(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    parent: &WorkItemId,
) -> Result<(), TaskError> {
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| { let c = tx.connection(); fetch(c,id)?; c.execute("DELETE FROM work_item_edges WHERE child_id=?1 AND parent_id=?2",params![id.0.to_string(),parent.0.to_string()])?;
        c.execute("UPDATE work_item_edges SET is_primary=1 WHERE rowid=(SELECT rowid FROM work_item_edges WHERE child_id=?1 AND NOT EXISTS(SELECT 1 FROM work_item_edges WHERE child_id=?1 AND is_primary=1) ORDER BY position,parent_id LIMIT 1)", [id.0.to_string()])?; record_descendants(c,id)?; Ok(()) })
}

fn associate(conn: &Connection, item: &WorkItemId, config: &TopicId) -> Result<(), TaskError> {
    if fetch(conn, item)?.kind != WorkItemKind::Topic {
        return Err(TaskError::InvalidInput(
            "only Topic items can have a topic configuration".into(),
        ));
    }
    let exists: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM topics WHERE topic_id=?1)",
        [config.as_str()],
        |row| row.get(0),
    )?;
    if !exists {
        return Err(TaskError::NotFound);
    }
    conn.execute(
        "UPDATE work_items SET topic_config_id=?1 WHERE id=?2",
        params![config.as_str(), item.0.to_string()],
    )?;
    record_descendants(conn, item)?;
    Ok(())
}
pub(crate) fn create_topic_item(
    store: &SqliteTaskStore,
    item: CreateWorkItem,
    config: &TopicId,
) -> Result<WorkItem, TaskError> {
    if item.kind != WorkItemKind::Topic {
        return Err(TaskError::InvalidInput("expected a Topic item".into()));
    }
    let now = store.clock.now();
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            if let Some(existing) = find_topic(tx.connection(), config)? {
                return Ok(existing);
            }
            let result = insert(tx.connection(), item, now)?;
            associate(tx.connection(), &result.id, config)?;
            Ok(result)
        })
}
pub(crate) fn set_topic_config(
    store: &SqliteTaskStore,
    item: &WorkItemId,
    config: &TopicId,
) -> Result<(), TaskError> {
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            associate(tx.connection(), item, config)
        })
}
pub(crate) fn get_topic_config(
    store: &SqliteTaskStore,
    item: &WorkItemId,
) -> Result<Option<TopicId>, TaskError> {
    let db = store.lock()?;
    let conn = db.connection();
    if fetch(conn, item)?.kind != WorkItemKind::Topic {
        return Err(TaskError::InvalidInput("expected a Topic item".into()));
    }
    let value: Option<String> = conn.query_row(
        "SELECT topic_config_id FROM work_items WHERE id=?1",
        [item.0.to_string()],
        |row| row.get(0),
    )?;
    value.map(TopicId::new).transpose()
}
pub(crate) fn retitle_item(
    store: &SqliteTaskStore,
    item: &WorkItemId,
    title: &str,
    expected_revision: u64,
) -> Result<WorkItem, TaskError> {
    if title.trim().is_empty() {
        return Err(TaskError::InvalidInput("title must not be empty".into()));
    }
    let expected = i64::try_from(expected_revision).map_err(|_| TaskError::RevisionConflict)?;
    let now = store.clock.now().to_rfc3339();
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            let conn = tx.connection();
            fetch(conn, item)?;
            let changed = conn.execute(
                "UPDATE work_items SET title=?1,revision=revision+1,updated_at=?2 WHERE id=?3 AND revision=?4",
                params![title, now, item.0.to_string(), expected],
            )?;
            if changed == 0 {
                return Err(TaskError::RevisionConflict);
            }
            fetch(conn, item)
        })
}
