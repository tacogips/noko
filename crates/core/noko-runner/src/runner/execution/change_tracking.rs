//! Runner side of fanout `changeTracking`, following Riela: a dispatch baseline
//! per branch, a snapshot before and after every branch node, and one reduction
//! delivered on the join as `changeEvidence`.
use super::*;
use crate::runner::fanout::FanoutWave;
use crate::runner::fanout::change_evidence::{
    EvidenceStore, FailureCode, Selection, SnapshotFailure, resolve_selection,
};
use noko_workflow::fanout::FanoutDeclaration;

/// Input snapshot and runtime variable key of the latest pre-node record.
pub(crate) const EVIDENCE_PATH_KEY: &str = "fanoutChangeEvidencePath";

/// Capture context of one branch run, inherited by its cross-workflow callees.
#[derive(Clone)]
pub(super) struct BranchChanges {
    store: Arc<EvidenceStore>,
    index: usize,
    id: String,
    selection: Selection,
}

impl BranchChanges {
    fn capture(&self, label: &str) -> Result<String, SnapshotFailure> {
        self.store
            .capture(self.index, &self.id, &self.selection, label)
            .map(|path| path.to_string_lossy().into_owned())
    }

    /// Baseline of a branch that became ready after dispatch. A rejection is
    /// kept as evidence; the branch's own first capture fails it.
    pub(super) fn baseline(&self) {
        let _recorded = self.capture("fanout-dispatch");
    }
}

/// Record the pre-node snapshot and expose its path on the new attempt.
pub(super) fn before_step(
    changes: Option<&BranchChanges>,
    step: &StepId,
    execution: &mut StepExecution,
) -> Result<(), SnapshotFailure> {
    let Some(changes) = changes else {
        return Ok(());
    };
    let path = changes.capture(&format!("before:{step}"))?;
    if execution.input_snapshot.is_null() {
        execution.input_snapshot = Value::Object(Default::default());
    }
    if let Some(input) = execution.input_snapshot.as_object_mut() {
        input.insert(EVIDENCE_PATH_KEY.into(), Value::String(path));
    }
    Ok(())
}

/// Record the post-node snapshot, before the node's publication commits.
pub(super) fn after_step(
    changes: Option<&BranchChanges>,
    step: &StepId,
) -> Result<(), SnapshotFailure> {
    changes.map_or(Ok(()), |changes| {
        changes.capture(&format!("after:{step}")).map(drop)
    })
}

/// Session failure class of a rejected capture.
pub(super) fn failure_kind(failure: &SnapshotFailure) -> FailureKind {
    match failure.code {
        FailureCode::PolicyBlocked => FailureKind::PolicyBlocked,
        FailureCode::ProviderError | FailureCode::InvalidOutput => FailureKind::AdapterFailure,
    }
}

/// Open the evidence directory of one fanout group run. The identity depends
/// only on durable values, so a resumed run reopens the same directory.
fn open(
    runtime: &SequentialRun<'_>,
    session: &SessionId,
    execution: &ExecutionId,
    group: &str,
) -> Result<Arc<EvidenceStore>, SnapshotFailure> {
    let root = runtime
        .driver
        .fanout_workspace_root()
        .ok_or_else(|| SnapshotFailure {
            code: FailureCode::PolicyBlocked,
            reason: "fanout changeTracking requires a host-bound fanoutWorkspaceRoot".into(),
            context: Box::default(),
        })?;
    let id = noko_session::dispatch_digest(&serde_json::json!([session, execution, group]));
    EvidenceStore::open(root, &id).map(Arc::new)
}

/// Before the wave is pinned, resolve every selection and record the baseline of
/// each initially ready branch, so that no writer starts under a rejected one.
pub(super) fn preflight(
    runtime: &SequentialRun<'_>,
    declaration: &FanoutDeclaration,
    session: &SessionId,
    execution: &ExecutionId,
    wave: &FanoutWave,
) -> Result<(), SnapshotFailure> {
    let Some(tracking) = &declaration.change_tracking else {
        return Ok(());
    };
    if wave.branches.is_empty() {
        return Ok(());
    }
    let store = open(runtime, session, execution, &wave.group_id)?;
    let selections = wave
        .branches
        .iter()
        .map(|branch| resolve_selection(&branch.item, tracking))
        .collect::<Result<Vec<_>, _>>()?;
    for (branch, selection) in wave.branches.iter().zip(&selections) {
        if branch.depends_on.is_empty() {
            store.capture(branch.index, &branch.id, selection, "fanout-dispatch")?;
        }
    }
    Ok(())
}

/// Change tracking of one pinned wave.
pub(super) struct WaveTracking {
    store: Arc<EvidenceStore>,
    branches: Vec<BranchChanges>,
    inline_limit: Option<u64>,
}

impl WaveTracking {
    /// `items` are the pinned branch indices, identifiers and items.
    pub(super) fn bind<'a>(
        runtime: &SequentialRun<'_>,
        declaration: &FanoutDeclaration,
        session: &SessionId,
        execution: &ExecutionId,
        items: impl ExactSizeIterator<Item = (usize, &'a str, &'a Value)>,
    ) -> Result<Option<Self>, SnapshotFailure> {
        let Some(tracking) = &declaration.change_tracking else {
            return Ok(None);
        };
        if items.len() == 0 {
            return Ok(None);
        }
        let group = declaration.group_id.as_deref().unwrap_or_default();
        let store = open(runtime, session, execution, group)?;
        let branches = items
            .map(|(index, id, item)| {
                Ok(BranchChanges {
                    store: store.clone(),
                    index,
                    id: id.to_owned(),
                    selection: resolve_selection(item, tracking)?,
                })
            })
            .collect::<Result<Vec<_>, SnapshotFailure>>()?;
        Ok(Some(Self {
            store,
            branches,
            inline_limit: tracking.observation_inline_limit,
        }))
    }

    pub(super) fn branch(&self, index: usize) -> Option<&BranchChanges> {
        self.branches.iter().find(|branch| branch.index == index)
    }

    /// The `changeEvidence` object of the join.
    pub(super) fn reduce(&self) -> Result<Value, SnapshotFailure> {
        self.store.reduce(self.inline_limit)
    }
}
