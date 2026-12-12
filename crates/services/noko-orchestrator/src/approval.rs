//! Persistent, content-bound authorization for mutating drone launches.
use crate::{
    caps::{
        ApprovalIssuer, ApprovalToken, LaunchDigest, LaunchInputs, ResolvedLaunchPlan,
        WorkflowOrigin, WorkspaceSnapshot,
    },
    ids::ProposalId,
};
use noko_clock::{Clock, InstantUtc};
use noko_sqlitex::Database;
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS proposals (proposal_id TEXT PRIMARY KEY, drone_id TEXT NOT NULL, digest TEXT NOT NULL, preview_json TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL, decided_at INTEGER, origin TEXT NOT NULL); CREATE TABLE IF NOT EXISTS approval_tokens (digest TEXT NOT NULL, issuer TEXT NOT NULL, origin TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(digest, issuer, origin));";
const EXPIRY_SECONDS: i64 = 24 * 60 * 60;

/// Persona authorization settings. Generated mutations always require a human.
#[derive(Debug, Clone, Copy)]
pub struct PersonaApprovalFlags {
    pub auto_approve_registered_mutations: bool,
    pub auto_approve_archetype_mutations: bool,
}
impl Default for PersonaApprovalFlags {
    fn default() -> Self {
        Self {
            auto_approve_registered_mutations: true,
            auto_approve_archetype_mutations: false,
        }
    }
}
/// Decision for a fully resolved launch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApprovalDecision {
    NotRequired,
    AutoIssued(ApprovalToken),
    HumanRequired(ProposalId),
}
/// A human decision on a pending proposal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProposalDecision {
    Approve,
    Reject,
}
/// Persistent proposal state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ProposalStatus {
    Pending,
    Approved,
    Rejected,
    Expired,
}
/// A redacted proposal suitable for display.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Proposal {
    pub proposal_id: ProposalId,
    pub drone_id: crate::ids::DroneId,
    pub digest: LaunchDigest,
    pub preview_json: Value,
    pub status: ProposalStatus,
    pub created_at: i64,
    pub decided_at: Option<i64>,
}
/// Approval and storage failures.
#[derive(Debug, thiserror::Error)]
pub enum ApprovalError {
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("proposal does not exist")]
    NotFound,
    #[error("proposal is already resolved")]
    AlreadyDecided,
    #[error("proposal has expired")]
    Expired,
    #[error("launch content has drifted")]
    Drift,
    #[error("approval is missing, revoked, or invalid")]
    Denied,
    #[error("launch is invalid or violates policy")]
    InvalidPlan,
    #[error("invalid stored proposal")]
    InvalidStoredProposal,
}
/// Durable authority. The caller supplies both clock and any secrets to redact.
pub struct ApprovalAuthority<'a> {
    db: Database,
    clock: &'a dyn Clock,
    redactor: noko_redact::Redactor,
}
impl<'a> ApprovalAuthority<'a> {
    pub fn new(db: Database, clock: &'a dyn Clock, redactor: noko_redact::Redactor) -> Self {
        Self {
            db,
            clock,
            redactor,
        }
    }
    pub(crate) fn load_pending(
        &self,
        id: ProposalId,
    ) -> Result<Option<crate::send::PendingLaunch>, ApprovalError> {
        let value: Option<String> = self
            .db
            .connection()
            .query_row(
                "SELECT continuation_json FROM pending_launches WHERE proposal_id=?1",
                [id.to_string()],
                |r| r.get(0),
            )
            .optional()?;
        value
            .map(|json| serde_json::from_str(&json).map_err(ApprovalError::from))
            .transpose()
    }
    pub(crate) fn clear_pending(&self, id: ProposalId) -> Result<(), ApprovalError> {
        self.db.connection().execute(
            "DELETE FROM pending_launches WHERE proposal_id=?1",
            [id.to_string()],
        )?;
        Ok(())
    }
    pub(crate) fn proposal_for_dispatch(
        &self,
        id: crate::ids::DroneId,
    ) -> Result<Option<ProposalId>, ApprovalError> {
        let id: Option<String> = self
            .db
            .connection()
            .query_row(
                "SELECT proposal_id FROM send_proposals WHERE dispatch_id=?1",
                [id.to_string()],
                |r| r.get(0),
            )
            .optional()?;
        id.map(|id| id.parse().map_err(|_| ApprovalError::InvalidStoredProposal))
            .transpose()
    }

    /// Evaluate and persist a proposal or policy token as appropriate.
    pub fn evaluate(
        &mut self,
        plan: &ResolvedLaunchPlan,
        flags: &PersonaApprovalFlags,
    ) -> Result<ApprovalDecision, ApprovalError> {
        self.evaluate_inner(plan, flags, None)
    }

    pub(crate) fn evaluate_for_dispatch(
        &mut self,
        plan: &ResolvedLaunchPlan,
        flags: &PersonaApprovalFlags,
        pending: &crate::send::PendingLaunch,
    ) -> Result<ApprovalDecision, ApprovalError> {
        if let Some(id) = self.proposal_for_dispatch(plan.drone_id)? {
            return Ok(ApprovalDecision::HumanRequired(id));
        }
        self.evaluate_inner(plan, flags, Some(pending))
    }

    fn evaluate_inner(
        &mut self,
        plan: &ResolvedLaunchPlan,
        flags: &PersonaApprovalFlags,
        pending: Option<&crate::send::PendingLaunch>,
    ) -> Result<ApprovalDecision, ApprovalError> {
        if !plan.static_valid || !plan.policy_satisfied {
            return Err(ApprovalError::InvalidPlan);
        }
        verify_definition(plan)?;
        let digest = digest(plan)?;
        if digest != plan.digest {
            return Err(ApprovalError::Drift);
        }
        if !plan.caps.is_mutating() {
            return Ok(ApprovalDecision::NotRequired);
        }
        let auto = match plan.origin {
            WorkflowOrigin::Registered => flags.auto_approve_registered_mutations,
            WorkflowOrigin::Archetype => flags.auto_approve_archetype_mutations,
            WorkflowOrigin::Generated => false,
        };
        if auto {
            let tx = self
                .db
                .connection_mut()
                .transaction_with_behavior(TransactionBehavior::Immediate)?;
            let grant_id = uuid::Uuid::now_v7().to_string();
            tx.execute(
                "INSERT OR IGNORE INTO approval_tokens(grant_id,digest,issuer,origin) VALUES (?1,?2,'Policy',?3)",
                params![grant_id, digest.0, origin_name(plan.origin)],
            )?;
            let (grant_id, revoked): (String, bool) = tx.query_row(
                "SELECT grant_id,revoked FROM approval_tokens WHERE digest=?1 AND issuer='Policy' AND origin=?2",
                params![digest.0, origin_name(plan.origin)],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            tx.commit()?;
            if !revoked {
                return Ok(ApprovalDecision::AutoIssued(ApprovalToken {
                    grant_id,
                    digest: digest.clone(),
                    revoked: false,
                    issuer: ApprovalIssuer::Policy,
                }));
            }
        }
        let proposal_id = ProposalId::try_from(uuid::Uuid::now_v7())
            .map_err(|_| ApprovalError::InvalidStoredProposal)?;
        let nodes: Vec<Value> = plan
            .definition
            .get("nodes")
            .and_then(Value::as_array)
            .map(|nodes| {
                nodes
                    .iter()
                    .map(|n| json!({"id":n.get("id"),"kind":n.get("kind")}))
                    .collect()
            })
            .unwrap_or_default();
        let workspace = match plan.workspace {
            WorkspaceSnapshot::None => "none",
            WorkspaceSnapshot::Local { .. } => "local",
            WorkspaceSnapshot::Worktree { .. } => "worktree",
            WorkspaceSnapshot::Remote { .. } => "remote",
        };
        let preview = json!({"nodes":nodes,"caps":plan.caps,"effective_policy":plan.effective_policy,"workspace":workspace});
        let preview = self.redactor.redact_str(&serde_json::to_string(&preview)?);
        let tx = self
            .db
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if pending.is_some() {
            let existing: Option<String> = tx
                .query_row(
                    "SELECT proposal_id FROM send_proposals WHERE dispatch_id=?1",
                    [plan.drone_id.to_string()],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(existing) = existing {
                let id = existing
                    .parse()
                    .map_err(|_| ApprovalError::InvalidStoredProposal)?;
                tx.commit()?;
                return Ok(ApprovalDecision::HumanRequired(id));
            }
        }
        tx.execute("INSERT INTO proposals(proposal_id,drone_id,digest,preview_json,status,created_at,origin) VALUES (?1,?2,?3,?4,'Pending',?5,?6)", params![proposal_id.to_string(),plan.drone_id.to_string(),digest.0,preview,self.clock.now().timestamp(),origin_name(plan.origin)])?;
        if let Some(pending) = pending {
            tx.execute(
                "INSERT INTO pending_launches VALUES (?1,?2)",
                params![proposal_id.to_string(), serde_json::to_string(pending)?],
            )?;
            tx.execute(
                "INSERT INTO send_proposals VALUES (?1,?2)",
                params![plan.drone_id.to_string(), proposal_id.to_string()],
            )?;
        }
        tx.commit()?;
        Ok(ApprovalDecision::HumanRequired(proposal_id))
    }
    /// Load a persisted proposal.
    pub fn proposal(&self, id: ProposalId) -> Result<Proposal, ApprovalError> {
        let data = self.db.connection().query_row("SELECT drone_id,digest,preview_json,status,created_at,decided_at FROM proposals WHERE proposal_id=?1", [id.to_string()], |r| Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,String>(3)?,r.get::<_,i64>(4)?,r.get::<_,Option<i64>>(5)?))).optional()?.ok_or(ApprovalError::NotFound)?;
        let status = match data.3.as_str() {
            "Pending" if self.clock.now().timestamp() >= data.4.saturating_add(EXPIRY_SECONDS) => {
                ProposalStatus::Expired
            }
            "Pending" => ProposalStatus::Pending,
            "Approved" => ProposalStatus::Approved,
            "Rejected" => ProposalStatus::Rejected,
            "Expired" => ProposalStatus::Expired,
            _ => return Err(ApprovalError::InvalidStoredProposal),
        };
        Ok(Proposal {
            proposal_id: id,
            drone_id: data
                .0
                .parse()
                .map_err(|_| ApprovalError::InvalidStoredProposal)?,
            digest: LaunchDigest(data.1),
            preview_json: serde_json::from_str(&data.2)?,
            status,
            created_at: data.4,
            decided_at: data.5,
        })
    }
    /// Resolve exactly once under an immediate SQLite transaction.
    pub fn decide(
        &mut self,
        id: ProposalId,
        decision: ProposalDecision,
        now: InstantUtc,
    ) -> Result<Option<ApprovalToken>, ApprovalError> {
        let tx = self
            .db
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let row = tx
            .query_row(
                "SELECT digest,status,created_at,origin FROM proposals WHERE proposal_id=?1",
                [id.to_string()],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, String>(3)?,
                    ))
                },
            )
            .optional()?
            .ok_or(ApprovalError::NotFound)?;
        if row.1 != "Pending" {
            return Err(ApprovalError::AlreadyDecided);
        }
        let time = now.timestamp();
        if time >= row.2.saturating_add(EXPIRY_SECONDS) {
            tx.execute(
                "UPDATE proposals SET status='Expired',decided_at=?2 WHERE proposal_id=?1",
                params![id.to_string(), time],
            )?;
            tx.commit()?;
            return Err(ApprovalError::Expired);
        }
        let status = match decision {
            ProposalDecision::Approve => "Approved",
            ProposalDecision::Reject => "Rejected",
        };
        tx.execute(
            "UPDATE proposals SET status=?2,decided_at=?3 WHERE proposal_id=?1",
            params![id.to_string(), status, time],
        )?;
        let token = if decision == ProposalDecision::Approve {
            let grant_id = uuid::Uuid::now_v7().to_string();
            tx.execute(
                "INSERT INTO approval_tokens(grant_id,digest,issuer,origin) VALUES (?1,?2,'Human',?3)",
                params![grant_id, row.0, row.3],
            )?;
            Some(ApprovalToken {
                grant_id,
                digest: LaunchDigest(row.0),
                revoked: false,
                issuer: ApprovalIssuer::Human,
            })
        } else {
            None
        };
        tx.commit()?;
        Ok(token)
    }
    /// Revoke a token durably, including all copies of it.
    pub fn revoke(&mut self, token: &ApprovalToken) -> Result<(), ApprovalError> {
        let issuer = issuer_name(token.issuer);
        if self.db.connection().execute(
            "UPDATE approval_tokens SET revoked=1 WHERE grant_id=?1 AND digest=?2 AND issuer=?3",
            params![token.grant_id, token.digest.0, issuer],
        )? == 0
        {
            return Err(ApprovalError::Denied);
        }
        Ok(())
    }
    /// Recompute launch identity immediately before execution and reject revoked grants.
    pub fn verify_at_launch(
        &self,
        plan: &ResolvedLaunchPlan,
        token: Option<&ApprovalToken>,
    ) -> Result<(), ApprovalError> {
        if !plan.static_valid || !plan.policy_satisfied {
            return Err(ApprovalError::InvalidPlan);
        }
        verify_definition(plan)?;
        let current = digest(plan)?;
        if current != plan.digest {
            return Err(ApprovalError::Drift);
        }
        if !plan.caps.is_mutating() {
            return Ok(());
        }
        let token = token.ok_or(ApprovalError::Denied)?;
        if token.digest != current {
            return Err(ApprovalError::Drift);
        }
        if token.revoked
            || (plan.origin == WorkflowOrigin::Generated && token.issuer != ApprovalIssuer::Human)
        {
            return Err(ApprovalError::Denied);
        }
        let revoked = self
            .db
            .connection()
            .query_row(
                "SELECT revoked FROM approval_tokens WHERE digest=?1 AND issuer=?2 AND origin=?3 AND grant_id=?4",
                params![
                    token.digest.0,
                    issuer_name(token.issuer),
                    origin_name(plan.origin),
                    token.grant_id
                ],
                |r| r.get::<_, bool>(0),
            )
            .optional()?;
        if revoked != Some(false) {
            return Err(ApprovalError::Denied);
        }
        Ok(())
    }
}
fn issuer_name(issuer: ApprovalIssuer) -> &'static str {
    match issuer {
        ApprovalIssuer::Human => "Human",
        ApprovalIssuer::Policy => "Policy",
    }
}
fn digest(plan: &ResolvedLaunchPlan) -> Result<LaunchDigest, serde_json::Error> {
    LaunchDigest::compute(&LaunchInputs {
        payloads: plan.payloads.clone(),
        workflow_sha256: plan.definition_sha256.clone(),
        params: plan.params.clone(),
        workspace_snapshot: plan.workspace.clone(),
        executor: plan.executor.clone(),
        effective_policy: plan.effective_policy.clone(),
    })
}

fn origin_name(origin: WorkflowOrigin) -> &'static str {
    match origin {
        WorkflowOrigin::Registered => "Registered",
        WorkflowOrigin::Archetype => "Archetype",
        WorkflowOrigin::Generated => "Generated",
    }
}

/// Confirm that the executable definition and its mechanical capabilities are unchanged.
fn verify_definition(plan: &ResolvedLaunchPlan) -> Result<(), ApprovalError> {
    use std::fmt::Write;
    let bytes = crate::resolver::canonical_definition_bytes(&plan.definition)?;
    let hash = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut expected = String::with_capacity(64);
    for byte in hash.as_ref() {
        let _ = write!(expected, "{byte:02x}");
    }
    if expected != plan.definition_sha256
        || crate::resolver::derive_caps(&plan.definition) != plan.caps
    {
        return Err(ApprovalError::Drift);
    }
    Ok(())
}
