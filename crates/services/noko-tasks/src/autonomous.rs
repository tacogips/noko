use crate::{
    ClaimTaskRequest, ClaimedWorkItem, CreateWorkItem, DiscoveredItemRequest, KanbanStatus,
    MergeOutcome, OutboxDrainToken, SqliteTaskStore, TaskError, TaskLease, TaskOrigin,
    TaskScheduling, TopicId, WorkItem, WorkItemId, WorkItemKind, tree,
};
use noko_sqlitex::TransactionBehavior;
use rusqlite::{Connection, OptionalExtension, params};
use std::collections::HashMap;
use uuid::Uuid;

pub(crate) fn invalid(message: &str) -> TaskError {
    TaskError::InvalidInput(message.into())
}
pub(crate) fn encoded<T: serde::Serialize>(v: &T) -> Result<String, TaskError> {
    Ok(serde_json::to_string(v)?)
}
pub(crate) fn status(
    c: &Connection,
    id: &WorkItemId,
    value: KanbanStatus,
    now: &str,
) -> Result<(), TaskError> {
    c.execute(
        "UPDATE work_items SET status=?1, revision=revision+1, updated_at=?2 WHERE id=?3",
        params![encoded(&value)?, now, id.0.to_string()],
    )?;
    Ok(())
}
pub(crate) fn valid_zones(zones: &[String]) -> bool {
    zones.iter().all(|z| {
        !z.is_empty()
            && !z.starts_with('/')
            && !z.ends_with('/')
            && z.split('/').all(|s| !s.is_empty() && s != "." && s != "..")
    })
}
fn overlap(a: &[String], b: &[String]) -> bool {
    a.is_empty()
        || b.is_empty()
        || a.iter().any(|x| {
            b.iter().any(|y| {
                x == y
                    || x.strip_prefix(y).is_some_and(|s| s.starts_with('/'))
                    || y.strip_prefix(x).is_some_and(|s| s.starts_with('/'))
            })
        })
}
fn validate(s: &TaskScheduling) -> Result<(), TaskError> {
    if s.repo_id.is_empty()
        || s.category.is_empty()
        || s.max_attempts == 0
        || s.max_merge_failures == 0
        || !valid_zones(&s.conflict_zones)
    {
        return Err(invalid("invalid scheduling configuration"));
    }
    Ok(())
}
pub(crate) fn configure(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    s: TaskScheduling,
) -> Result<(), TaskError> {
    validate(&s)?;
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| {
        let c = tx.connection(); let item = tree::fetch(c,id)?;
        let scheduled: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM autonomous_tasks WHERE item_id=?1)", [id.0.to_string()], |r| r.get(0))?;
        if scheduled { return Err(invalid("task already scheduled")); }
        if item.kind != WorkItemKind::Task || item.status != KanbanStatus::Todo { return Err(invalid("expected a Todo task")); }
        let anchor = tree::find_topic(c, &s.topic)?.ok_or(TaskError::NotFound)?;
        let within: bool = c.query_row("WITH RECURSIVE children(id) AS (SELECT id FROM work_items WHERE id=?1 UNION SELECT e.child_id FROM work_item_edges e JOIN children ON e.parent_id=children.id WHERE e.is_primary=1) SELECT EXISTS(SELECT 1 FROM children WHERE id=?2)", params![anchor.id.0.to_string(),id.0.to_string()], |r| r.get(0))?;
        if !within { return Err(invalid("task outside topic")); }
        // Scheduling bindings cannot be overwritten after any attempt.
        c.execute("INSERT INTO autonomous_tasks(item_id,topic,repo_id,category,priority,deps,zones,approved,origin,max_attempts,max_merge_failures) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)", params![id.0.to_string(),s.topic.as_str(),s.repo_id,s.category,s.priority,encoded(&s.depends_on)?,encoded(&s.conflict_zones)?,s.approved,encoded(&TaskOrigin::Planned)?,s.max_attempts,s.max_merge_failures])?;
        Ok(())
    })
}
struct Candidate {
    id: WorkItemId,
    repo: String,
    category: String,
    deps: Vec<WorkItemId>,
    zones: Vec<String>,
}
pub(crate) fn parse_id(s: &str) -> Result<WorkItemId, TaskError> {
    Uuid::parse_str(s)
        .map(WorkItemId)
        .map_err(|_| invalid("invalid stored item id"))
}
fn candidates(c: &Connection, topic: &TopicId) -> Result<Vec<Candidate>, TaskError> {
    let mut stmt = c.prepare("SELECT a.item_id,a.repo_id,a.category,a.deps,a.zones FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.topic=?1 AND w.status='\"Todo\"' AND a.approved=1 AND a.attempts<a.max_attempts ORDER BY a.priority DESC,w.created_at,w.id")?;
    let rows = stmt.query_map([topic.as_str()], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, String>(2)?,
            r.get::<_, String>(3)?,
            r.get::<_, String>(4)?,
        ))
    })?;
    rows.map(|r| {
        let (id, repo, category, deps, zones) = r?;
        Ok(Candidate {
            id: parse_id(&id)?,
            repo,
            category,
            deps: serde_json::from_str(&deps)?,
            zones: serde_json::from_str(&zones)?,
        })
    })
    .collect()
}
/// Conflict zones of in-flight tasks per repo. Each entry is the stored zones of one
/// active task: parsed when valid, otherwise the raw text so the original parse error
/// is reproduced only when the entry is reached.
type ActiveZones = HashMap<String, Vec<Result<Vec<String>, String>>>;

fn load_active_zones(
    c: &Connection,
    repo: &str,
) -> Result<Vec<Result<Vec<String>, String>>, TaskError> {
    let mut stmt=c.prepare("SELECT a.zones FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.repo_id=?1 AND w.status IN ('\"InProgress\"','\"PendingReview\"','\"ApprovedForMerge\"','\"VerifyingIntegration\"')")?;
    let rows = stmt.query_map([repo], |r| r.get::<_, String>(0))?;
    let mut zones = Vec::new();
    for row in rows {
        let raw = row?;
        zones.push(serde_json::from_str::<Vec<String>>(&raw).map_err(|_| raw));
    }
    Ok(zones)
}
/// `active` caches the in-flight zones per repo for one transaction. A claim returns
/// immediately after changing the active set, so the cache never outlives a change.
fn eligible(
    c: &Connection,
    candidate: &Candidate,
    active: &mut ActiveZones,
) -> Result<bool, TaskError> {
    for dep in &candidate.deps {
        if tree::fetch(c, dep)
            .map(|i| i.status != KanbanStatus::Done)
            .unwrap_or(true)
        {
            return Ok(false);
        }
    }
    if !active.contains_key(&candidate.repo) {
        let zones = load_active_zones(c, &candidate.repo)?;
        active.insert(candidate.repo.clone(), zones);
    }
    for entry in &active[&candidate.repo] {
        match entry {
            Ok(zones) if overlap(&candidate.zones, zones) => return Ok(false),
            Ok(_) => {}
            Err(raw) => {
                serde_json::from_str::<Vec<String>>(raw)?;
            }
        }
    }
    Ok(true)
}

/// Task and integration state captured atomically for discovery decisions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveryTaskSnapshot {
    pub statuses: Vec<KanbanStatus>,
    pub claimable: u32,
    pub active: u32,
    pub integration_red: bool,
    /// Oldest pending-review transition, used for SLA escalation.
    pub oldest_pending_review: Option<noko_clock::InstantUtc>,
}

pub(crate) fn discovery_task_snapshot(
    store: &SqliteTaskStore,
    topic: &TopicId,
) -> Result<DiscoveryTaskSnapshot, TaskError> {
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| {
        let c = tx.connection();
        let anchor = tree::find_topic(c, topic)?.ok_or(TaskError::NotFound)?;
        let mut statement = c.prepare("WITH RECURSIVE children(id) AS (SELECT id FROM work_items WHERE id=?1 UNION SELECT e.child_id FROM work_item_edges e JOIN children ON e.parent_id=children.id WHERE e.is_primary=1) SELECT w.status FROM work_items w JOIN children ON children.id=w.id WHERE w.kind='\"Task\"'")?;
        let rows = statement.query_map([anchor.id.0.to_string()], |row| row.get::<_, String>(0))?;
        let statuses = rows.map(|row| Ok(serde_json::from_str(&row?)?)).collect::<Result<Vec<KanbanStatus>, TaskError>>()?;
        let active = u32::try_from(statuses.iter().filter(|status| **status == KanbanStatus::InProgress).count()).map_err(|_| invalid("too many active tasks"))?;
        let oldest: Option<String> = c.query_row("SELECT MIN(t.entered_at) FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id JOIN pending_review_times t ON t.item_id=w.id WHERE a.topic=?1 AND w.status='\"PendingReview\"'", [topic.as_str()], |row| row.get(0))?;
        let oldest_pending_review = oldest.map(|value| value.parse().map_err(|_| invalid("invalid review timestamp"))).transpose()?;
        let integration_red: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM integration_state WHERE topic=?1 AND red=1)", [topic.as_str()], |row| row.get(0))?;
        let mut claimable = 0_u32;
        if !integration_red {
            let mut active_zones = ActiveZones::new();
            for candidate in candidates(c, topic)? {
                if eligible(c, &candidate, &mut active_zones)? {
                    claimable = claimable.checked_add(1).ok_or_else(|| invalid("too many claimable tasks"))?;
                }
            }
        }
        Ok(DiscoveryTaskSnapshot { statuses, claimable, active, integration_red, oldest_pending_review })
    })
}
pub(crate) fn claim(
    store: &SqliteTaskStore,
    req: ClaimTaskRequest,
) -> Result<Option<ClaimedWorkItem>, TaskError> {
    if req.drone_id.is_empty() || req.retire_after_tasks == 0 {
        return Err(invalid("invalid claim policy"));
    }
    let now = store.clock.now().to_rfc3339();
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| {
        let c=tx.connection();
        if req.integration_red || req.token_budget_exhausted || req.tasks_submitted>=req.retire_after_tasks || req.tasks_completed>=req.max_tasks { return Ok(None); }
        let red:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM integration_state WHERE topic=?1 AND red=1)",[req.topic.as_str()],|r|r.get(0))?;
        if red { return Ok(None); }
        let active:u32=c.query_row("SELECT COUNT(*) FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.topic=?1 AND w.status='\"InProgress\"'", [req.topic.as_str()], |r|r.get(0))?;
        if active>=req.current_slots { return Ok(None); }
        let options=candidates(c,&req.topic)?;
        let mut active_zones=ActiveZones::new();
        for (fallback,categories) in [(false,&req.primary_categories),(true,&req.fallback_categories)] {
            for candidate in &options {
                if !categories.contains(&candidate.category) || !eligible(c,candidate,&mut active_zones)? { continue; }
                c.execute("UPDATE autonomous_tasks SET epoch=epoch+1,attempts=attempts+1,drone=?1,leased_until=?2,dispatch_state='claimed' WHERE item_id=?3",params![req.drone_id,req.leased_until_ms,candidate.id.0.to_string()])?;
                status(c,&candidate.id,KanbanStatus::InProgress,&now)?;
                let epoch:i64=c.query_row("SELECT epoch FROM autonomous_tasks WHERE item_id=?1",[candidate.id.0.to_string()],|r|r.get(0))?;
                c.execute("INSERT INTO dispatch_intents(item_id,topic,drone,epoch,state) VALUES(?1,?2,?3,?4,'pending') ON CONFLICT(item_id) DO UPDATE SET topic=excluded.topic,drone=excluded.drone,epoch=excluded.epoch,state=excluded.state",params![candidate.id.0.to_string(),req.topic.as_str(),req.drone_id,epoch])?;
                return Ok(Some(ClaimedWorkItem { item:tree::fetch(c,&candidate.id)?, lease:TaskLease { drone_id:req.drone_id.clone(),attempt_epoch:u64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?,leased_until_ms:req.leased_until_ms },fallback }));
            }
        } Ok(None)
    })
}
fn fenced(c: &Connection, id: &WorkItemId, drone: &str, epoch: u64) -> Result<(), TaskError> {
    let ok:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.item_id=?1 AND a.drone=?2 AND a.epoch=?3 AND w.status='\"InProgress\"')",params![id.0.to_string(),drone,i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?],|r|r.get(0))?;
    if ok {
        Ok(())
    } else {
        Err(invalid("stale or invalid lease"))
    }
}
pub(crate) fn dispatch(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    drone: &str,
    epoch: u64,
    release: bool,
) -> Result<(), TaskError> {
    let now = store.clock.now().to_rfc3339();
    store.lock()?.with_transaction(TransactionBehavior::Immediate,|tx| { let c=tx.connection(); fenced(c,id,drone,epoch)?;
        let state:String=c.query_row("SELECT dispatch_state FROM autonomous_tasks WHERE item_id=?1",[id.0.to_string()],|r|r.get(0))?;
        if state!="claimed" { return Err(invalid("claim already dispatched")); }
        if release { c.execute("DELETE FROM dispatch_intents WHERE item_id=?1 AND epoch=?2",params![id.0.to_string(),i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?])?; c.execute("UPDATE autonomous_tasks SET drone=NULL,leased_until=NULL,dispatch_state=NULL,attempts=attempts-1 WHERE item_id=?1",[id.0.to_string()])?; status(c,id,KanbanStatus::Todo,&now)?; }
        else { c.execute("UPDATE dispatch_intents SET state='dispatched' WHERE item_id=?1 AND epoch=?2",params![id.0.to_string(),i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?])?; c.execute("UPDATE autonomous_tasks SET dispatch_state='dispatched' WHERE item_id=?1",[id.0.to_string()])?; } Ok(()) })
}
pub(crate) fn renew(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    drone: &str,
    epoch: u64,
    until: i64,
) -> Result<(), TaskError> {
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            fenced(c, id, drone, epoch)?;
            let current: i64 = c.query_row(
                "SELECT leased_until FROM autonomous_tasks WHERE item_id=?1",
                [id.0.to_string()],
                |r| r.get(0),
            )?;
            if until < current {
                return Err(invalid("lease cannot be shortened"));
            }
            c.execute(
                "UPDATE autonomous_tasks SET leased_until=?1 WHERE item_id=?2",
                params![until, id.0.to_string()],
            )?;
            Ok(())
        })
}
pub(crate) fn pending_dispatch_intents(
    store: &SqliteTaskStore,
    topic: &TopicId,
) -> Result<Vec<crate::PendingDispatchIntent>, TaskError> {
    let db = store.lock()?;
    let c = db.connection();
    let mut stmt = c.prepare("SELECT item_id, drone, epoch FROM dispatch_intents WHERE topic=?1 AND state='pending' ORDER BY item_id")?;
    let rows = stmt.query_map([topic.as_str()], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
        ))
    })?;
    rows.map(|row| {
        let (item, drone_id, epoch) = row?;
        Ok(crate::PendingDispatchIntent {
            item: parse_id(&item)?,
            drone_id,
            epoch: u64::try_from(epoch).map_err(|_| invalid("invalid dispatch epoch"))?,
        })
    })
    .collect()
}
pub(crate) fn expire(
    store: &SqliteTaskStore,
    topic: &TopicId,
    now_ms: i64,
    drain: OutboxDrainToken,
) -> Result<Vec<WorkItemId>, TaskError> {
    if &drain.topic != topic
        || !store
            .outboxes
            .get(topic)
            .is_some_and(|fence| std::sync::Arc::ptr_eq(fence, &drain.fence))
    {
        return Err(invalid("drain token topic mismatch"));
    }
    if drain.cutoff_ms.is_some_and(|cutoff| now_ms > cutoff) {
        return Err(invalid("drain token cutoff precedes reap time"));
    }
    let durable_fence = drain.cutoff_ms.is_some();
    let now = store.clock.now().to_rfc3339();
    store.lock()?.with_transaction(TransactionBehavior::Immediate,|tx| { let c=tx.connection();
        let mut stmt=c.prepare("SELECT a.item_id,a.attempts,a.max_attempts FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.topic=?1 AND w.status='\"InProgress\"' AND a.leased_until<=?2 AND a.dispatch_state='dispatched' AND (?3=0 OR EXISTS(SELECT 1 FROM topic_outbox_fences f WHERE f.topic=a.topic AND f.item_id=a.item_id AND f.epoch=a.epoch))")?;
        let rows=stmt.query_map(params![topic.as_str(),now_ms,durable_fence],|r|Ok((r.get::<_,String>(0)?,r.get::<_,u32>(1)?,r.get::<_,u32>(2)?)))?.collect::<Result<Vec<_>,_>>()?; drop(stmt);
        let mut expired=Vec::new(); for (raw,attempts,max) in rows { let id=parse_id(&raw)?; c.execute("UPDATE autonomous_tasks SET drone=NULL,leased_until=NULL,dispatch_state=NULL WHERE item_id=?1",[raw])?; status(c,&id,if attempts<max { KanbanStatus::Todo } else { KanbanStatus::Blocked },&now)?; expired.push(id); } Ok(expired) })
}
pub(crate) fn submit(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    drone: &str,
    epoch: u64,
    sha: &str,
) -> Result<(), TaskError> {
    if sha.is_empty() {
        return Err(invalid("empty head sha"));
    }
    let now = store.clock.now().to_rfc3339();
    store.lock()?.with_transaction(TransactionBehavior::Immediate,|tx| { let c=tx.connection();
        // The outbox delivers at least once. The first submission stores this
        // exact receipt atomically with the status change, so a replay can be
        // acknowledged without changing the revision or accepting another attempt.
        let replay: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM review_submission_receipts WHERE item_id=?1 AND epoch=?2 AND drone=?3 AND head_sha=?4)", params![id.0.to_string(), i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?, drone, sha], |r| r.get(0))?;
        if replay { return Ok(()); }
        fenced(c,id,drone,epoch)?; c.execute("INSERT INTO review_submission_receipts(item_id,epoch,drone,head_sha) VALUES (?1,?2,?3,?4)", params![id.0.to_string(), i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?, drone, sha])?; c.execute("UPDATE autonomous_tasks SET author=drone,head_sha=?1,reviewed_sha=NULL,drone=NULL,leased_until=NULL,dispatch_state=NULL WHERE item_id=?2",params![sha,id.0.to_string()])?; status(c,id,KanbanStatus::PendingReview,&now) })
}
pub(crate) fn merge(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    epoch: u64,
    outcome: MergeOutcome,
) -> Result<KanbanStatus, TaskError> {
    let now = store.clock.now().to_rfc3339();
    store.lock()?.with_transaction(TransactionBehavior::Immediate,|tx| { let c=tx.connection();
        let row:Option<(i64,u32,u32,u32,u32)>=c.query_row("SELECT epoch,attempts,max_attempts,merge_failures,max_merge_failures FROM autonomous_tasks WHERE item_id=?1",[id.0.to_string()],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional()?;
        let (actual,attempts,max_attempts,failures,max_failures)=row.ok_or(TaskError::NotFound)?; if u64::try_from(actual).ok()!=Some(epoch) { return Err(invalid("stale epoch")); }
        let current=tree::fetch(c,id)?.status;
        let next=match outcome {
            MergeOutcome::NeedsReReview if current==KanbanStatus::ApprovedForMerge => { c.execute("UPDATE autonomous_tasks SET reviewed_sha=NULL WHERE item_id=?1",[id.0.to_string()])?; KanbanStatus::PendingReview },
            MergeOutcome::StaleBase{..} if current==KanbanStatus::ApprovedForMerge => { c.execute("UPDATE autonomous_tasks SET rebase_retries=rebase_retries+1 WHERE item_id=?1",[id.0.to_string()])?; current },
            MergeOutcome::Merged{new_tip_sha} if current==KanbanStatus::ApprovedForMerge => {
                let allowed:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM merge_intents m JOIN autonomous_tasks a ON a.item_id=m.item_id WHERE m.item_id=?1 AND m.epoch=?2 AND m.candidate_sha=?3 AND (a.reviewed_sha=m.candidate_sha OR (a.reviewed_sha IS NOT NULL AND m.patch_matches_reviewed=1)))",params![id.0.to_string(),actual,new_tip_sha],|r|r.get(0))?;
                if !allowed { return Err(invalid("merge does not match reviewed intent")); }
                c.execute("INSERT INTO integration_state(topic,red,last_green_sha,pending_sha) SELECT topic,0,NULL,candidate_sha FROM merge_intents WHERE item_id=?1 AND epoch=?2 ON CONFLICT(topic) DO UPDATE SET pending_sha=excluded.pending_sha",params![id.0.to_string(),actual])?;
                KanbanStatus::VerifyingIntegration
            },
            MergeOutcome::AlreadyContained{new_tip_sha} if current==KanbanStatus::ApprovedForMerge => {
                let allowed:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM merge_intents m JOIN autonomous_tasks a ON a.item_id=m.item_id WHERE m.item_id=?1 AND m.epoch=?2 AND m.base_sha=?3 AND m.candidate_sha=?3 AND m.patch_matches_reviewed=1 AND a.reviewed_sha IS NOT NULL)",params![id.0.to_string(),actual,new_tip_sha],|r|r.get(0))?;
                if !allowed { return Err(invalid("contained merge does not match intent")); }
                KanbanStatus::Done
            },
            MergeOutcome::RegressionPassed if current==KanbanStatus::VerifyingIntegration => { if c.execute("UPDATE integration_state SET last_green_sha=pending_sha,pending_sha=NULL WHERE topic=(SELECT topic FROM autonomous_tasks WHERE item_id=?1) AND pending_sha IS NOT NULL AND red=0",[id.0.to_string()])? != 1 { return Err(invalid("missing pending integration verification")); } KanbanStatus::Done },
            MergeOutcome::RegressionFailed{..} if current==KanbanStatus::VerifyingIntegration => { if c.execute("UPDATE integration_state SET red=1,pending_sha=NULL WHERE topic=(SELECT topic FROM autonomous_tasks WHERE item_id=?1) AND pending_sha IS NOT NULL",[id.0.to_string()])? != 1 { return Err(invalid("missing pending integration verification")); } c.execute("UPDATE autonomous_tasks SET merge_failures=merge_failures+1 WHERE item_id=?1",[id.0.to_string()])?; if failures+1<max_failures && attempts<max_attempts { KanbanStatus::Todo } else { KanbanStatus::Blocked } },
            MergeOutcome::Conflict{..}|MergeOutcome::TestFailed{..} if current==KanbanStatus::ApprovedForMerge => { c.execute("UPDATE autonomous_tasks SET merge_failures=merge_failures+1 WHERE item_id=?1",[id.0.to_string()])?; if failures+1<max_failures && attempts<max_attempts { KanbanStatus::Todo } else { KanbanStatus::Blocked } },
            _ => return Err(invalid("invalid merge transition"))
        };
        if matches!(current, KanbanStatus::ApprovedForMerge | KanbanStatus::VerifyingIntegration) && next != KanbanStatus::VerifyingIntegration {
            c.execute("DELETE FROM merge_intents WHERE item_id=?1 AND epoch=?2",params![id.0.to_string(),actual])?;
        }
        if next!=current { status(c,id,next,&now)?; } Ok(next) })
}
pub(crate) fn discover(
    store: &SqliteTaskStore,
    req: DiscoveredItemRequest,
) -> Result<Option<WorkItem>, TaskError> {
    if req.title.trim().is_empty()
        || req.repo_id.is_empty()
        || req.category.is_empty()
        || req.drone_id.is_empty()
        || req.max_attempts == 0
        || req.max_merge_failures == 0
    {
        return Err(invalid("invalid discovery"));
    }
    if req.test_id.trim().is_empty() || req.failure_class.trim().is_empty() {
        return Err(invalid("invalid finding identity"));
    }
    let fingerprint = encoded(&(
        req.repo_id.trim(),
        req.test_id.trim(),
        req.spec_ref.as_deref().map(str::trim),
        req.failure_class.trim(),
    ))?;
    let now = store.clock.now();
    store.lock()?.with_transaction(TransactionBehavior::Immediate,|tx| { let c=tx.connection();
        let anchor=tree::find_topic(c,&req.topic)?.ok_or(TaskError::NotFound)?;
        tree::fetch(c, &req.parent)?;
        let within:bool=c.query_row("WITH RECURSIVE children(id) AS (SELECT id FROM work_items WHERE id=?1 UNION SELECT e.child_id FROM work_item_edges e JOIN children ON e.parent_id=children.id WHERE e.is_primary=1) SELECT EXISTS(SELECT 1 FROM children WHERE id=?2)",params![anchor.id.0.to_string(),req.parent.0.to_string()],|r|r.get(0))?;
        if !within { return Err(invalid("parent outside topic")); }
        let exists:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM autonomous_tasks WHERE topic=?1 AND fingerprint=?2)",params![req.topic.as_str(),fingerprint],|r|r.get(0))?; if exists { return Ok(None); }
        let item=tree::insert(c,CreateWorkItem { kind:WorkItemKind::Task,title:req.title,parent:Some(req.parent),status:KanbanStatus::Proposed },now)?;
        c.execute("INSERT INTO autonomous_tasks(item_id,topic,repo_id,category,priority,deps,zones,approved,origin,max_attempts,max_merge_failures,fingerprint,discovery_excerpt) VALUES (?1,?2,?3,?4,0,'[]','[]',0,?5,?6,?7,?8,?9)",params![item.id.0.to_string(),req.topic.as_str(),req.repo_id,req.category,encoded(&TaskOrigin::Discovery{cycle:req.cycle,drone_id:req.drone_id})?,req.max_attempts,req.max_merge_failures,fingerprint,req.excerpt])?; Ok(Some(item)) })
}
