//! A claim that forwards the wave lifecycle and fails the evidence publication.
use noko_session::{ClaimedSessionStore, ExecutionId, SessionSnapshot, StoreError};
use noko_store_sqlite::attempt_proof::ClaimedStore;
use serde_json::Value;

pub(crate) struct Interrupt<'a>(pub(crate) ClaimedStore<'a>);

impl ClaimedSessionStore for Interrupt<'_> {
    fn verify_local_fanout_wave(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.0.verify_local_fanout_wave(a, w)
    }
    fn read_local_fanout_receipts(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<
        Vec<(
            noko_session::InvocationKey,
            noko_session::LocalFanoutReceipt,
        )>,
        StoreError,
    > {
        self.0.read_local_fanout_receipts(a, w)
    }
    fn skip_local_fanout_branch(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        r: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.0.skip_local_fanout_branch(a, w, k, r)
    }
    fn fence_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        reason: &str,
    ) -> Result<(), StoreError> {
        self.0.fence_local_fanout(a, w, reason)
    }
    fn hold_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.0.hold_local_fanout(a, w)
    }

    fn save_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.save_claimed(a, b)
    }
    fn release_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.release_claimed(a, b)
    }
    fn transfer_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.0.transfer_claimed(a, b, e)
    }
    fn settle_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
        r: bool,
    ) -> Result<(), StoreError> {
        self.0.settle_claimed(a, b, e, r)
    }
    fn publish_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
        r: bool,
        v: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.0.publish_claimed(a, b, e, r, v)
    }
    fn pin_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.0.pin_local_fanout(a, w)
    }
    fn load_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.0.load_local_fanout(a, e, g)
    }
    fn recover_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.0.recover_local_fanout(a, e, g)
    }
    fn reserve_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.0.reserve_local_fanout(a, w, k)
    }
    fn admit_local_fanout_child(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        c: &SessionSnapshot,
        g: &str,
    ) -> Result<SessionSnapshot, StoreError> {
        self.0.admit_local_fanout_child(a, w, k, c, g)
    }
    fn bind_local_fanout_child<'s>(
        &'s self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        c: &SessionSnapshot,
        g: &str,
    ) -> Result<Box<dyn ClaimedSessionStore + 's>, StoreError> {
        self.0.bind_local_fanout_child(a, w, k, c, g)
    }
    fn settle_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        r: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.0.settle_local_fanout(a, w, k, r)
    }
    fn publish_local_fanout_with_evidence(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &noko_session::LocalFanoutWave,
        _: &Value,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend("injected publication failure".into()))
    }
}
