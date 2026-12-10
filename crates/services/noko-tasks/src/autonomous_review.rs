use crate::{
    KanbanStatus, MergeIntentRecord, ReviewClaim, ReviewVerdict, SqliteTaskStore, TaskError,
    TopicId, WorkItemId,
    autonomous::{encoded, invalid, parse_id, status, valid_zones},
    tree,
};
use noko_sqlitex::TransactionBehavior;
use rusqlite::{OptionalExtension, params};

pub(crate) fn claim(
    store: &SqliteTaskStore,
    topic: &TopicId,
    reviewer: &str,
    until: i64,
) -> Result<Option<ReviewClaim>, TaskError> {
    if reviewer.is_empty() {
        return Err(invalid("empty reviewer"));
    }
    let now = store.clock.now().timestamp_millis();
    if until <= now {
        return Err(invalid("review lease must be in the future"));
    }
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| {
        let c = tx.connection();
        let row: Option<(String, i64, String)> = c.query_row(
            "SELECT a.item_id,a.epoch,a.head_sha FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.topic=?1 AND w.status='\"PendingReview\"' AND a.author<>?2 AND (a.reviewer IS NULL OR a.review_lease_until<=?3) ORDER BY w.created_at,w.id LIMIT 1",
            params![topic.as_str(), reviewer, now], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).optional()?;
        let Some((id, epoch, head_sha)) = row else { return Ok(None); };
        c.execute("UPDATE autonomous_tasks SET reviewer=?1,review_lease_until=?2 WHERE item_id=?3", params![reviewer, until, id])?;
        Ok(Some(ReviewClaim { item: tree::fetch(c, &parse_id(&id)?)?, epoch: u64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?, head_sha, reviewer_id: reviewer.to_owned() }))
    })
}
pub(crate) fn review(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    epoch: u64,
    reviewer: &str,
    verdict: ReviewVerdict,
) -> Result<KanbanStatus, TaskError> {
    if verdict.writes_workspace {
        return Err(invalid("reviewer must be read only"));
    }
    let now = store.clock.now();
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| {
        let c = tx.connection();
        let row: Option<(String,u32,u32)> = c.query_row("SELECT a.head_sha,a.attempts,a.max_attempts FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.item_id=?1 AND a.epoch=?2 AND a.reviewer=?3 AND a.author<>?3 AND a.review_lease_until>?4 AND w.status='\"PendingReview\"'",params![id.0.to_string(),i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?,reviewer,now.timestamp_millis()],|r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        let (sha,attempts,max) = row.ok_or_else(|| invalid("invalid review claim"))?;
        let next = if verdict.passed && verdict.diff_within_zones { KanbanStatus::ApprovedForMerge } else if attempts<max { KanbanStatus::Todo } else { KanbanStatus::Blocked };
        c.execute("UPDATE autonomous_tasks SET reviewer=NULL,review_lease_until=NULL,reviewed_sha=?1,head_sha=CASE WHEN ?1 IS NULL THEN NULL ELSE head_sha END WHERE item_id=?2", params![if next==KanbanStatus::ApprovedForMerge {Some(sha)} else {None},id.0.to_string()])?;
        status(c,id,next,&now.to_rfc3339())?;
        Ok(next)
    })
}
pub(crate) fn approve(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    zones: Vec<String>,
    digest: &str,
) -> Result<(), TaskError> {
    if !valid_zones(&zones) || digest.trim().is_empty() {
        return Err(invalid("invalid approval"));
    }
    let now = store.clock.now().to_rfc3339();
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| {
        let c=tx.connection();
        if tree::fetch(c,id)?.status != KanbanStatus::Proposed { return Err(invalid("expected proposed task")); }
        if c.execute("UPDATE autonomous_tasks SET zones=?1,approved=1,approval_digest=?2 WHERE item_id=?3",params![encoded(&zones)?,digest,id.0.to_string()])? != 1 { return Err(TaskError::NotFound); }
        status(c,id,KanbanStatus::Todo,&now)
    })
}
pub(crate) fn reviewed_sha(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    epoch: u64,
) -> Result<String, TaskError> {
    store.lock()?.connection().query_row("SELECT a.reviewed_sha FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.item_id=?1 AND a.epoch=?2 AND w.status='\"ApprovedForMerge\"' AND a.reviewed_sha IS NOT NULL",params![id.0.to_string(),i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?],|r|r.get(0)).optional()?.ok_or_else(|| invalid("task not approved at epoch"))
}
pub(crate) fn intent(store: &SqliteTaskStore, intent: MergeIntentRecord) -> Result<(), TaskError> {
    if intent.base_sha.is_empty() || intent.candidate_sha.is_empty() {
        return Err(invalid("empty merge sha"));
    }
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| {
        let c=tx.connection();
        let unavailable:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM integration_state WHERE topic=?1 AND (red=1 OR pending_sha IS NOT NULL))",[intent.topic.as_str()],|r|r.get(0))?;
        if unavailable { return Err(invalid("integration is red or awaiting verification")); }
        let ok:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.item_id=?1 AND a.topic=?2 AND a.epoch=?3 AND a.reviewed_sha IS NOT NULL AND w.status='\"ApprovedForMerge\"')",params![intent.item.0.to_string(),intent.topic.as_str(),i64::try_from(intent.epoch).map_err(|_| invalid("invalid epoch"))?],|r|r.get(0))?;
        if !ok { return Err(invalid("invalid merge intent")); }
        c.execute("INSERT INTO merge_intents(topic,item_id,epoch,base_sha,candidate_sha,patch_matches_reviewed) VALUES (?1,?2,?3,?4,?5,?6)",params![intent.topic.as_str(),intent.item.0.to_string(),i64::try_from(intent.epoch).map_err(|_| invalid("invalid epoch"))?,intent.base_sha,intent.candidate_sha,intent.patch_matches_reviewed])?;
        Ok(())
    })
}
pub(crate) fn get_intent(
    store: &SqliteTaskStore,
    topic: &TopicId,
) -> Result<Option<MergeIntentRecord>, TaskError> {
    let lock = store.lock()?;
    let row:Option<(String,i64,String,String,bool)>=lock.connection().query_row("SELECT item_id,epoch,base_sha,candidate_sha,patch_matches_reviewed FROM merge_intents WHERE topic=?1",[topic.as_str()],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional()?;
    row.map(
        |(id, epoch, base_sha, candidate_sha, patch_matches_reviewed)| {
            Ok(MergeIntentRecord {
                item: parse_id(&id)?,
                epoch: u64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?,
                topic: topic.clone(),
                base_sha,
                candidate_sha,
                patch_matches_reviewed,
            })
        },
    )
    .transpose()
}
pub(crate) fn abort(store: &SqliteTaskStore, id: &WorkItemId, epoch: u64) -> Result<(), TaskError> {
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            if tx.connection().execute(
                "DELETE FROM merge_intents WHERE item_id=?1 AND epoch=?2",
                params![
                    id.0.to_string(),
                    i64::try_from(epoch).map_err(|_| invalid("invalid epoch"))?
                ],
            )? != 1
            {
                return Err(invalid("merge intent not found or stale epoch"));
            }
            Ok(())
        })
}
