//! In-process authority populated only by the host and its runtime.

use std::{
    collections::{BTreeMap, BTreeSet},
    num::NonZeroUsize,
    sync::{Arc, Mutex, TryLockError, Weak},
};

use noko_session::{
    SessionStore, StoreError,
    model::{FailureKind, SessionSnapshot, SessionStatus},
};
use noko_store_sqlite::SqliteStore;
use noko_work::handover::model::HandoverPacket;
use noko_work::workstore::request::{CancellationAdmission, committed_immediate_cancellation};
use tokio_util::sync::CancellationToken;

use super::{
    HandoverErrorCode, HandoverHost, HandoverPlacement, HandoverRuntimeBinding, RegistryPrincipal,
};

/// An authenticated principal's host-configured task grants and placement.
#[derive(Clone)]
pub struct HandoverPrincipalPolicy {
    pub principal_id: String,
    pub tasks: BTreeSet<String>,
    pub placement: HandoverPlacement,
}

struct Evidence {
    binding: HandoverRuntimeBinding,
    cancelled: Option<String>,
    live: Option<CancellationToken>,
    settled: bool,
    retired: bool,
    gate: Arc<Mutex<()>>,
    terminal: Option<(SessionSnapshot, Option<HandoverPacket>)>,
}

struct State {
    next: u64,
    entries: BTreeMap<u64, Evidence>,
    highest_fence: BTreeMap<String, u64>,
}

type ContentionObserver = (HandoverRuntimeBinding, Box<dyn FnOnce() + Send>);
type TaskObserver = (String, Box<dyn FnOnce() + Send>);

/// Host-owned policy and bounded evidence registry. Never exposed to GraphQL input.
pub struct RuntimeHandoverHost {
    policies: BTreeMap<String, HandoverPrincipalPolicy>,
    capacity: NonZeroUsize,
    task_gates: BTreeMap<String, Arc<Mutex<()>>>,
    max_evidence_bytes: NonZeroUsize,
    state: Arc<Mutex<State>>,
    contention_observer: Arc<Mutex<Option<ContentionObserver>>>,
    #[cfg(feature = "test-hooks")]
    terminal_observer: Arc<Mutex<Option<ContentionObserver>>>,
    absent_observer: Mutex<Option<TaskObserver>>,
    registration_observer: Mutex<Option<TaskObserver>>,
}

/// Non-cloneable publication capability handed directly to one trusted runtime attempt.
pub struct RuntimeAttempt {
    state: Weak<Mutex<State>>,
    key: u64,
    max_evidence_bytes: usize,
    #[cfg(feature = "test-hooks")]
    contention_observer: Arc<Mutex<Option<ContentionObserver>>>,
    #[cfg(feature = "test-hooks")]
    terminal_observer: Arc<Mutex<Option<ContentionObserver>>>,
}

/// Host registration bound to the concrete in-process driver used for this run.
pub struct DirectRuntimeAttempt {
    pub(super) attempt: RuntimeAttempt,
    pub(super) driver: Arc<dyn noko_runner::runner::execution::StepExecutionDriver>,
}

impl RuntimeHandoverHost {
    /// Register a direct in-process execution and bind its driver at registration.
    pub fn register_direct(
        &self,
        binding: HandoverRuntimeBinding,
        driver: Arc<dyn noko_runner::runner::execution::StepExecutionDriver>,
    ) -> Result<DirectRuntimeAttempt, HandoverErrorCode> {
        Ok(DirectRuntimeAttempt {
            attempt: self.register(binding)?,
            driver,
        })
    }
    /// Construct from authenticated application configuration and explicit limits.
    pub fn new(
        policies: Vec<HandoverPrincipalPolicy>,
        capacity: NonZeroUsize,
        max_evidence_bytes: NonZeroUsize,
    ) -> Result<Self, HandoverErrorCode> {
        let mut by_id = BTreeMap::new();
        for policy in policies {
            if policy.principal_id.trim().is_empty()
                || policy.placement.host_id.trim().is_empty()
                || by_id.insert(policy.principal_id.clone(), policy).is_some()
            {
                return Err(HandoverErrorCode::InvalidInput);
            }
        }
        // The gate count is bounded by the union of positively configured tasks.
        let task_gates = by_id
            .values()
            .flat_map(|policy| policy.tasks.iter())
            .map(|task| (task.clone(), Arc::new(Mutex::new(()))))
            .collect();
        Ok(Self {
            policies: by_id,
            task_gates,
            capacity,
            max_evidence_bytes,
            state: Arc::new(Mutex::new(State {
                next: 0,
                entries: BTreeMap::new(),
                highest_fence: BTreeMap::new(),
            })),
            contention_observer: Arc::new(Mutex::new(None)),
            #[cfg(feature = "test-hooks")]
            terminal_observer: Arc::new(Mutex::new(None)),
            absent_observer: Mutex::new(None),
            registration_observer: Mutex::new(None),
        })
    }

    /// Install a one-shot host-side observer for contention on an exact attempt.
    #[doc(hidden)]
    pub fn observe_next_contention(
        &self,
        binding: HandoverRuntimeBinding,
        observer: impl FnOnce() + Send + 'static,
    ) -> Result<(), HandoverErrorCode> {
        let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        if !state.entries.values().any(|entry| entry.binding == binding) {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let mut slot = self
            .contention_observer
            .lock()
            .map_err(|_| HandoverErrorCode::Internal)?;
        if slot.is_some() {
            return Err(HandoverErrorCode::Conflict);
        }
        *slot = Some((binding, Box::new(observer)));
        Ok(())
    }

    /// Hold the next terminal settlement after it acquires the attempt gate.
    #[cfg(feature = "test-hooks")]
    #[doc(hidden)]
    pub fn observe_next_terminal_settlement(
        &self,
        binding: HandoverRuntimeBinding,
        observer: impl FnOnce() + Send + 'static,
    ) -> Result<(), HandoverErrorCode> {
        let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        if !state.entries.values().any(|entry| entry.binding == binding) {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let mut slot = self
            .terminal_observer
            .lock()
            .map_err(|_| HandoverErrorCode::Internal)?;
        if slot.is_some() {
            return Err(HandoverErrorCode::Conflict);
        }
        *slot = Some((binding, Box::new(observer)));
        Ok(())
    }

    /// Install a one-shot observer for an absent task reservation.
    #[doc(hidden)]
    pub fn observe_next_absent_reservation(
        &self,
        task_id: String,
        observer: impl FnOnce() + Send + 'static,
    ) -> Result<(), HandoverErrorCode> {
        if !self.task_gates.contains_key(&task_id) {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let mut slot = self
            .absent_observer
            .lock()
            .map_err(|_| HandoverErrorCode::Internal)?;
        if slot.is_some() {
            return Err(HandoverErrorCode::Conflict);
        }
        *slot = Some((task_id, Box::new(observer)));
        Ok(())
    }

    /// Install a one-shot observer for registration contention on a task.
    #[doc(hidden)]
    pub fn observe_next_registration_contention(
        &self,
        task_id: String,
        observer: impl FnOnce() + Send + 'static,
    ) -> Result<(), HandoverErrorCode> {
        if !self.task_gates.contains_key(&task_id) {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let mut slot = self
            .registration_observer
            .lock()
            .map_err(|_| HandoverErrorCode::Internal)?;
        if slot.is_some() {
            return Err(HandoverErrorCode::Conflict);
        }
        *slot = Some((task_id, Box::new(observer)));
        Ok(())
    }

    /// Register the exact live runtime identity. Retire the previous task registration first.
    pub fn register(
        &self,
        binding: HandoverRuntimeBinding,
    ) -> Result<RuntimeAttempt, HandoverErrorCode> {
        if [
            &binding.task_id,
            &binding.attempt_id,
            &binding.session_id,
            &binding.host_id,
        ]
        .iter()
        .any(|value| value.trim().is_empty())
            || binding.fence == 0
        {
            return Err(HandoverErrorCode::InvalidInput);
        }
        if !self.policies.values().any(|policy| {
            policy.tasks.contains(&binding.task_id) && policy.placement.host_id == binding.host_id
        }) {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let gate = self
            .task_gates
            .get(&binding.task_id)
            .ok_or(HandoverErrorCode::Unauthorized)?
            .clone();
        let _guard = match gate.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(_)) => return Err(HandoverErrorCode::Internal),
            Err(TryLockError::WouldBlock) => {
                let observer = {
                    let mut slot = self
                        .registration_observer
                        .lock()
                        .map_err(|_| HandoverErrorCode::Internal)?;
                    if slot
                        .as_ref()
                        .is_some_and(|(task, _)| *task == binding.task_id)
                    {
                        slot.take().map(|(_, observer)| observer)
                    } else {
                        None
                    }
                };
                if let Some(observer) = observer {
                    observer();
                }
                gate.lock().map_err(|_| HandoverErrorCode::Internal)?
            }
        };
        let mut state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        if state
            .highest_fence
            .get(&binding.task_id)
            .is_some_and(|fence| binding.fence <= *fence)
        {
            return Err(HandoverErrorCode::Conflict);
        }
        if state.entries.values().any(|entry| {
            entry.binding.task_id == binding.task_id
                || entry.binding.attempt_id == binding.attempt_id
                || entry.binding.session_id == binding.session_id
        }) {
            return Err(HandoverErrorCode::Conflict);
        }
        if state.entries.len() >= self.capacity.get() {
            return Err(HandoverErrorCode::Conflict);
        }
        let key = state
            .next
            .checked_add(1)
            .ok_or(HandoverErrorCode::Internal)?;
        state.next = key;
        state
            .highest_fence
            .insert(binding.task_id.clone(), binding.fence);
        state.entries.insert(
            key,
            Evidence {
                binding,
                cancelled: None,
                live: None,
                settled: false,
                retired: false,
                gate: gate.clone(),
                terminal: None,
            },
        );
        Ok(RuntimeAttempt {
            state: Arc::downgrade(&self.state),
            key,
            max_evidence_bytes: self.max_evidence_bytes.get(),
            #[cfg(feature = "test-hooks")]
            contention_observer: self.contention_observer.clone(),
            #[cfg(feature = "test-hooks")]
            terminal_observer: self.terminal_observer.clone(),
        })
    }

    /// Explicitly revoke evidence for an attempt when it is superseded or no longer needed.
    pub fn retire(&self, binding: &HandoverRuntimeBinding) -> Result<(), HandoverErrorCode> {
        let gate = {
            let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
            state
                .entries
                .values()
                .find(|entry| &entry.binding == binding)
                .map(|entry| entry.gate.clone())
                .ok_or(HandoverErrorCode::Unauthorized)?
        };
        let _guard = gate.lock().map_err(|_| HandoverErrorCode::Internal)?;
        let mut state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        let key = state
            .entries
            .iter()
            .find_map(|(key, entry)| {
                (&entry.binding == binding && Arc::ptr_eq(&entry.gate, &gate)).then_some(*key)
            })
            .ok_or(HandoverErrorCode::Unauthorized)?;
        if let Some(entry) = state.entries.get_mut(&key) {
            if entry.live.is_some() {
                entry.retired = true;
            } else {
                state.entries.remove(&key);
            }
        }
        Ok(())
    }

    fn policy(
        &self,
        principal: &RegistryPrincipal,
    ) -> Result<&HandoverPrincipalPolicy, HandoverErrorCode> {
        self.policies
            .get(&principal.id)
            .ok_or(HandoverErrorCode::Unauthorized)
    }

    fn evidence<T>(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
        f: impl FnOnce(&Evidence) -> Result<T, HandoverErrorCode>,
    ) -> Result<T, HandoverErrorCode> {
        self.authorize(principal, Some(&binding.task_id))?;
        if self.policy(principal)?.placement.host_id != binding.host_id {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        let entry = state
            .entries
            .values()
            .find(|entry| entry.binding == *binding)
            .ok_or(HandoverErrorCode::Unauthorized)?;
        if entry.retired {
            return Err(HandoverErrorCode::Unauthorized);
        }
        f(entry)
    }
    fn deliver_locked(
        &self,
        binding: &HandoverRuntimeBinding,
        request_id: &str,
        root: &std::path::Path,
        now: noko_clock::InstantUtc,
        gate: &Arc<Mutex<()>>,
    ) -> Result<(), HandoverErrorCode> {
        let token = {
            let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
            let entry = state
                .entries
                .values()
                .find(|entry| entry.binding == *binding && Arc::ptr_eq(&entry.gate, gate))
                .ok_or(HandoverErrorCode::Unauthorized)?;
            if entry.retired {
                return Err(HandoverErrorCode::Unauthorized);
            }
            if entry.cancelled.as_deref() == Some(request_id) {
                return Ok(());
            }
            if entry.cancelled.is_some() || entry.settled {
                return Err(HandoverErrorCode::Conflict);
            }
            let token = entry.live.as_ref().ok_or(HandoverErrorCode::Conflict)?;
            if token.is_cancelled() {
                return Err(HandoverErrorCode::Conflict);
            }
            token.clone()
        };
        let admitted = committed_immediate_cancellation(
            root,
            CancellationAdmission {
                request_id,
                task_id: &binding.task_id,
                attempt_id: &binding.attempt_id,
                session_id: &binding.session_id,
                host_id: &binding.host_id,
                fence: binding.fence,
                now,
            },
        )
        .map_err(|_| HandoverErrorCode::Internal)?;
        if admitted.is_none() {
            return Err(HandoverErrorCode::Conflict);
        }
        let mut state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        let entry = state
            .entries
            .values_mut()
            .find(|entry| entry.binding == *binding && Arc::ptr_eq(&entry.gate, gate))
            .ok_or(HandoverErrorCode::Unauthorized)?;
        token.cancel();
        entry.cancelled = Some(request_id.to_owned());
        Ok(())
    }
}

impl RuntimeAttempt {
    fn update(
        &self,
        f: impl FnOnce(&mut Evidence) -> Result<(), HandoverErrorCode>,
    ) -> Result<(), HandoverErrorCode> {
        let gate = self.gate()?;
        let _guard = gate.lock().map_err(|_| HandoverErrorCode::Internal)?;
        self.update_locked(f)
    }

    fn update_locked(
        &self,
        f: impl FnOnce(&mut Evidence) -> Result<(), HandoverErrorCode>,
    ) -> Result<(), HandoverErrorCode> {
        let state = self
            .state
            .upgrade()
            .ok_or(HandoverErrorCode::Unauthorized)?;
        let mut state = state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        let entry = state
            .entries
            .get_mut(&self.key)
            .ok_or(HandoverErrorCode::Unauthorized)?;
        f(entry)
    }

    pub(super) fn start(
        &self,
        binding: &HandoverRuntimeBinding,
        cancel: CancellationToken,
    ) -> Result<(), HandoverErrorCode> {
        self.update(|entry| {
            if entry.binding != *binding
                || entry.retired
                || entry.settled
                || entry.live.is_some()
                || cancel.is_cancelled()
            {
                return Err(HandoverErrorCode::Conflict);
            }
            entry.live = Some(cancel);
            Ok(())
        })
    }

    fn gate(&self) -> Result<Arc<Mutex<()>>, HandoverErrorCode> {
        let state = self
            .state
            .upgrade()
            .ok_or(HandoverErrorCode::Unauthorized)?;
        let state = state.lock().map_err(|_| HandoverErrorCode::Internal)?;
        state
            .entries
            .get(&self.key)
            .map(|entry| entry.gate.clone())
            .ok_or(HandoverErrorCode::Unauthorized)
    }

    pub(super) fn save_fenced(
        &self,
        binding: &HandoverRuntimeBinding,
        store: &SqliteStore,
        snapshot: &SessionSnapshot,
        publication: Option<&noko_store_sqlite::session::ReviewPublication<'_>>,
    ) -> Result<bool, StoreError> {
        if snapshot.session_id.as_str() != binding.session_id {
            return Err(StoreError::Backend("runtime session mismatch".into()));
        }
        let gate = self
            .gate()
            .map_err(|_| StoreError::Backend("runtime retired".into()))?;
        #[cfg(feature = "test-hooks")]
        let _guard = match gate.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(_)) => {
                return Err(StoreError::Backend("runtime lock poisoned".into()));
            }
            Err(TryLockError::WouldBlock) => {
                let observer = {
                    let mut slot = self
                        .contention_observer
                        .lock()
                        .map_err(|_| StoreError::Backend("runtime lock poisoned".into()))?;
                    if slot
                        .as_ref()
                        .is_some_and(|(observed, _)| observed == binding)
                    {
                        slot.take().map(|(_, callback)| callback)
                    } else {
                        None
                    }
                };
                if let Some(observer) = observer {
                    observer();
                }
                gate.lock()
                    .map_err(|_| StoreError::Backend("runtime lock poisoned".into()))?
            }
        };
        #[cfg(not(feature = "test-hooks"))]
        let _guard = gate
            .lock()
            .map_err(|_| StoreError::Backend("runtime lock poisoned".into()))?;
        #[cfg(feature = "test-hooks")]
        if snapshot.status.is_terminal() {
            let observer = {
                let mut slot = self
                    .terminal_observer
                    .lock()
                    .map_err(|_| StoreError::Backend("runtime lock poisoned".into()))?;
                if slot
                    .as_ref()
                    .is_some_and(|(observed, _)| observed == binding)
                {
                    slot.take().map(|(_, callback)| callback)
                } else {
                    None
                }
            };
            if let Some(observer) = observer {
                observer();
            }
        }
        let mut delivered = false;
        self.update_locked(|entry| {
            if entry.binding != *binding || entry.live.is_none() || !Arc::ptr_eq(&entry.gate, &gate)
            {
                return Err(HandoverErrorCode::Conflict);
            }
            delivered = entry.cancelled.is_some();
            Ok(())
        })
        .map_err(|_| StoreError::Backend("runtime binding retired".into()))?;
        let reconcile = delivered
            && snapshot.session_id.as_str() == binding.session_id
            && snapshot.status.is_terminal()
            && snapshot.status != SessionStatus::Cancelled;
        let mut reconciled = snapshot.clone();
        if reconcile {
            reconciled.status = SessionStatus::Cancelled;
            reconciled.failure_kind = Some(FailureKind::Cancelled);
        }
        let snapshot = if reconcile { &reconciled } else { snapshot };
        if delivered
            && snapshot.session_id.as_str() == binding.session_id
            && snapshot.status == SessionStatus::Cancelled
        {
            store.immediate_transaction(|tx| {
                noko_store_sqlite::session::save_with_review_publication(
                    tx,
                    snapshot,
                    true,
                    publication,
                )
            })?;
        } else if let Some(publication) = publication {
            store.save_review_publication(snapshot, publication)?;
        } else {
            store.save(snapshot)?;
        }
        if snapshot.session_id.as_str() == binding.session_id
            && (snapshot.status.is_terminal() || snapshot.status == SessionStatus::Suspended)
        {
            self.update_locked(|entry| {
                entry.settled = true;
                entry.live = None;
                Ok(())
            })
            .map_err(|_| StoreError::Backend("runtime binding retired".into()))?;
        }
        Ok(reconcile)
    }

    pub(super) fn claimed_fenced<T>(
        &self,
        binding: &HandoverRuntimeBinding,
        cancelling: bool,
        write: impl FnOnce() -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let gate = self.gate().map_err(|_| StoreError::InvocationConflict)?;
        let _guard = gate.lock().map_err(|_| StoreError::InvocationConflict)?;
        let mut cancelled = false;
        self.update_locked(|entry| {
            if entry.binding != *binding
                || entry.retired
                || entry.live.is_none()
                || !Arc::ptr_eq(&entry.gate, &gate)
            {
                return Err(HandoverErrorCode::Conflict);
            }
            cancelled = entry.cancelled.is_some();
            Ok(())
        })
        .map_err(|_| StoreError::InvocationConflict)?;
        if cancelled && !cancelling {
            return Err(StoreError::CancellationPending);
        }
        write()
    }

    pub(super) fn stage_fenced<T>(
        &self,
        binding: &HandoverRuntimeBinding,
        settle: bool,
        stage: impl FnOnce() -> Result<Option<T>, StoreError>,
    ) -> Result<Option<T>, StoreError> {
        let gate = self
            .gate()
            .map_err(|_| StoreError::Backend("runtime retired".into()))?;
        let _guard = gate
            .lock()
            .map_err(|_| StoreError::Backend("runtime lock poisoned".into()))?;
        let mut cancelled = false;
        self.update_locked(|entry| {
            if entry.binding != *binding
                || entry.retired
                || entry.live.is_none()
                || !Arc::ptr_eq(&entry.gate, &gate)
            {
                return Err(HandoverErrorCode::Conflict);
            }
            cancelled = entry.cancelled.is_some();
            Ok(())
        })
        .map_err(|_| StoreError::Backend("runtime binding retired".into()))?;
        if cancelled {
            return Ok(None);
        }
        let result = stage()?;
        if settle && result.is_some() {
            self.update_locked(|entry| {
                entry.settled = true;
                entry.live = None;
                Ok(())
            })
            .map_err(|_| StoreError::Backend("runtime binding retired".into()))?;
        }
        Ok(result)
    }

    pub(super) fn stop(&self) {
        if let Ok(gate) = self.gate()
            && let Ok(_guard) = gate.lock()
            && let Some(state) = self.state.upgrade()
            && let Ok(mut state) = state.lock()
        {
            if state
                .entries
                .get(&self.key)
                .is_some_and(|entry| entry.retired)
            {
                state.entries.remove(&self.key);
            } else if let Some(entry) = state.entries.get_mut(&self.key) {
                entry.settled = true;
                entry.live = None;
            }
        }
    }

    /// Publish one immutable terminal snapshot and its runtime-produced continuation.
    pub fn publish_terminal(
        &self,
        snapshot: SessionSnapshot,
        continuation: Option<HandoverPacket>,
    ) -> Result<(), HandoverErrorCode> {
        self.publish_evidence(None, snapshot, continuation)
    }

    pub(super) fn publish_bound(
        &self,
        binding: &HandoverRuntimeBinding,
        snapshot: SessionSnapshot,
        continuation: Option<HandoverPacket>,
    ) -> Result<(), HandoverErrorCode> {
        self.publish_evidence(Some(binding), snapshot, continuation)
    }

    fn publish_evidence(
        &self,
        binding: Option<&HandoverRuntimeBinding>,
        snapshot: SessionSnapshot,
        continuation: Option<HandoverPacket>,
    ) -> Result<(), HandoverErrorCode> {
        if !(snapshot.status.is_terminal() || snapshot.status == SessionStatus::Suspended)
            || (snapshot.status == SessionStatus::Suspended) != continuation.is_some()
        {
            return Err(HandoverErrorCode::InvalidInput);
        }
        let size = serde_json::to_vec(&(&snapshot, &continuation))
            .map_err(|_| HandoverErrorCode::InvalidInput)?
            .len();
        if size > self.max_evidence_bytes {
            return Err(HandoverErrorCode::InvalidInput);
        }
        self.update(|entry| {
            if entry.retired
                || binding.is_some_and(|binding| entry.binding != *binding)
                || entry.binding.session_id != snapshot.session_id.as_str()
            {
                return Err(HandoverErrorCode::Unauthorized);
            }
            if entry.terminal.is_some() {
                return Err(HandoverErrorCode::Conflict);
            }
            entry.terminal = Some((snapshot, continuation));
            Ok(())
        })
    }
}

impl HandoverHost for RuntimeHandoverHost {
    fn authorize(
        &self,
        principal: &RegistryPrincipal,
        task_id: Option<&str>,
    ) -> Result<(), HandoverErrorCode> {
        let policy = self.policy(principal)?;
        if task_id.is_some_and(|task| !policy.tasks.contains(task)) {
            return Err(HandoverErrorCode::Unauthorized);
        }
        Ok(())
    }
    fn placement(
        &self,
        principal: &RegistryPrincipal,
    ) -> Result<HandoverPlacement, HandoverErrorCode> {
        Ok(self.policy(principal)?.placement.clone())
    }
    fn confirm_cancellation(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
    ) -> Result<(), HandoverErrorCode> {
        self.evidence(principal, binding, |entry| {
            if entry.cancelled.is_some() {
                Ok(())
            } else {
                Err(HandoverErrorCode::Conflict)
            }
        })
    }
    fn deliver_cancellation(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
        request_id: &str,
        root: &std::path::Path,
        now: noko_clock::InstantUtc,
    ) -> Result<(), HandoverErrorCode> {
        self.authorize(principal, Some(&binding.task_id))?;
        if self.policy(principal)?.placement.host_id != binding.host_id {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let gate = {
            let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
            state
                .entries
                .values()
                .find(|entry| entry.binding == *binding)
                .map(|entry| entry.gate.clone())
                .ok_or(HandoverErrorCode::Unauthorized)?
        };
        let _guard = gate.lock().map_err(|_| HandoverErrorCode::Internal)?;
        self.deliver_locked(binding, request_id, root, now, &gate)
    }

    fn request_with_delivery(
        &self,
        principal: &RegistryPrincipal,
        task_id: &str,
        root: &std::path::Path,
        request: &mut dyn FnMut(
            Option<&HandoverRuntimeBinding>,
        ) -> super::disk::HandoverRequestAdmission,
    ) -> Result<(), HandoverErrorCode> {
        self.authorize(principal, Some(task_id))?;
        let selected = {
            let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
            state
                .entries
                .values()
                .find(|entry| entry.binding.task_id == task_id)
                .map(|entry| entry.binding.clone())
        };
        let gate = self
            .task_gates
            .get(task_id)
            .ok_or(HandoverErrorCode::Unauthorized)?
            .clone();
        let _guard = match gate.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(_)) => return Err(HandoverErrorCode::Internal),
            Err(TryLockError::WouldBlock) => {
                let observer = {
                    let mut slot = self
                        .contention_observer
                        .lock()
                        .map_err(|_| HandoverErrorCode::Internal)?;
                    if slot
                        .as_ref()
                        .is_some_and(|(binding, _)| Some(binding) == selected.as_ref())
                    {
                        slot.take().map(|(_, observer)| observer)
                    } else {
                        None
                    }
                };
                if let Some(observer) = observer {
                    observer();
                }
                gate.lock().map_err(|_| HandoverErrorCode::Internal)?
            }
        };
        let expected = {
            let state = self.state.lock().map_err(|_| HandoverErrorCode::Internal)?;
            state
                .entries
                .values()
                .find(|entry| entry.binding.task_id == task_id)
                .map(|entry| entry.binding.clone())
        };
        if expected != selected {
            return Err(HandoverErrorCode::Conflict);
        }
        let Some(expected) = expected else {
            let observer = {
                let mut slot = self
                    .absent_observer
                    .lock()
                    .map_err(|_| HandoverErrorCode::Internal)?;
                if slot.as_ref().is_some_and(|(task, _)| task == task_id) {
                    slot.take().map(|(_, observer)| observer)
                } else {
                    None
                }
            };
            if let Some(observer) = observer {
                observer();
            }
            return if request(None)?.is_some() {
                Err(HandoverErrorCode::Conflict)
            } else {
                Ok(())
            };
        };
        if let Some((binding, request_id, now)) = request(Some(&expected))? {
            self.authorize(principal, Some(&binding.task_id))?;
            if binding.task_id != task_id
                || self.policy(principal)?.placement.host_id != binding.host_id
            {
                return Err(HandoverErrorCode::Unauthorized);
            }
            self.deliver_locked(&binding, &request_id, root, now, &gate)?;
        }
        Ok(())
    }

    fn verify_report(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
        snapshot: &SessionSnapshot,
    ) -> Result<(), HandoverErrorCode> {
        self.evidence(principal, binding, |entry| match &entry.terminal {
            Some((trusted, _)) if trusted == snapshot => Ok(()),
            _ => Err(HandoverErrorCode::Unauthorized),
        })
    }
    fn continuation(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
        snapshot: &SessionSnapshot,
    ) -> Result<Option<HandoverPacket>, HandoverErrorCode> {
        self.evidence(principal, binding, |entry| match &entry.terminal {
            Some((trusted, packet)) if trusted == snapshot => Ok(packet.clone()),
            _ => Err(HandoverErrorCode::Unauthorized),
        })
    }
}
