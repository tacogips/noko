#![cfg(unix)]

use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};

use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use chrono::{DateTime, TimeDelta, Utc};
use ciborium::Value as Cbor;
use noko_server::passkeys::{
    CreationChallengeResponse, PasskeyError, PasskeyService, PublicKeyCredential,
    RegisterPublicKeyCredential, RequestChallengeResponse,
};
use ring::{
    digest::{SHA256, digest},
    rand::SystemRandom,
    signature::{
        ECDSA_P256_SHA256_ASN1_SIGNING, ECDSA_P384_SHA384_ASN1_SIGNING, EcdsaKeyPair, KeyPair,
        RSA_PKCS1_SHA256, RsaKeyPair, RsaPublicKeyComponents,
    },
};
use serde_json::{Value, json};
use uuid::Uuid;

const ORIGIN: &str = "https://noko.fixture.test";
const DOMAIN: &str = "noko.fixture.test";
const ID: &[u8] = b"offline-noko-fixture-credential";

struct Location {
    _owner: tempfile::TempDir,
    path: PathBuf,
}

impl Location {
    fn new() -> Self {
        let owner = tempfile::tempdir().unwrap();
        let path = owner.path().canonicalize().unwrap();
        Self {
            _owner: owner,
            path,
        }
    }

    fn service(&self) -> PasskeyService {
        PasskeyService::new(&self.path, ORIGIN).unwrap()
    }
}

fn now() -> DateTime<Utc> {
    "2026-11-30T03:04:05Z".parse().unwrap()
}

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

#[test]
fn verified_offline_passkey_persists_and_rechecks_counter_and_revocation() {
    let location = Location::new();
    let service = location.service();
    let now = now();
    let user = service.provision_user("  Fixture user ").unwrap();
    let registration = service.begin_registration(user.id, now).unwrap();
    assert_eq!(registration.response.public_key.rp.name, "Noko");
    assert_eq!(registration.response.public_key.rp.id, DOMAIN);
    let key = SoftwareKey::new();
    let response: RegisterPublicKeyCredential =
        serde_json::from_value(key.registration(&registration.response, 0x45)).unwrap();
    let session = service
        .finish_registration(&registration.ceremony_id, &response, now)
        .unwrap();
    assert_eq!(
        service.is_authenticated(&session.token, now).unwrap(),
        Some(user.clone())
    );
    assert_eq!(
        fs::metadata(location.path.join(".noko/web-auth/credentials.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    assert!(matches!(
        service.finish_registration(&registration.ceremony_id, &response, now),
        Err(PasskeyError::Expired)
    ));

    assert_eq!(
        service
            .is_authenticated(
                &session.token,
                now + TimeDelta::hours(8) - TimeDelta::milliseconds(1)
            )
            .unwrap(),
        Some(user.clone()),
    );
    assert!(
        service
            .is_authenticated(&session.token, now + TimeDelta::hours(8))
            .unwrap()
            .is_none()
    );

    let reopened = location.service();
    assert!(
        reopened
            .is_authenticated(&session.token, now)
            .unwrap()
            .is_none()
    );
    let one = service.begin_authentication(user.id, now).unwrap();
    let two = reopened.begin_authentication(user.id, now).unwrap();
    let assertion = key.assertion(&one.response, user.id, 0x05, 1);
    let raced_assertion = key.assertion(&two.response, user.id, 0x05, 1);
    let authenticated = service
        .finish_authentication(&one.ceremony_id, &assertion, now)
        .unwrap();
    assert!(matches!(
        reopened.finish_authentication(&two.ceremony_id, &raced_assertion, now),
        Err(PasskeyError::Unauthorized)
    ));
    assert_eq!(
        service.is_authenticated(&authenticated.token, now).unwrap(),
        Some(user)
    );
    reopened
        .revoke_credential(&authenticated.credential_id)
        .unwrap();
    assert!(
        service
            .is_authenticated(&authenticated.token, now)
            .unwrap()
            .is_none()
    );
    assert!(
        service
            .is_authenticated(&session.token, now)
            .unwrap()
            .is_none()
    );
    assert!(matches!(
        service.begin_authentication(authenticated.user_id, now),
        Err(PasskeyError::Unauthorized)
    ));
}

#[test]
fn invalid_registration_inputs_cannot_create_credentials_or_reuse_a_ceremony() {
    let location = Location::new();
    let service = location.service();
    let user = service.provision_user("Fixture").unwrap();
    let key = SoftwareKey::new();
    for issue in [
        "cross-origin",
        "top-origin",
        "wrong-id",
        "bad-flags",
        "depth",
        "forged-challenge",
    ] {
        let challenge = service.begin_registration(user.id, now()).unwrap();
        let mut response = key.registration(
            &challenge.response,
            if issue == "bad-flags" { 0x55 } else { 0x45 },
        );
        match issue {
            "cross-origin" | "top-origin" | "forged-challenge" => {
                let mut data: Value = serde_json::from_slice(&client_data(
                    "webauthn.create",
                    challenge.response.public_key.challenge.as_slice(),
                ))
                .unwrap();
                match issue {
                    "cross-origin" => data["crossOrigin"] = json!(true),
                    "top-origin" => data["topOrigin"] = Value::Null,
                    _ => data["challenge"] = json!(encode(b"not-generated-by-server")),
                }
                response["response"]["clientDataJSON"] =
                    json!(encode(&serde_json::to_vec(&data).unwrap()));
            }
            "wrong-id" => response["id"] = json!("misbound"),
            "depth" => {
                let mut value = Cbor::Null;
                for _ in 0..20 {
                    value = Cbor::Array(vec![value]);
                }
                response["response"]["attestationObject"] = json!(encode(&cbor(value)));
            }
            _ => {}
        }
        let response = serde_json::from_value(response).unwrap();
        assert!(
            matches!(
                service.finish_registration(&challenge.ceremony_id, &response, now()),
                Err(PasskeyError::Unauthorized | PasskeyError::InvalidRequest)
            ),
            "{issue} unexpectedly passed"
        );
        assert!(matches!(
            service.finish_registration(&challenge.ceremony_id, &response, now()),
            Err(PasskeyError::Expired)
        ));
    }
    assert!(matches!(
        service.begin_authentication(user.id, now()),
        Err(PasskeyError::Unauthorized)
    ));
}

#[test]
fn passkey_origin_store_permissions_and_ceremony_lifetime_fail_closed() {
    let location = Location::new();
    for origin in [
        "https://noko.fixture.test/",
        "https://@noko.fixture.test",
        "https://noko.fixture.test:0",
        "https://noko.fixture.test:",
        "https://noko_bad.fixture.test",
        "https://noko.fixture.test.",
        "https://noko.fixture.test#",
        "https://noko.fixture.test?foo",
        "http://noko.fixture.test",
        "http://127.0.0.1",
        "http://[::1]",
    ] {
        assert!(
            matches!(
                PasskeyService::new(&location.path, origin),
                Err(PasskeyError::InvalidOrigin)
            ),
            "{origin}"
        );
    }
    assert!(PasskeyService::new(&location.path, "http://localhost:8787").is_ok());
    let service = location.service();
    let user = service.provision_user("Fixture").unwrap();
    assert_eq!(user, service.provision_user("Fixture").unwrap());
    let registration = service.begin_registration(user.id, now()).unwrap();
    let response =
        serde_json::from_value(SoftwareKey::new().registration(&registration.response, 0x45))
            .unwrap();
    assert!(matches!(
        service.finish_registration(
            &registration.ceremony_id,
            &response,
            now() + TimeDelta::seconds(300)
        ),
        Err(PasskeyError::Expired)
    ));
    assert!(matches!(
        PasskeyService::new(&location.path, "https://other.fixture.test"),
        Err(PasskeyError::OriginMismatch)
    ));
    let another = service.begin_registration(user.id, now()).unwrap();
    location.service().revoke_user(user.id).unwrap();
    let response =
        serde_json::from_value(SoftwareKey::new().registration(&another.response, 0x45)).unwrap();
    assert!(matches!(
        service.finish_registration(&another.ceremony_id, &response, now()),
        Err(PasskeyError::Unauthorized)
    ));
    assert!(matches!(
        service.provision_user("Fixture"),
        Err(PasskeyError::Unauthorized)
    ));
    fs::set_permissions(
        location.path.join(".noko/web-auth/credentials.json"),
        fs::Permissions::from_mode(0o644),
    )
    .unwrap();
    assert!(matches!(
        PasskeyService::new(&location.path, ORIGIN),
        Err(PasskeyError::StoreUnavailable)
    ));
}

#[test]
fn enrollment_rate_and_pending_ceremonies_are_bounded() {
    let location = Location::new();
    let service = location.service();
    let user = service.provision_user("Fixture").unwrap();
    let start = now();
    for minute in 0..4 {
        let instant = start + TimeDelta::minutes(minute);
        for _ in 0..60 {
            service.begin_registration(user.id, instant).unwrap();
        }
        assert!(matches!(
            service.begin_registration(user.id, instant),
            Err(PasskeyError::Capacity)
        ));
    }
    for _ in 0..16 {
        service
            .begin_registration(user.id, start + TimeDelta::minutes(4))
            .unwrap();
    }
    assert!(matches!(
        service.begin_registration(user.id, start + TimeDelta::minutes(4)),
        Err(PasskeyError::Capacity)
    ));
    assert!(
        service
            .begin_registration(user.id, start + TimeDelta::minutes(5))
            .is_ok()
    );
}

#[test]
fn incompatible_legacy_store_is_preserved_and_requires_migration() {
    let location = Location::new();
    let legacy = location.path.join(".riela/web-auth");
    noko_fsafe::ensure_private_dir(&legacy, &Default::default()).unwrap();
    let path = legacy.join("credentials.json");
    let bytes =
        serde_json::to_vec(&json!({"version":1,"origin":ORIGIN,"users":[],"invitations":{}}))
            .unwrap();
    noko_fsafe::write_private(&path, &bytes).unwrap();
    assert!(matches!(
        PasskeyService::new(&location.path, ORIGIN),
        Err(PasskeyError::MigrationRequired)
    ));
    assert_eq!(fs::read(&path).unwrap(), bytes);
    assert!(!location.path.join(".noko").exists());
}

#[test]
fn explicit_legacy_import_preserves_the_signed_credential_and_revocations() {
    use noko_flock::{LockFile, LockMode};

    let location = Location::new();
    let legacy = location.path.join(".riela/web-auth");
    let path = legacy.join("credentials.json");
    noko_fsafe::ensure_private_dir(&legacy, &Default::default()).unwrap();
    let lock = LockFile::open(&legacy.join("store.lock")).unwrap();
    let software_key = SoftwareKey::new();
    let handle = [17; 32];
    let previous_invite = encode(&[39; 32]);
    let previous_digest = encode(digest(&SHA256, previous_invite.as_bytes()).as_ref());
    let key = json!({
        "id":encode(ID), "publicKey":STANDARD.encode(software_key.cose_key()),
        "signCount":3, "backupEligible":true, "revoked":false
    });
    let revoked_id = encode(b"offline-previously-revoked-key");
    let mut revoked_key = key.clone();
    revoked_key["id"] = json!(revoked_id);
    revoked_key["revoked"] = json!(true);
    let mut legacy_state = json!({
        "version":1, "origin":ORIGIN,
        "users":[
            {"id":encode(&handle), "name":"Previously enrolled", "enabled":true,
             "credentials":[key, revoked_key]},
            {"id":encode(&[32;32]), "name":"Disabled user", "enabled":false,
             "credentials":[]}
        ],
        "invitations":{(previous_digest):{"userID":encode(&handle),"expiresAt":999_999_999}}
    });
    let canonical = location.path.join(".noko/web-auth/credentials.json");
    // A typed, valid-looking V1 snapshot containing trailing COSE data is not partially imported.
    let mut with_trailer = software_key.cose_key();
    with_trailer.push(0);
    legacy_state["users"][0]["credentials"][1]["publicKey"] = json!(STANDARD.encode(with_trailer));
    noko_fsafe::write_private(&path, &serde_json::to_vec(&legacy_state).unwrap()).unwrap();
    assert!(matches!(
        PasskeyService::migrate_legacy(&location.path, ORIGIN),
        Err(PasskeyError::MigrationUnsupported)
    ));
    assert!(!canonical.exists());
    legacy_state["users"][0]["credentials"][1]["publicKey"] =
        json!(STANDARD.encode(software_key.cose_key()));
    let original = serde_json::to_vec(&legacy_state).unwrap();
    noko_fsafe::write_private(&path, &original).unwrap();

    lock.lock(LockMode::Exclusive).unwrap();
    assert!(matches!(
        PasskeyService::migrate_legacy(&location.path, ORIGIN),
        Err(PasskeyError::StoreUnavailable)
    ));
    assert!(!canonical.exists());
    drop(lock);
    assert!(matches!(
        PasskeyService::migrate_legacy(&location.path, "https://different.fixture.test"),
        Err(PasskeyError::OriginMismatch)
    ));
    assert!(!canonical.exists());
    let migrated = PasskeyService::migrate_legacy(&location.path, ORIGIN).unwrap();
    assert_eq!(migrated.users, 2);
    assert_eq!(migrated.credentials, 2);
    assert_eq!(migrated.invitations_requiring_reissue, 1);
    let initial = fs::read(&canonical).unwrap();
    assert!(matches!(
        PasskeyService::migrate_legacy(&location.path, ORIGIN),
        Err(PasskeyError::MigrationConflict)
    ));
    assert_eq!(fs::read(&canonical).unwrap(), initial);
    assert_eq!(fs::read(&path).unwrap(), original);

    let service = location.service();
    let now = now();
    assert!(matches!(
        service.provision_user("Disabled user"),
        Err(PasskeyError::Unauthorized)
    ));
    assert!(matches!(
        service.begin_invited_registration(&previous_invite, now),
        Err(PasskeyError::Expired)
    ));
    let user = service.provision_user("Previously enrolled").unwrap();
    let challenge = service.begin_authentication(user.id, now).unwrap();
    let allowed = &challenge.response.public_key.allow_credentials;
    assert_eq!(allowed.len(), 1);
    assert_eq!(allowed[0].id.as_slice(), ID);
    let mapped_handle = software_key.assertion(&challenge.response, user.id, 0x1d, 4);
    assert!(matches!(
        service.finish_authentication(&challenge.ceremony_id, &mapped_handle, now),
        Err(PasskeyError::Unauthorized)
    ));
    let challenge = service.begin_authentication(user.id, now).unwrap();
    let mut stale = software_key.assertion(&challenge.response, user.id, 0x1d, 3);
    stale.response.user_handle = Some(handle.to_vec());
    assert!(matches!(
        service.finish_authentication(&challenge.ceremony_id, &stale, now),
        Err(PasskeyError::Unauthorized)
    ));
    let challenge = service.begin_authentication(user.id, now).unwrap();
    let mut proof = software_key.assertion(&challenge.response, user.id, 0x1d, 4);
    proof.response.user_handle = Some(handle.to_vec());
    let session = service
        .finish_authentication(&challenge.ceremony_id, &proof, now)
        .unwrap();
    assert_eq!(
        service.is_authenticated(&session.token, now).unwrap(),
        Some(user.clone())
    );
    location.service().revoke_credential(&encode(ID)).unwrap();
    assert!(
        service
            .is_authenticated(&session.token, now)
            .unwrap()
            .is_none()
    );
    assert_eq!(fs::read(&path).unwrap(), original);
}

#[test]
fn legacy_import_authenticates_es384_and_rs256_with_the_original_keys() {
    let location = Location::new();
    let legacy = location.path.join(".riela/web-auth");
    noko_fsafe::ensure_private_dir(&legacy, &Default::default()).unwrap();
    let _lock = noko_flock::LockFile::open(&legacy.join("store.lock")).unwrap();
    let rng = SystemRandom::new();
    let ec_key = EcdsaKeyPair::generate_pkcs8(&ECDSA_P384_SHA384_ASN1_SIGNING, &rng).unwrap();
    let ec_key =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P384_SHA384_ASN1_SIGNING, ec_key.as_ref(), &rng).unwrap();
    // Deliberately public software-authenticator fixture. Never used as a live key.
    let rsa_key = RsaKeyPair::from_der(include_bytes!(
        "fixtures/webauthn-rs256-test-only.pkcs1.der"
    ))
    .unwrap();
    let RsaPublicKeyComponents { n, e } = RsaPublicKeyComponents::<Vec<u8>>::from(rsa_key.public());
    let rsa_cose = |algorithm: i64| {
        cbor(Cbor::Map(vec![
            (Cbor::from(1), Cbor::from(3)),
            (Cbor::from(3), Cbor::from(algorithm)),
            (Cbor::from(-1), Cbor::Bytes(n.clone())),
            (Cbor::from(-2), Cbor::Bytes(e.clone())),
        ]))
    };
    let ec_id = b"offline-legacy-p384-credential";
    let rsa_id = b"offline-legacy-rsa-credential";
    let handle = [37; 32];
    let legacy_credential = |id: &[u8], cose: Vec<u8>, counter| {
        json!({
            "id": encode(id), "publicKey": STANDARD.encode(cose),
            "signCount": counter, "backupEligible": false, "revoked": false
        })
    };
    let mut snapshot = json!({
        "version": 1, "origin": ORIGIN, "invitations": {},
        "users": [{ "id": encode(&handle), "name": "Legacy multi-key", "enabled": true,
            "credentials": [
                legacy_credential(ec_id, cose_ecdsa(&ec_key, -35, 2), 10),
                legacy_credential(rsa_id, rsa_cose(-37), 20),
            ]
        }]
    });
    let source = legacy.join("credentials.json");
    let pss_snapshot = serde_json::to_vec(&snapshot).unwrap();
    noko_fsafe::write_private(&source, &pss_snapshot).unwrap();
    assert!(matches!(
        PasskeyService::migrate_legacy(&location.path, ORIGIN),
        Err(PasskeyError::MigrationUnsupported)
    ));
    assert_eq!(fs::read(&source).unwrap(), pss_snapshot);
    assert!(
        !location
            .path
            .join(".noko/web-auth/credentials.json")
            .exists()
    );

    snapshot["users"][0]["credentials"][1] = legacy_credential(rsa_id, rsa_cose(-257), 20);
    let original = serde_json::to_vec(&snapshot).unwrap();
    noko_fsafe::write_private(&source, &original).unwrap();
    let migrated = PasskeyService::migrate_legacy(&location.path, ORIGIN).unwrap();
    assert_eq!(migrated.credentials, 2);
    let service = location.service();
    let now = now();
    let user = service.provision_user("Legacy multi-key").unwrap();
    let ec_sign = |data: &[u8]| ec_key.sign(&rng, data).unwrap().as_ref().to_vec();
    let rsa_sign = |data: &[u8]| {
        let mut signature = vec![0; rsa_key.public().modulus_len()];
        rsa_key
            .sign(&RSA_PKCS1_SHA256, &rng, data, &mut signature)
            .unwrap();
        signature
    };
    for (id, imported_count, sign) in [
        (ec_id.as_slice(), 10, &ec_sign as &dyn Fn(&[u8]) -> Vec<u8>),
        (rsa_id.as_slice(), 20, &rsa_sign),
    ] {
        for (flags, counter) in [(0x05, imported_count), (0x01, imported_count + 1)] {
            let challenge = service.begin_authentication(user.id, now).unwrap();
            let response = signed_assertion(&challenge.response, id, &handle, flags, counter, sign);
            assert!(matches!(
                service.finish_authentication(&challenge.ceremony_id, &response, now),
                Err(PasskeyError::Unauthorized)
            ));
        }
        let challenge = service.begin_authentication(user.id, now).unwrap();
        let response = signed_assertion(
            &challenge.response,
            id,
            &handle,
            0x05,
            imported_count + 1,
            sign,
        );
        let session = service
            .finish_authentication(&challenge.ceremony_id, &response, now)
            .unwrap();
        assert_eq!(session.credential_id, encode(id));
        assert_eq!(
            service.is_authenticated(&session.token, now).unwrap(),
            Some(user.clone())
        );
        location
            .service()
            .revoke_credential(&session.credential_id)
            .unwrap();
        assert!(
            service
                .is_authenticated(&session.token, now)
                .unwrap()
                .is_none()
        );
    }
    assert_eq!(fs::read(source).unwrap(), original);
}

#[test]
fn durable_invitations_are_digest_only_and_consumed_with_verified_enrollment() {
    let location = Location::new();
    let service = location.service();
    let now = now();
    let invite = service.issue_invitation("  Invited user ", now).unwrap();
    assert_eq!(invite.expires_at, now + TimeDelta::seconds(900));
    let path = location.path.join(".noko/web-auth/credentials.json");
    let stored = fs::read_to_string(&path).unwrap();
    assert!(!stored.contains(&*invite.token));
    let encoded_digest = encode(digest(&SHA256, invite.token.as_bytes()).as_ref());
    assert!(stored.contains(&encoded_digest));

    let reopened = location.service();
    let first = service
        .begin_invited_registration(&invite.token, now)
        .unwrap();
    let competing = reopened
        .begin_invited_registration(&invite.token, now)
        .unwrap();
    let key = SoftwareKey::new();
    let response = serde_json::from_value(key.registration(&first.response, 0x45)).unwrap();
    let competing_response =
        serde_json::from_value(key.registration(&competing.response, 0x45)).unwrap();
    let session = service
        .finish_registration(&first.ceremony_id, &response, now)
        .unwrap();
    assert_eq!(session.user_id, invite.user_id);
    assert!(matches!(
        reopened.finish_registration(&competing.ceremony_id, &competing_response, now),
        Err(PasskeyError::Expired)
    ));
    assert!(matches!(
        reopened.begin_invited_registration(&invite.token, now),
        Err(PasskeyError::Expired)
    ));
    assert!(!fs::read_to_string(&path).unwrap().contains(&encoded_digest));

    let expiring = service.issue_invitation("Another fixture", now).unwrap();
    let late = reopened
        .begin_invited_registration(&expiring.token, expiring.expires_at - TimeDelta::seconds(1))
        .unwrap();
    let response = serde_json::from_value(key.registration(&late.response, 0x45)).unwrap();
    assert!(matches!(
        reopened.finish_registration(&late.ceremony_id, &response, expiring.expires_at),
        Err(PasskeyError::Expired)
    ));

    let revoked = service.issue_invitation("Revoked fixture", now).unwrap();
    reopened.revoke_user(revoked.user_id).unwrap();
    assert!(matches!(
        service.begin_invited_registration(&revoked.token, now),
        Err(PasskeyError::Expired)
    ));
}

#[test]
fn invitation_capacity_and_name_bounds_are_independent_of_ceremonies() {
    let location = Location::new();
    let service = location.service();
    let now = now();
    for name in ["", "   ", "bad\u{1f}name", &"x".repeat(101)] {
        assert!(matches!(
            service.issue_invitation(name, now),
            Err(PasskeyError::InvalidRequest)
        ));
    }
    for _ in 0..256 {
        service.issue_invitation("Fixture", now).unwrap();
    }
    assert!(matches!(
        service.issue_invitation("Fixture", now),
        Err(PasskeyError::Capacity)
    ));
    assert!(
        service
            .issue_invitation("Fixture", now + TimeDelta::seconds(900))
            .is_ok()
    );
}

#[test]
fn device_exchange_requires_signed_assertion_and_its_secret_then_consumes_once() {
    use noko_server::passkeys::DevicePoll;

    let location = Location::new();
    let service = location.service();
    let now = now();
    let user = service.provision_user("Device fixture").unwrap();
    let registration = service.begin_registration(user.id, now).unwrap();
    let key = SoftwareKey::new();
    let response = serde_json::from_value(key.registration(&registration.response, 0x45)).unwrap();
    let registered = service
        .finish_registration(&registration.ceremony_id, &response, now)
        .unwrap();
    let target = service.start_device(now).unwrap();
    let info = service.device_info(&target.id, now).unwrap();
    assert_eq!(info.code, target.code);
    assert_eq!(info.origin, ORIGIN);
    assert_eq!(
        target.verification_url,
        format!("{ORIGIN}/#/auth/device/{}", target.id)
    );
    assert!(matches!(
        service.poll_device(&target.id, &target.secret, now),
        Ok(DevicePoll::Pending)
    ));
    let wrong_secret = encode(&[0; 32]);
    assert!(matches!(
        service.poll_device(&target.id, &wrong_secret, now),
        Err(PasskeyError::Expired)
    ));

    let challenge = service
        .begin_device_authentication(&target.id, user.id, now)
        .unwrap();
    let assertion = key.assertion(&challenge.response, user.id, 0x05, 1);
    service
        .finish_device_authentication(&challenge.ceremony_id, &assertion, now)
        .unwrap();
    assert!(matches!(
        service.device_info(&target.id, now),
        Err(PasskeyError::Expired)
    ));
    let DevicePoll::Authorized(session) = service
        .poll_device(&target.id, &target.secret, now)
        .unwrap()
    else {
        panic!("expected authorization");
    };
    assert_eq!(session.user_id, user.id);
    assert_eq!(
        service.is_authenticated(&session.token, now).unwrap(),
        Some(user.clone())
    );
    assert!(matches!(
        service.poll_device(&target.id, &target.secret, now),
        Err(PasskeyError::Expired)
    ));

    let cancelled = service.start_device(now).unwrap();
    assert!(matches!(
        service.cancel_device(&cancelled.id, &wrong_secret, now),
        Err(PasskeyError::Expired)
    ));
    service
        .cancel_device(&cancelled.id, &cancelled.secret, now)
        .unwrap();
    assert!(matches!(
        service.device_info(&cancelled.id, now),
        Err(PasskeyError::Expired)
    ));

    let revoked = service.start_device(now).unwrap();
    let challenge = service
        .begin_device_authentication(&revoked.id, user.id, now)
        .unwrap();
    let assertion = key.assertion(&challenge.response, user.id, 0x05, 2);
    service
        .finish_device_authentication(&challenge.ceremony_id, &assertion, now)
        .unwrap();
    location
        .service()
        .revoke_credential(&registered.credential_id)
        .unwrap();
    assert!(matches!(
        service.poll_device(&revoked.id, &revoked.secret, now),
        Err(PasskeyError::Unauthorized)
    ));
    assert!(matches!(
        service.poll_device(&revoked.id, &revoked.secret, now),
        Err(PasskeyError::Expired)
    ));

    let stored = fs::read_to_string(location.path.join(".noko/web-auth/credentials.json")).unwrap();
    assert!(!stored.contains(&*target.secret) && !stored.contains(&target.id));
}

#[test]
fn device_rate_pending_capacity_and_expiry_have_their_own_budget() {
    use noko_server::passkeys::DevicePoll;

    let location = Location::new();
    let service = location.service();
    let user = service.provision_user("Fixture").unwrap();
    let start = now();
    for _ in 0..60 {
        service.begin_registration(user.id, start).unwrap();
    }
    assert!(matches!(
        service.begin_registration(user.id, start),
        Err(PasskeyError::Capacity)
    ));

    let first = service.start_device(start).unwrap();
    for minute in 0..4 {
        let first_index = usize::from(minute == 0);
        for _ in first_index..60 {
            service
                .start_device(start + TimeDelta::minutes(minute))
                .unwrap();
        }
        assert!(matches!(
            service.start_device(start + TimeDelta::minutes(minute)),
            Err(PasskeyError::Capacity)
        ));
    }
    for _ in 0..16 {
        service.start_device(start + TimeDelta::minutes(4)).unwrap();
    }
    assert!(matches!(
        service.start_device(start + TimeDelta::minutes(4)),
        Err(PasskeyError::Capacity)
    ));
    assert!(matches!(
        service.poll_device(
            &first.id,
            &first.secret,
            first.expires_at - TimeDelta::seconds(1)
        ),
        Ok(DevicePoll::Pending)
    ));
    assert!(matches!(
        service.poll_device(&first.id, &first.secret, first.expires_at),
        Err(PasskeyError::Expired)
    ));
    assert!(service.start_device(start + TimeDelta::minutes(5)).is_ok());
}
