use noko_orchestrator::{
    discovery::{AutonomyBudget, DiscoveryState},
    merge_queue::{
        DurableMergeIntegrator, IntegrationLock, MergeError, MergeWorkspace, Preparation,
    },
};
use noko_tasks::{MergeIntentRecord, SqliteTaskStore, TopicId, WorkItemId};
use std::sync::{Arc, Mutex};

struct Guard;
impl IntegrationLock for Guard {}
#[derive(Default)]
struct RecordingWorkspace(Mutex<Vec<&'static str>>);
impl MergeWorkspace for RecordingWorkspace {
    fn lock(&self, _: &TopicId) -> Result<Box<dyn IntegrationLock>, MergeError> {
        self.0.lock().unwrap().push("topic");
        Ok(Box::new(Guard))
    }
    fn lock_candidates(&self) -> Result<Box<dyn IntegrationLock>, MergeError> {
        self.0.lock().unwrap().push("candidates");
        Ok(Box::new(Guard))
    }
    fn tip(&self, _: &TopicId) -> Result<String, MergeError> {
        unreachable!()
    }
    fn prepare(&self, _: &TopicId, _: &str, _: &str) -> Result<Preparation, MergeError> {
        unreachable!()
    }
    fn is_ancestor(&self, _: &str, _: &str) -> Result<bool, MergeError> {
        unreachable!()
    }
    fn compare_and_swap(&self, _: &TopicId, _: &str, _: &str) -> Result<bool, MergeError> {
        unreachable!()
    }
}
#[test]
fn recovery_commit_abort_and_cancel_acquire_candidates_before_topic() {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(
        SqliteTaskStore::open(
            &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap(),
    );
    let budget = AutonomyBudget::new(Arc::new(
        DiscoveryState::open(std::path::Path::new(":memory:"), 1_000_000).unwrap(),
    ));
    let workspace = Arc::new(RecordingWorkspace::default());
    let integrator = DurableMergeIntegrator::new(store, workspace.clone(), budget, 1);
    let topic = TopicId::new("topic:demo").unwrap();
    let item = WorkItemId(uuid::Uuid::now_v7());
    let intent = MergeIntentRecord {
        item,
        epoch: 1,
        topic: topic.clone(),
        base_sha: "base".into(),
        candidate_sha: "candidate".into(),
        patch_matches_reviewed: true,
    };
    let _ = integrator.recover_pending_regression(&topic);
    let _ = integrator.commit_merge(&intent);
    let _ = integrator.abort_merge(&topic, &item, 1);
    let _ = integrator.cancel_merge(&topic, &item, 1);
    assert_eq!(
        *workspace.0.lock().unwrap(),
        vec![
            "candidates",
            "topic",
            "candidates",
            "topic",
            "candidates",
            "topic",
            "candidates",
            "topic"
        ]
    );
}

mod real_flock {
    include!("merge_git.rs");
    use noko_orchestrator::merge_queue::{DurableMergeIntegrator, IntegrationLock};
    use noko_tasks::WorkItemId;
    use std::sync::{Mutex, mpsc};
    use std::time::Duration;

    struct PausingWorkspace {
        inner: Arc<GitMergeWorkspace>,
        entered: mpsc::Sender<()>,
        release: Mutex<mpsc::Receiver<()>>,
    }
    impl MergeWorkspace for PausingWorkspace {
        fn lock(&self, topic: &TopicId) -> Result<Box<dyn IntegrationLock>, MergeError> {
            self.inner.lock(topic)
        }
        fn lock_candidates(&self) -> Result<Box<dyn IntegrationLock>, MergeError> {
            self.inner.lock_candidates()
        }
        fn validate_bundle(&self, bundle: &Path, reviewed: &str) -> Result<(), MergeError> {
            self.inner.validate_bundle(bundle, reviewed)
        }
        fn tip(&self, topic: &TopicId) -> Result<String, MergeError> {
            self.inner.tip(topic)
        }
        fn prepare(
            &self,
            topic: &TopicId,
            base: &str,
            reviewed: &str,
        ) -> Result<Preparation, MergeError> {
            self.entered.send(()).unwrap();
            self.release.lock().unwrap().recv().unwrap();
            self.inner.prepare(topic, base, reviewed)
        }
        fn is_ancestor(&self, a: &str, b: &str) -> Result<bool, MergeError> {
            self.inner.is_ancestor(a, b)
        }
        fn verify_integration(&self, tip: &str) -> Result<bool, MergeError> {
            self.inner.verify_integration(tip)
        }
        fn regression_revert(
            &self,
            base: &str,
            candidate: &str,
            item: &WorkItemId,
            epoch: u64,
        ) -> Result<String, MergeError> {
            self.inner.regression_revert(base, candidate, item, epoch)
        }
        fn pending_regression_revert(
            &self,
            base: &str,
            candidate: &str,
            item: &WorkItemId,
            epoch: u64,
        ) -> Result<Option<String>, MergeError> {
            self.inner
                .pending_regression_revert(base, candidate, item, epoch)
        }
        fn cleanup_landed_candidate(&self, candidate: &str) -> Result<(), MergeError> {
            self.inner.cleanup_landed_candidate(candidate)
        }
        fn cleanup_orphan_reverts(&self, retained: &[String]) -> Result<(), MergeError> {
            self.inner.cleanup_orphan_reverts(retained)
        }
        fn compare_and_swap(
            &self,
            topic: &TopicId,
            expected: &str,
            candidate: &str,
        ) -> Result<bool, MergeError> {
            self.inner.compare_and_swap(topic, expected, candidate)
        }
    }
    #[test]
    fn concurrent_prepare_and_commit_complete_with_real_flock() {
        let (temp, workspace, topic, _, reviewed) = setup();
        let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 3);
        let bundle = review_bundle(&temp);
        let workspace = Arc::new(workspace);
        let original =
            DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
        let intent = original
            .prepare_bundle_merge(&topic, &item, epoch, &bundle)
            .unwrap()
            .unwrap();
        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let workspace = Arc::new(PausingWorkspace {
            inner: workspace,
            entered: entered_tx,
            release: Mutex::new(release_rx),
        });
        let prepare =
            DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
        let commit = DurableMergeIntegrator::new(store, workspace, test_budget(), 1);
        let (done_tx, done_rx) = mpsc::channel();
        let done = done_tx.clone();
        let prepare_topic = topic.clone();
        let prepare_thread = std::thread::spawn(move || {
            let result = prepare.prepare_bundle_merge(&prepare_topic, &item, epoch, &bundle);
            done.send(()).unwrap();
            result
        });
        entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        let commit_thread = std::thread::spawn(move || {
            let result = commit.commit_merge(&intent);
            done_tx.send(()).unwrap();
            result
        });
        std::thread::sleep(Duration::from_millis(100));
        release_tx.send(()).unwrap();
        done_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        done_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        assert!(prepare_thread.join().unwrap().is_err());
        assert!(matches!(
            commit_thread.join().unwrap(),
            Ok(noko_tasks::MergeOutcome::RegressionPassed)
        ));
    }
}
