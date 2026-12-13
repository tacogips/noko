use noko_sqlitex::turso::params;
use std::sync::atomic::{AtomicBool, Ordering};

use noko_session::{
    AcceptedReviewReceipt, ExecutionId, SessionId, SessionSnapshot, SessionStore, StoreError,
};
use noko_store_sqlite::SqliteStore;
use serde_json::{Value, json};

pub(super) struct OwnedFirst<'a> {
    store: &'a SqliteStore,
    admission: &'a Value,
    created: AtomicBool,
}

impl<'a> OwnedFirst<'a> {
    pub(super) fn new(store: &'a SqliteStore, admission: &'a Value) -> Self {
        Self {
            store,
            admission,
            created: AtomicBool::new(false),
        }
    }
}

impl SessionStore for OwnedFirst<'_> {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
    }

    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        if !self.created.swap(true, Ordering::SeqCst) {
            self.store.create_owned_snapshot_with_admission(
                snapshot,
                "owner",
                "trusted",
                self.admission,
            )
        } else {
            self.store.save(snapshot)
        }
    }

    fn review_receipt(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<Option<AcceptedReviewReceipt>, StoreError> {
        self.store.review_receipt(session, execution)
    }
}

pub(super) fn tampered_loop_admissions(snapshot: &SessionSnapshot) -> [SessionSnapshot; 3] {
    let mut deleted = snapshot.clone();
    let mut edited = snapshot.clone();
    let mut steps = snapshot.clone();
    deleted
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("_nokoLoopOverrideVersion");
    deleted.metadata["_nokoRecoveryWitness"]
        .as_object_mut()
        .unwrap()
        .remove("loopOverride");
    deleted.metadata["_nokoRecoveryWitness"]["maxLoopIterations"] = json!(0);
    edited.metadata["_nokoLoopOverrideVersion"]["input"] = json!(3);
    edited.metadata["_nokoRecoveryWitness"]["loopOverride"]["input"] = json!(3);
    edited.metadata["_nokoRecoveryWitness"]["maxLoopIterations"] = json!(3);
    steps.metadata["_nokoRecoveryWitness"]["maxSteps"] = json!(3);
    [deleted, edited, steps]
}

pub(super) fn tampered_timeout_admissions(snapshot: &SessionSnapshot) -> [SessionSnapshot; 2] {
    let mut removed = snapshot.clone();
    removed
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("_nokoDefaultTimeoutVersion");
    removed.metadata["_nokoRecoveryWitness"]
        .as_object_mut()
        .unwrap()
        .remove("defaultTimeoutMs");
    let mut edited = snapshot.clone();
    edited.metadata["_nokoRecoveryWitness"]["defaultTimeoutMs"] = json!(30001);
    [removed, edited]
}

pub(super) fn set_admission(root: &std::path::Path, id: &SessionId, value: &Value) {
    let db = noko_store_sqlite::schema::open(root).unwrap();
    db.connection()
        .execute(
            "UPDATE workflow_execution_admissions SET admission_json=?1 WHERE session_id=?2",
            params![serde_json::to_vec(value).unwrap(), id.as_str()],
        )
        .unwrap();
}
