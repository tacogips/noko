//! Explicit broker-authenticated application of an offline plan.
#[cfg(unix)]
use std::{cell::Cell, future::Future, path::Path};

use noko_plugin_meta_core::GraphPath;
#[cfg(unix)]
use noko_plugin_meta_core::{ApiVersion, SecureLocalFile};
#[cfg(unix)]
use noko_plugin_meta_journal::{
    BrokeredJournal, DurableJournal, JournalError, MutationState, ReconcileVerdict,
};
#[cfg(unix)]
use noko_plugin_meta_write::{
    AccountMode, ApplyError, Confirmation, MutationPlan, TermKind, TransportError,
};

use crate::CommandResult;
#[cfg(unix)]
use crate::{DENIED, INVALID};

#[cfg(unix)]
const UNKNOWN: CommandResult = CommandResult {
    exit_code: 70,
    message: r#"{"ok":false,"error":"outcomeUnknown"}"#,
};

pub(crate) fn account_matches_path(account: &str, path: &GraphPath) -> bool {
    account.starts_with("act_") && path.as_str().split('/').next() == Some(account)
}

#[cfg(unix)]
pub(crate) fn result_for_state(state: MutationState) -> CommandResult {
    match state {
        MutationState::Succeeded => CommandResult {
            exit_code: 0,
            message: r#"{"ok":true}"#,
        },
        MutationState::InFlight | MutationState::OutcomeUnknown => UNKNOWN,
        _ => DENIED,
    }
}

#[cfg(not(unix))]
pub(crate) fn run(
    _args: &[String],
    _token: impl FnOnce() -> Option<String>,
    _reconcile: bool,
) -> CommandResult {
    CommandResult {
        exit_code: 78,
        message: r#"{"ok":false,"error":"unsupportedPlatform"}"#,
    }
}

#[cfg(unix)]
pub(crate) fn run(
    args: &[String],
    token: impl FnOnce() -> Option<String>,
    reconcile: bool,
) -> CommandResult {
    run_with(
        args,
        token,
        reconcile,
        BrokeredJournal::new,
        |version, path, token, body| async move {
            noko_plugin_meta_write::post_once(&version, &path, &token, body).await
        },
    )
}

#[cfg(unix)]
trait JournalAdapter {
    async fn prepare(&self, journal: &DurableJournal, identity: &str) -> Result<(), JournalError>;
    async fn state(
        &self,
        journal: &DurableJournal,
        identity: &str,
    ) -> Result<MutationState, JournalError>;
    async fn apply<F, Fut>(
        &self,
        journal: &DurableJournal,
        plan: &MutationPlan,
        confirmation: &Confirmation<'_>,
        send: F,
    ) -> Result<MutationState, ApplyError>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<u16, TransportError>>;
    async fn reconcile(
        &self,
        journal: &DurableJournal,
        plan: &MutationPlan,
        verdict: ReconcileVerdict,
    ) -> Result<MutationState, JournalError>;
    async fn recover(
        &self,
        journal: &DurableJournal,
        plan: &MutationPlan,
    ) -> Result<MutationState, JournalError>;
}

#[cfg(unix)]
impl JournalAdapter for BrokeredJournal {
    async fn prepare(&self, j: &DurableJournal, id: &str) -> Result<(), JournalError> {
        self.prepare(j, id).await
    }
    async fn state(&self, j: &DurableJournal, id: &str) -> Result<MutationState, JournalError> {
        self.state(j, id).await
    }
    async fn apply<F, Fut>(
        &self,
        j: &DurableJournal,
        p: &MutationPlan,
        c: &Confirmation<'_>,
        send: F,
    ) -> Result<MutationState, ApplyError>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<u16, TransportError>>,
    {
        noko_plugin_meta_write::apply_brokered(self, j, p, c, send).await
    }
    async fn reconcile(
        &self,
        j: &DurableJournal,
        p: &MutationPlan,
        v: ReconcileVerdict,
    ) -> Result<MutationState, JournalError> {
        noko_plugin_meta_write::reconcile_brokered(self, j, p, v).await
    }
    async fn recover(
        &self,
        j: &DurableJournal,
        p: &MutationPlan,
    ) -> Result<MutationState, JournalError> {
        noko_plugin_meta_write::recover_in_flight_brokered(self, j, p).await
    }
}

#[cfg(unix)]
fn run_with<B, Make, Send, Fut>(
    args: &[String],
    token: impl FnOnce() -> Option<String>,
    reconcile: bool,
    make: Make,
    send: Send,
) -> CommandResult
where
    B: JournalAdapter,
    Make: FnOnce(&Path, u32) -> B,
    Send: FnOnce(ApiVersion, GraphPath, String, Vec<u8>) -> Fut,
    Fut: Future<Output = Result<u16, TransportError>>,
{
    let (pairs, trailing) = args.as_chunks::<2>();
    if !trailing.is_empty() {
        return INVALID;
    }
    let (mut plan, mut account, mut socket, mut uid, mut journal, mut version, mut verdict) =
        (None, None, None, None, None, None, None);
    for [key, value] in pairs {
        if value.starts_with("--") {
            return INVALID;
        }
        let slot = match key.as_str() {
            "--plan" => &mut plan,
            "--account" => &mut account,
            "--broker-socket" => &mut socket,
            "--broker-uid" => &mut uid,
            "--journal-dir" => &mut journal,
            "--api-version" => &mut version,
            "--verdict" if reconcile => &mut verdict,
            _ => return INVALID,
        };
        if slot.replace(value.as_str()).is_some() {
            return INVALID;
        }
    }
    let (Some(plan), Some(account), Some(socket), Some(uid), Some(journal)) =
        (plan, account, socket, uid, journal)
    else {
        return INVALID;
    };
    let verdict = if reconcile {
        match verdict {
            Some("verified-effect") => Some(ReconcileVerdict::VerifiedEffect),
            Some("verified-no-effect") => Some(ReconcileVerdict::VerifiedNoEffect),
            Some("pending") => Some(ReconcileVerdict::Pending),
            Some("unavailable") => Some(ReconcileVerdict::Unavailable),
            _ => return INVALID,
        }
    } else {
        None
    };
    let version = match (reconcile, version) {
        (true, None) => None,
        (_, Some(value)) => match ApiVersion::parse(value) {
            Ok(value) => Some(value),
            Err(_) => return INVALID,
        },
        (false, None) => return INVALID,
    };
    let (Ok(uid), Ok(bytes)) = (uid.parse::<u32>(), SecureLocalFile::new(plan).read()) else {
        return INVALID;
    };
    let Ok(plan) = serde_json::from_slice::<MutationPlan>(&bytes) else {
        return INVALID;
    };
    let Ok(path) = GraphPath::parse(&plan.operation) else {
        return DENIED;
    };
    let Ok(now) = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH) else {
        return INVALID;
    };
    if !account_matches_path(account, &path)
        || !plan.is_valid(account, plan.created_at)
        || noko_plugin_meta_write::classify_paused_body(plan.payload.as_bytes())
            == noko_plugin_meta_write::RiskLevel::Denied
    {
        return DENIED;
    }
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return DENIED;
    };
    let Ok(journal) = DurableJournal::open(Path::new(journal)) else {
        return DENIED;
    };
    let broker = make(Path::new(socket), uid);
    runtime.block_on(async {
        if let Some(verdict) = verdict {
            return match broker.reconcile(&journal, &plan, verdict).await {
                Ok(MutationState::Succeeded) => CommandResult {
                    exit_code: 0,
                    message: r#"{"ok":true,"result":"verifiedEffect"}"#,
                },
                Ok(MutationState::FailedSafeToRetry) => CommandResult {
                    exit_code: 0,
                    message: r#"{"ok":true,"result":"verifiedNoEffect"}"#,
                },
                Ok(state) => result_for_state(state),
                Err(_) => DENIED,
            };
        }
        match broker.prepare(&journal, &plan.digest).await {
            Ok(()) => (),
            Err(JournalError::AlreadyExists) => match broker.state(&journal, &plan.digest).await {
                Ok(MutationState::Prepared | MutationState::FailedSafeToRetry) => (),
                Ok(MutationState::InFlight) => {
                    return match broker.recover(&journal, &plan).await {
                        Ok(state) => result_for_state(state),
                        Err(_) => UNKNOWN,
                    };
                }
                Ok(MutationState::OutcomeUnknown) => return UNKNOWN,
                Ok(MutationState::Succeeded) => {
                    return CommandResult {
                        exit_code: 0,
                        message: r#"{"ok":true,"result":"alreadyApplied"}"#,
                    };
                }
                _ => return DENIED,
            },
            Err(_) => return DENIED,
        }
        if !plan.is_valid(account, now.as_secs()) {
            return DENIED;
        }
        let Some(version) = version else {
            return INVALID;
        };
        let Some(token) = token().filter(|value| !value.is_empty()) else {
            return DENIED;
        };
        let confirmation = Confirmation {
            account,
            now: now.as_secs(),
            terms: &[TermKind::HighImpact],
            account_mode: AccountMode::Unverified,
            liability_cents: 0,
            permits_safe_retry: false,
        };
        let dispatched = Cell::new(false);
        let result = broker
            .apply(&journal, &plan, &confirmation, || {
                dispatched.set(true);
                send(version, path, token, plan.payload.as_bytes().to_vec())
            })
            .await;
        match result {
            Ok(state) => result_for_state(state),
            Err(_) if dispatched.get() => UNKNOWN,
            Err(_) => DENIED,
        }
    })
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::cell::Cell;

    struct FakeBroker;
    impl JournalAdapter for FakeBroker {
        async fn prepare(&self, j: &DurableJournal, id: &str) -> Result<(), JournalError> {
            j.prepare(id)
        }
        async fn state(&self, j: &DurableJournal, id: &str) -> Result<MutationState, JournalError> {
            j.state(id)
        }
        async fn apply<F, Fut>(
            &self,
            j: &DurableJournal,
            p: &MutationPlan,
            c: &Confirmation<'_>,
            send: F,
        ) -> Result<MutationState, ApplyError>
        where
            F: FnOnce() -> Fut,
            Fut: Future<Output = Result<u16, TransportError>>,
        {
            noko_plugin_meta_write::apply(j, p, c, send).await
        }
        async fn reconcile(
            &self,
            j: &DurableJournal,
            p: &MutationPlan,
            v: ReconcileVerdict,
        ) -> Result<MutationState, JournalError> {
            noko_plugin_meta_write::reconcile(j, p, v)
        }
        async fn recover(
            &self,
            j: &DurableJournal,
            p: &MutationPlan,
        ) -> Result<MutationState, JournalError> {
            noko_plugin_meta_write::recover_in_flight(j, p)
        }
    }

    fn invoke(args: &[String], reconcile: bool, count: &Cell<usize>) -> CommandResult {
        run_with(
            args,
            || Some("fixture-token".into()),
            reconcile,
            |_, _| FakeBroker,
            |_, _, _, _| async {
                count.set(count.get() + 1);
                Ok(200)
            },
        )
    }

    #[test]
    fn interrupted_send_is_unknown_and_reconciles_without_posting() {
        for (verdict, expected, state) in [
            (
                "verified-effect",
                "verifiedEffect",
                MutationState::Succeeded,
            ),
            (
                "verified-no-effect",
                "verifiedNoEffect",
                MutationState::FailedSafeToRetry,
            ),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let plan = plan();
            let mut args = options(dir.path(), &plan);
            let journal = DurableJournal::open(&dir.path().join("journal")).unwrap();
            journal.prepare(&plan.digest).unwrap();
            journal
                .advance(
                    &plan.digest,
                    noko_plugin_meta_journal::JournalEvent::BeginSend,
                )
                .unwrap();
            let count = Cell::new(0);
            assert_eq!(invoke(&args, false, &count), UNKNOWN);
            assert_eq!(
                journal.state(&plan.digest).unwrap(),
                MutationState::OutcomeUnknown
            );
            args.extend(["--verdict".into(), verdict.into()]);
            let result = invoke(&args, true, &count);
            assert_eq!(result.exit_code, 0);
            assert!(result.message.contains(expected));
            assert_eq!(journal.state(&plan.digest).unwrap(), state);
            assert_eq!(count.get(), 0);
        }
    }

    #[test]
    fn successful_dispatch_resolves_token_and_sends_once() {
        use bytes::Bytes;
        use noko_httpx::{ClientOptions, HttpDoer, HttpxClient};
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{body_bytes, header, method, path},
        };

        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let server = runtime.block_on(MockServer::start());
        runtime.block_on(async {
            Mock::given(method("POST"))
                .and(path("/v25.0/act_1/campaigns"))
                .and(header("authorization", "Bearer fixture-token"))
                .and(body_bytes(br#"{"status":"PAUSED"}"#.to_vec()))
                .respond_with(ResponseTemplate::new(200))
                .expect(1)
                .mount(&server)
                .await;
        });
        let dir = tempfile::tempdir().unwrap();
        let plan = plan();
        let resolved = Cell::new(false);
        let origin = server.uri();
        let result = run_with(
            &options(dir.path(), &plan),
            || {
                resolved.set(true);
                Some("fixture-token".into())
            },
            false,
            |_, _| FakeBroker,
            |version, path, token, body| async move {
                let request =
                    http::Request::post(format!("{origin}/{}/{}", version.as_str(), path.as_str()))
                        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
                        .body(Bytes::from(body))
                        .map_err(|_| TransportError)?;
                let client = HttpxClient::new(ClientOptions::default());
                let response = client
                    .execute(request, &tokio_util::sync::CancellationToken::new())
                    .await
                    .map_err(|_| TransportError)?;
                Ok(response.status().as_u16())
            },
        );
        assert!(resolved.get());
        assert_eq!(result.exit_code, 0);
        assert_eq!(result.message, r#"{"ok":true}"#);
        assert_eq!(
            DurableJournal::open(&dir.path().join("journal"))
                .unwrap()
                .state(&plan.digest)
                .unwrap(),
            MutationState::Succeeded
        );
        assert_eq!(
            runtime.block_on(server.received_requests()).unwrap().len(),
            1
        );
    }

    #[test]
    fn pending_and_unavailable_leave_unknown_unchanged() {
        for verdict in ["pending", "unavailable"] {
            let dir = tempfile::tempdir().unwrap();
            let plan = plan();
            let mut args = options(dir.path(), &plan);
            let journal = DurableJournal::open(&dir.path().join("journal")).unwrap();
            journal.prepare(&plan.digest).unwrap();
            journal
                .advance(
                    &plan.digest,
                    noko_plugin_meta_journal::JournalEvent::BeginSend,
                )
                .unwrap();
            journal
                .advance(
                    &plan.digest,
                    noko_plugin_meta_journal::JournalEvent::Ambiguous,
                )
                .unwrap();
            args.extend(["--verdict".into(), verdict.into()]);
            let count = Cell::new(0);
            assert_eq!(invoke(&args, true, &count), UNKNOWN);
            assert_eq!(
                journal.state(&plan.digest).unwrap(),
                MutationState::OutcomeUnknown
            );
            assert_eq!(count.get(), 0);
        }
    }

    fn options(dir: &Path, plan: &MutationPlan) -> Vec<String> {
        let file = dir.join("plan.json");
        std::fs::write(&file, serde_json::to_vec(plan).unwrap()).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        [
            "--plan",
            file.to_str().unwrap(),
            "--account",
            "act_1",
            "--broker-socket",
            dir.join("socket").to_str().unwrap(),
            "--broker-uid",
            "0",
            "--journal-dir",
            dir.join("journal").to_str().unwrap(),
            "--api-version",
            "v25.0",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect()
    }

    fn plan() -> MutationPlan {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        MutationPlan::new(
            "act_1".into(),
            "act_1/campaigns".into(),
            r#"{"status":"PAUSED"}"#.into(),
            now,
        )
    }

    #[test]
    fn tampered_plan_is_denied_before_credentials() {
        let dir = tempfile::tempdir().unwrap();
        let original = plan();
        let mut digest = plan();
        digest.digest.push('0');
        let mut created_at = plan();
        created_at.created_at = created_at.created_at.saturating_sub(1);
        let mut operation = plan();
        operation.operation = "act_1/adsets".into();
        let expired = MutationPlan::new(
            original.ad_account,
            original.operation,
            original.payload,
            original.created_at.saturating_sub(901),
        );
        for candidate in [digest, created_at, operation, expired] {
            let called = Cell::new(false);
            assert_eq!(
                run(
                    &options(dir.path(), &candidate),
                    || {
                        called.set(true);
                        Some("token".into())
                    },
                    false
                ),
                DENIED
            );
            assert!(!called.get());
        }
    }

    #[test]
    fn mismatched_or_unbound_account_path_is_denied_before_credentials() {
        let dir = tempfile::tempdir().unwrap();
        for operation in ["act_2/campaigns", "123"] {
            let original = plan();
            let other = MutationPlan::new(
                original.ad_account,
                operation.into(),
                original.payload,
                original.created_at,
            );
            let called = Cell::new(false);
            assert_eq!(
                run(
                    &options(dir.path(), &other),
                    || {
                        called.set(true);
                        Some("token".into())
                    },
                    false
                ),
                DENIED
            );
            assert!(!called.get());
        }
    }

    #[test]
    fn reconcile_validates_verdict_without_loading_credentials() {
        let dir = tempfile::tempdir().unwrap();
        let mut args = options(dir.path(), &plan());
        args.extend(["--verdict".into(), "invalid".into()]);
        assert_eq!(
            run(&args, || panic!("token must not be read"), true),
            INVALID
        );
        *args.last_mut().unwrap() = "pending".into();
        assert_eq!(
            run(&args, || panic!("token must not be read"), true),
            DENIED
        );
    }

    #[test]
    fn ambiguous_states_return_unknown_outcome() {
        assert_eq!(
            run(&[], || panic!("token must not be read"), false),
            INVALID
        );
        assert_eq!(result_for_state(MutationState::InFlight), UNKNOWN);
        assert_eq!(result_for_state(MutationState::OutcomeUnknown), UNKNOWN);
        assert_eq!(result_for_state(MutationState::Succeeded).exit_code, 0);
    }

    #[cfg(unix)]
    #[test]
    fn same_uid_broker_is_denied() {
        use std::os::unix::net::UnixListener;
        let dir = tempfile::tempdir().unwrap();
        let _listener = UnixListener::bind(dir.path().join("socket")).unwrap();
        let mut args = options(dir.path(), &plan());
        let index = args.iter().position(|v| v == "--broker-uid").unwrap();
        args[index + 1] = rustix::process::geteuid().as_raw().to_string();
        assert_eq!(run(&args, || Some("token".into()), false), DENIED);
    }
}

#[cfg(all(test, not(unix)))]
mod unsupported_tests {
    #[test]
    fn apply_fails_before_file_or_token_access() {
        let result = super::run(&[], || panic!("token must not be read"), false);
        assert_eq!(result.exit_code, 78);
        assert_eq!(
            result.message,
            r#"{"ok":false,"error":"unsupportedPlatform"}"#
        );
    }
}
