use crate::{
    delivery::{self, OutboxHead},
    dispatch::{self, LaunchPhase},
    store::{self, SpecialistError, SqliteSpecialistStore, TaskState},
};
use chrono::{DateTime, Utc};
use noko_session::SessionSnapshot;
use noko_store_sqlite::Tx;

impl SqliteSpecialistStore<'_> {
    pub fn init_schema_tx(&self, tx: &mut Tx<'_>) -> Result<(), SpecialistError> {
        store::init_schema_tx(tx)
    }
    pub fn ingest_request_tx(
        &self,
        tx: &mut Tx<'_>,
        id: &str,
        principal: &str,
        payload: &[u8],
        now: DateTime<Utc>,
    ) -> Result<bool, SpecialistError> {
        store::ingest_request_tx(tx, id, principal, payload, now)
    }
    pub fn claim_tx(
        &self,
        tx: &mut Tx<'_>,
        id: &str,
        version: i64,
        owner: &str,
        capacity: i64,
        now: DateTime<Utc>,
    ) -> Result<(), SpecialistError> {
        store::claim_tx(tx, id, version, owner, capacity, now)
    }
    pub fn transition_tx(
        &self,
        tx: &mut Tx<'_>,
        id: &str,
        version: i64,
        from: TaskState,
        to: TaskState,
        now: DateTime<Utc>,
    ) -> Result<(), SpecialistError> {
        store::transition_tx(tx, id, version, from, to, now)
    }
    pub fn reserve_dispatch_tx(
        &self,
        tx: &mut Tx<'_>,
        id: &str,
        task: &str,
        child: &SessionSnapshot,
    ) -> Result<(), SpecialistError> {
        dispatch::reserve_dispatch_tx(tx, id, task, child)
    }
    pub fn advance_launch_phase_tx(
        &self,
        tx: &mut Tx<'_>,
        id: &str,
        phase: LaunchPhase,
    ) -> Result<(), SpecialistError> {
        dispatch::advance_launch_phase_tx(tx, id, phase)
    }
    pub fn reopen_unstarted_tx(&self, tx: &mut Tx<'_>, id: &str) -> Result<(), SpecialistError> {
        dispatch::reopen_unstarted_tx(tx, id)
    }
    pub fn reopen_capacity_wait_tx(
        &self,
        tx: &mut Tx<'_>,
        id: &str,
        version: i64,
        now: DateTime<Utc>,
    ) -> Result<(), SpecialistError> {
        store::reopen_capacity_wait_tx(tx, id, version, now)
    }
    pub fn select_outbox_head_tx(
        &self,
        tx: &Tx<'_>,
        task: &str,
        destination: &str,
        now: DateTime<Utc>,
    ) -> Result<Option<OutboxHead>, SpecialistError> {
        Ok(delivery::select_outbox_head_tx(tx, task, destination, now)?)
    }
    pub fn begin_delivery_tx(
        &self,
        tx: &mut Tx<'_>,
        head: &OutboxHead,
        now: DateTime<Utc>,
        stale_after: DateTime<Utc>,
    ) -> Result<Option<i64>, SpecialistError> {
        Ok(delivery::begin_delivery_tx(tx, head, now, stale_after)?)
    }
    pub fn complete_delivery_tx(
        &self,
        tx: &mut Tx<'_>,
        seq: i64,
        generation: i64,
    ) -> Result<(), SpecialistError> {
        delivery::complete_delivery_tx(tx, seq, generation)
    }
    pub fn fail_delivery_tx(
        &self,
        tx: &mut Tx<'_>,
        seq: i64,
        generation: i64,
        now: DateTime<Utc>,
        retry: Option<i64>,
    ) -> Result<bool, SpecialistError> {
        Ok(delivery::fail_delivery_tx(tx, seq, generation, now, retry)?)
    }
    pub fn fence_stale_delivering_tx(
        &self,
        tx: &mut Tx<'_>,
        now: DateTime<Utc>,
    ) -> Result<usize, SpecialistError> {
        Ok(delivery::fence_stale_delivering_tx(tx, now)?)
    }
    pub fn reconcile_uncertain_tx(
        &self,
        tx: &mut Tx<'_>,
        seq: i64,
        delivered: bool,
    ) -> Result<bool, SpecialistError> {
        Ok(delivery::reconcile_uncertain_tx(tx, seq, delivered)?)
    }
}
