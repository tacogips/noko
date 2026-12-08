#![cfg(unix)]
use async_graphql::async_trait::async_trait;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use ciborium::Value as Cbor;
use http::HeaderMap;
use noko_clock::FakeClock;
use noko_graphql::{
    GraphqlSchema, HostSurfaceProfile,
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
        WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
        WorkflowRegistryProvider, WorkflowTargetInput,
    },
};
use noko_server::{
    AuthenticatedPrincipal, ConnectionLimits, HttpApplication, PluginAuthentication,
    PrincipalSourceError, PrincipalSources, ServerAdmission, ServerIdentity,
    passkey_http::PasskeyRoutes,
    passkeys::{
        CreationChallengeResponse, PasskeyService, PublicKeyCredential, RequestChallengeResponse,
    },
    serve,
};
use ring::{
    digest::{SHA256, digest},
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair},
};
use serde_json::{Value, json};
use std::{
    net::SocketAddr,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::Notify,
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
const ORIGIN: &str = "http://localhost";
const DOMAIN: &str = "localhost";
const ID: &[u8] = b"offline-noko-http-credential";

fn encode(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

fn cbor(value: Cbor) -> Vec<u8> {
    let mut bytes = Vec::new();
    ciborium::ser::into_writer(&value, &mut bytes).unwrap();
    bytes
}

fn authenticator_data(flags: u8, counter: u32) -> Vec<u8> {
    let mut data = digest(&SHA256, DOMAIN.as_bytes()).as_ref().to_vec();
    data.push(flags);
    data.extend(counter.to_be_bytes());
    data
}

fn cose_ecdsa(key: &EcdsaKeyPair, algorithm: i64, curve: i64) -> Vec<u8> {
    let public = key.public_key().as_ref();
    assert_eq!(public[0], 4);
    let middle = public.len().div_ceil(2);
    cbor(Cbor::Map(vec![
        (Cbor::from(1), Cbor::from(2)),
        (Cbor::from(3), Cbor::from(algorithm)),
        (Cbor::from(-1), Cbor::from(curve)),
        (Cbor::from(-2), Cbor::Bytes(public[1..middle].to_vec())),
        (Cbor::from(-3), Cbor::Bytes(public[middle..].to_vec())),
    ]))
}

struct SoftwareKey(EcdsaKeyPair);

impl SoftwareKey {
    fn new() -> Self {
        let rng = SystemRandom::new();
        let key = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng).unwrap();
        Self(EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, key.as_ref(), &rng).unwrap())
    }

    fn cose_key(&self) -> Vec<u8> {
        cose_ecdsa(&self.0, -7, 1)
    }

    fn registration(&self, challenge: &CreationChallengeResponse, flags: u8) -> Value {
        let mut auth_data = authenticator_data(flags, 0);
        auth_data.extend([0; 16]);
        auth_data.extend(u16::try_from(ID.len()).unwrap().to_be_bytes());
        auth_data.extend(ID);
        auth_data.extend(self.cose_key());
        let attestation = cbor(Cbor::Map(vec![
            (Cbor::Text("fmt".into()), Cbor::Text("none".into())),
            (Cbor::Text("attStmt".into()), Cbor::Map(vec![])),
            (Cbor::Text("authData".into()), Cbor::Bytes(auth_data)),
        ]));
        json!({
            "id":encode(ID), "rawId":encode(ID), "type":"public-key",
            "response":{
                "attestationObject":encode(&attestation),
                "clientDataJSON":encode(&client_data("webauthn.create", challenge.public_key.challenge.as_slice()))
            }
        })
    }

    fn assertion(
        &self,
        challenge: &RequestChallengeResponse,
        user: Uuid,
        flags: u8,
        counter: u32,
    ) -> PublicKeyCredential {
        signed_assertion(challenge, ID, user.as_bytes(), flags, counter, |data| {
            self.0
                .sign(&SystemRandom::new(), data)
                .unwrap()
                .as_ref()
                .to_vec()
        })
    }
}

fn signed_assertion(
    challenge: &RequestChallengeResponse,
    credential_id: &[u8],
    user_handle: &[u8],
    flags: u8,
    counter: u32,
    sign: impl FnOnce(&[u8]) -> Vec<u8>,
) -> PublicKeyCredential {
    let client_data = client_data("webauthn.get", challenge.public_key.challenge.as_slice());
    let authenticator = authenticator_data(flags, counter);
    let mut signed = authenticator.clone();
    signed.extend(digest(&SHA256, &client_data).as_ref());
    serde_json::from_value(json!({
        "id":encode(credential_id), "rawId":encode(credential_id), "type":"public-key",
        "response":{
            "authenticatorData":encode(&authenticator),
            "clientDataJSON":encode(&client_data),
            "signature":encode(&sign(&signed)),
            "userHandle":encode(user_handle)
        }
    }))
    .unwrap()
}

fn client_data(kind: &str, challenge: &[u8]) -> Vec<u8> {
    serde_json::to_vec(
        &json!({"type":kind, "challenge":encode(challenge), "origin":ORIGIN, "crossOrigin":false}),
    )
    .unwrap()
}

#[derive(Default)]
struct Registry {
    reads: AtomicUsize,
    entered_stall: Notify,
}

#[async_trait]
impl WorkflowRegistryProvider for Registry {
    async fn workflows(
        &self,
        principal: &RegistryPrincipal,
        filter: WorkflowFilter,
    ) -> Result<Vec<WorkflowRegistryEntry>, WorkflowRegistryErrorCode> {
        assert!(!principal.locally_trusted);
        self.reads.fetch_add(1, Ordering::Relaxed);
        if filter.query.as_deref() == Some("wait") {
            self.entered_stall.notify_one();
            std::future::pending().await
        } else {
            Ok(vec![])
        }
    }

    async fn workflow(
        &self,
        _: &RegistryPrincipal,
        _: WorkflowTargetInput,
    ) -> Result<WorkflowRegistryEntry, WorkflowRegistryErrorCode> {
        Err(WorkflowRegistryErrorCode::WorkflowNotFound)
    }
    async fn register_mutable_workflow(
        &self,
        _: &RegistryPrincipal,
        _: RegisterWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        Err(WorkflowRegistryErrorCode::Forbidden)
    }
    async fn update_mutable_workflow(
        &self,
        _: &RegistryPrincipal,
        _: UpdateWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        Err(WorkflowRegistryErrorCode::Forbidden)
    }
    async fn delete_mutable_workflow(
        &self,
        _: &RegistryPrincipal,
        _: DeleteMutableWorkflowInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        Err(WorkflowRegistryErrorCode::Forbidden)
    }
    async fn set_workflow_activation(
        &self,
        _: &RegistryPrincipal,
        _: SetWorkflowActivationInput,
        _: WorkflowActivationState,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        Err(WorkflowRegistryErrorCode::Forbidden)
    }
    async fn consolidate_workflows(
        &self,
        _: &RegistryPrincipal,
        _: ConsolidateWorkflowsInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        Err(WorkflowRegistryErrorCode::Forbidden)
    }
}

struct Sources;
#[async_trait]
impl PrincipalSources for Sources {
    async fn plugin_token(&self, _: &str) -> PluginAuthentication {
        PluginAuthentication::Unrecognized
    }
    async fn client_token(
        &self,
        _: &str,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        Ok(None)
    }
    async fn browser_session(
        &self,
        _: &HeaderMap,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        Ok(None)
    }
}
async fn call(
    addr: SocketAddr,
    method: &str,
    path: &str,
    body: &Value,
    browser: bool,
    cookie: Option<&str>,
) -> (u16, String, Value) {
    let payload = if method == "GET" {
        String::new()
    } else {
        body.to_string()
    };
    let mut wire = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n",
        payload.len()
    );
    if browser {
        wire.push_str("Origin: http://localhost\r\nX-Noko-CSRF: csrf\r\n");
    }
    if let Some(cookie) = cookie {
        wire.push_str(&format!("Cookie: {cookie}\r\n"));
    }
    wire.push_str("\r\n");
    wire.push_str(&payload);
    let mut stream = TcpStream::connect(addr).await.unwrap();
    stream.write_all(wire.as_bytes()).await.unwrap();
    let mut bytes = Vec::new();
    let result = tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut bytes))
        .await
        .unwrap();
    if let Err(error) = result {
        assert_eq!(error.kind(), std::io::ErrorKind::ConnectionReset);
        assert!(!bytes.is_empty());
    }
    let raw = String::from_utf8(bytes).unwrap();
    let (headers, body) = raw.split_once("\r\n\r\n").unwrap();
    let status = headers.split_whitespace().nth(1).unwrap().parse().unwrap();
    (
        status,
        headers.to_owned(),
        serde_json::from_str(body).unwrap(),
    )
}
fn cookie_from(headers: &str) -> String {
    headers
        .lines()
        .find_map(|line| line.strip_prefix("set-cookie: "))
        .unwrap()
        .split(';')
        .next()
        .unwrap()
        .to_owned()
}

fn assert_no_session_cookie(headers: &str) {
    assert!(!headers.lines().any(|line| {
        line.split_once(':')
            .is_some_and(|(name, _)| name.eq_ignore_ascii_case("set-cookie"))
    }));
}

fn assert_no_issued_session(headers: &str, body: &Value) {
    assert_no_session_cookie(headers);
    assert!(body.get("token").is_none());
}

#[tokio::test]
async fn signed_http_lifecycle_and_transport_boundaries() {
    let dir = tempfile::tempdir().unwrap();
    let service =
        Arc::new(PasskeyService::new(&dir.path().canonicalize().unwrap(), ORIGIN).unwrap());
    let instant = "2026-11-30T03:04:05Z".parse().unwrap();
    let clock = Arc::new(FakeClock::new(instant));
    let invitation = service.issue_invitation("Test User", instant).unwrap();
    let schema = Arc::new(GraphqlSchema::new(
        HostSurfaceProfile::ServeMachine,
        Arc::new(Registry::default()),
    ));
    let application = Arc::new(
        HttpApplication::new(
            ServerAdmission {
                authority: "localhost".into(),
                origin: ORIGIN.into(),
                csrf_token: b"csrf".to_vec(),
                anonymous_scope: None,
            },
            schema,
            Arc::new(Sources),
            ServerIdentity::new(Uuid::new_v4(), "fixture").unwrap(),
        )
        .with_additional_routes(Arc::new(PasskeyRoutes::new(service.clone(), clock, None))),
    );
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let stop = CancellationToken::new();
    let server = tokio::spawn(serve(
        listener,
        application,
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let key = SoftwareKey::new();
    let (status, headers, options) = call(
        addr,
        "POST",
        "/api/v1/auth/register/options",
        &json!({"invitation":invitation.token.as_str()}),
        true,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert!(
        headers
            .to_ascii_lowercase()
            .contains("cache-control: no-store")
    );
    let registration: CreationChallengeResponse =
        serde_json::from_value(json!({"publicKey":options["publicKey"]})).unwrap();
    let user = Uuid::from_slice(
        &URL_SAFE_NO_PAD
            .decode(options["publicKey"]["user"]["id"].as_str().unwrap())
            .unwrap(),
    )
    .unwrap();
    let (status, headers, body) = call(addr,"POST","/api/v1/auth/register/finish",&json!({"ceremonyID":options["ceremonyID"],"credential":key.registration(&registration,0x45)}),true,None).await;
    assert_eq!(status, 200);
    assert!(body.get("token").is_none());
    assert!(headers.contains("HttpOnly"));
    let first_cookie = cookie_from(&headers);
    let (_, _, signed_in) = call(
        addr,
        "GET",
        "/api/v1/auth/status",
        &json!({}),
        false,
        Some(&first_cookie),
    )
    .await;
    assert_eq!(signed_in["status"], "signed-in");
    let (status, _, login) = call(
        addr,
        "POST",
        "/api/v1/auth/login/options",
        &json!({}),
        true,
        None,
    )
    .await;
    assert_eq!(status, 200);
    let challenge: RequestChallengeResponse =
        serde_json::from_value(json!({"publicKey":login["publicKey"]})).unwrap();
    let assertion = key.assertion(&challenge, user, 0x05, 1);
    let (status, headers, body) = call(
        addr,
        "POST",
        "/api/v1/auth/login/finish",
        &json!({"ceremonyID":login["ceremonyID"],"credential":assertion}),
        true,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert!(body.get("token").is_none());
    let cookie = cookie_from(&headers);
    for (flags, handle, bad_signature) in [
        (0x01, user, false),
        (0x05, Uuid::new_v4(), false),
        (0x05, user, true),
    ] {
        let (_, _, options) = call(
            addr,
            "POST",
            "/api/v1/auth/login/options",
            &json!({}),
            true,
            None,
        )
        .await;
        let challenge: RequestChallengeResponse =
            serde_json::from_value(json!({"publicKey":options["publicKey"]})).unwrap();
        let mut assertion =
            serde_json::to_value(key.assertion(&challenge, handle, flags, 2)).unwrap();
        if bad_signature {
            assertion["response"]["signature"] = json!("AA");
        }
        let request = json!({"ceremonyID":options["ceremonyID"],"credential":assertion});
        let (status, _, _) = call(
            addr,
            "POST",
            "/api/v1/auth/login/finish",
            &request,
            true,
            None,
        )
        .await;
        assert_eq!(status, 401);
        let (status, _, _) = call(
            addr,
            "POST",
            "/api/v1/auth/login/finish",
            &request,
            true,
            None,
        )
        .await;
        assert_eq!(status, 410);
    }
    let (_, _, cancelled) = call(
        addr,
        "POST",
        "/api/v1/auth/device/start",
        &json!({}),
        false,
        None,
    )
    .await;
    let cancelled_secret =
        json!({"deviceID":cancelled["deviceID"],"deviceSecret":cancelled["deviceSecret"]});
    let (status, _, info) = call(
        addr,
        "POST",
        "/api/v1/auth/device/info",
        &json!({"deviceID":cancelled["deviceID"]}),
        true,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert_eq!(info["code"], cancelled["code"]);
    let (status, _, result) = call(
        addr,
        "POST",
        "/api/v1/auth/device/cancel",
        &cancelled_secret,
        false,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert_eq!(result["status"], "cancelled");
    let (status, _, _) = call(
        addr,
        "POST",
        "/api/v1/auth/device/poll",
        &cancelled_secret,
        false,
        None,
    )
    .await;
    assert_eq!(status, 410);
    let (status, _, device) = call(
        addr,
        "POST",
        "/api/v1/auth/device/start",
        &json!({}),
        false,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert!(
        device.get("deviceID").is_some()
            && device.get("deviceSecret").is_some()
            && device.get("verificationURL").is_some()
    );
    let secret = json!({"deviceID":device["deviceID"],"deviceSecret":device["deviceSecret"]});
    let (_, _, pending) = call(
        addr,
        "POST",
        "/api/v1/auth/device/poll",
        &secret,
        false,
        None,
    )
    .await;
    assert_eq!(pending["status"], "pending");
    let (_, _, login) = call(
        addr,
        "POST",
        "/api/v1/auth/login/options",
        &json!({"deviceID":device["deviceID"]}),
        true,
        None,
    )
    .await;
    let challenge: RequestChallengeResponse =
        serde_json::from_value(json!({"publicKey":login["publicKey"]})).unwrap();
    let assertion = key.assertion(&challenge, user, 0x05, 2);
    let (status, headers, authorized) = call(
        addr,
        "POST",
        "/api/v1/auth/login/finish",
        &json!({"ceremonyID":login["ceremonyID"],"credential":assertion}),
        true,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert_no_issued_session(&headers, &authorized);
    assert!(authorized == json!({"status":"authorized"}));
    let (status, headers, denied) = call(
        addr,
        "POST",
        "/api/v1/auth/device/poll",
        &secret,
        true,
        None,
    )
    .await;
    assert_eq!(status, 403);
    assert_no_issued_session(&headers, &denied);
    let (status, headers, polled) = call(
        addr,
        "POST",
        "/api/v1/auth/device/poll",
        &secret,
        false,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert_no_session_cookie(&headers);
    assert!(polled["status"] == "authorized");
    let native_token = polled["token"]
        .as_str()
        .filter(|token| !token.is_empty())
        .expect("native poll must issue a string session token");
    let native_user = service
        .is_authenticated(native_token, instant)
        .unwrap()
        .expect("native poll session must authenticate");
    assert_eq!(native_user.id, user);
    let (status, headers, replay) = call(
        addr,
        "POST",
        "/api/v1/auth/device/poll",
        &secret,
        false,
        None,
    )
    .await;
    assert_eq!(status, 410);
    assert_no_issued_session(&headers, &replay);
    let (status, headers, _) = call(
        addr,
        "POST",
        "/api/v1/auth/logout",
        &json!({}),
        true,
        Some(&format!("unrelated; {cookie}")),
    )
    .await;
    assert_eq!(status, 200);
    assert!(headers.contains("Max-Age=0"));
    let (_, _, signed_out) = call(
        addr,
        "GET",
        "/api/v1/auth/status",
        &json!({}),
        false,
        Some(&cookie),
    )
    .await;
    assert_eq!(signed_out["status"], "signed-out");
    let (status, _, _) = call(
        addr,
        "POST",
        "/api/v1/auth/login/options",
        &json!({}),
        false,
        None,
    )
    .await;
    assert_eq!(status, 403);
    let (status, _, _) = call(
        addr,
        "GET",
        "/api/v1/auth/login/options",
        &json!({}),
        false,
        None,
    )
    .await;
    assert_eq!(status, 405);
    let (status, _, _) = call(
        addr,
        "POST",
        "/api/v1/auth/login/unknown",
        &json!({}),
        true,
        None,
    )
    .await;
    assert_eq!(status, 404);
    let (status, _, _) = call(
        addr,
        "POST",
        "/api/v1/auth/device/start",
        &json!({"unknown":true}),
        false,
        None,
    )
    .await;
    assert_eq!(status, 400);
    let (status, _, _) = call(
        addr,
        "POST",
        "/api/v1/auth/device/start",
        &json!({"oversize":"x".repeat(65536)}),
        false,
        None,
    )
    .await;
    assert_eq!(status, 413);
    stop.cancel();
    server.await.unwrap().unwrap();
}

#[test]
fn discoverable_login_verifies_the_second_migrated_user_handle_and_counter() {
    use base64::engine::general_purpose::STANDARD;
    use noko_server::passkeys::{DiscoverableResult, PasskeyError};

    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let legacy = home.join(".riela/web-auth");
    noko_fsafe::ensure_private_dir(&legacy, &Default::default()).unwrap();
    drop(noko_flock::LockFile::open(&legacy.join("store.lock")).unwrap());
    let first_key = SoftwareKey::new();
    let target_key = SoftwareKey::new();
    let first_handle = [17; 32];
    let target_handle = [19; 32];
    let legacy_user = |name: &str, key: &SoftwareKey, handle: &[u8], credential_id: &[u8]| {
        json!({"id":encode(handle),"name":name,"enabled":true,"credentials":[{
            "id":encode(credential_id),"publicKey":STANDARD.encode(key.cose_key()),
            "signCount":3,"backupEligible":false,"revoked":false
        }]})
    };
    let state = json!({"version":1,"origin":ORIGIN,"invitations":{},"users":[
        legacy_user("First legacy user", &first_key, &first_handle, b"first-legacy-credential"),
        legacy_user("Target legacy user", &target_key, &target_handle, ID),
    ]});
    noko_fsafe::write_private(
        &legacy.join("credentials.json"),
        &serde_json::to_vec(&state).unwrap(),
    )
    .unwrap();
    PasskeyService::migrate_legacy(&home, ORIGIN).unwrap();
    let service = PasskeyService::new(&home, ORIGIN).unwrap();
    let first = service.provision_user("First legacy user").unwrap();
    let target = service.provision_user("Target legacy user").unwrap();
    assert_ne!(first.id, target.id);
    let now = "2026-11-30T03:04:05Z".parse().unwrap();
    let sign = |data: &[u8]| {
        target_key
            .0
            .sign(&SystemRandom::new(), data)
            .unwrap()
            .as_ref()
            .to_vec()
    };
    for (handle, counter) in [
        (target_handle.as_slice(), 3),
        (first_handle.as_slice(), 4),
        (target.id.as_bytes().as_slice(), 4),
    ] {
        let challenge = service
            .begin_discoverable_authentication(None, now)
            .unwrap();
        let assertion = signed_assertion(&challenge.response, ID, handle, 0x05, counter, sign);
        assert!(matches!(
            service.finish_discoverable_authentication(&challenge.ceremony_id, &assertion, now),
            Err(PasskeyError::Unauthorized)
        ));
    }
    let challenge = service
        .begin_discoverable_authentication(None, now)
        .unwrap();
    let assertion = signed_assertion(&challenge.response, ID, &target_handle, 0x05, 4, sign);
    let DiscoverableResult::Browser(session) = service
        .finish_discoverable_authentication(&challenge.ceremony_id, &assertion, now)
        .unwrap()
    else {
        panic!("discoverable browser login must issue a browser session");
    };
    assert_eq!(session.user_id, target.id);
    assert_eq!(session.credential_id, encode(ID));
    assert_eq!(
        service.is_authenticated(&session.token, now).unwrap(),
        Some(target)
    );
}
