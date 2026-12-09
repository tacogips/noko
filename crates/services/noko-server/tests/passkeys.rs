#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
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
const CREDENTIALS: &str = ".noko/web-auth/credentials.json";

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
        registration_response(challenge, ID, &self.cose_key(), flags, 0)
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

fn registration_response(
    challenge: &CreationChallengeResponse,
    credential_id: &[u8],
    cose_key: &[u8],
    flags: u8,
    counter: u32,
) -> Value {
    let mut auth_data = authenticator_data(flags, counter);
    auth_data.extend([0; 16]);
    auth_data.extend(u16::try_from(credential_id.len()).unwrap().to_be_bytes());
    auth_data.extend(credential_id);
    auth_data.extend(cose_key);
    let attestation = cbor(Cbor::Map(vec![
        (Cbor::Text("fmt".into()), Cbor::Text("none".into())),
        (Cbor::Text("attStmt".into()), Cbor::Map(vec![])),
        (Cbor::Text("authData".into()), Cbor::Bytes(auth_data)),
    ]));
    json!({
        "id":encode(credential_id), "rawId":encode(credential_id), "type":"public-key",
        "response":{
            "attestationObject":encode(&attestation),
            "clientDataJSON":encode(&client_data("webauthn.create", challenge.public_key.challenge.as_slice()))
        }
    })
}

/// Complete one host-authorized native registration.
fn enroll(
    service: &PasskeyService,
    user: Uuid,
    credential_id: &[u8],
    cose_key: &[u8],
    flags: u8,
    counter: u32,
) {
    let challenge = service.begin_registration(user, now()).unwrap();
    let response = serde_json::from_value(registration_response(
        &challenge.response,
        credential_id,
        cose_key,
        flags,
        counter,
    ))
    .unwrap();
    service
        .finish_registration(&challenge.ceremony_id, &response, now())
        .unwrap();
}

/// Publish private store bytes underneath `home`, as an external writer would.
fn write_store(directory: &Path, bytes: &[u8]) -> PathBuf {
    noko_fsafe::ensure_private_dir(directory, &Default::default()).unwrap();
    let path = directory.join("credentials.json");
    noko_fsafe::write_private(&path, bytes).unwrap();
    path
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
fn riela_web_auth_store_is_ignored_and_left_untouched() {
    // A donor store that is valid under the current schema: only its location differs.
    let donor = Location::new();
    let donor_service = donor.service();
    let now = now();
    let enrolled = donor_service.provision_user("Previously enrolled").unwrap();
    let key = SoftwareKey::new();
    enroll(&donor_service, enrolled.id, ID, &key.cose_key(), 0x45, 0);
    let invitation = donor_service
        .issue_invitation("Previously invited", now)
        .unwrap();
    let current_schema = fs::read(donor.path.join(CREDENTIALS)).unwrap();
    let version_one =
        serde_json::to_vec(&json!({"version":1,"origin":ORIGIN,"users":[],"invitations":{}}))
            .unwrap();

    for snapshot in [current_schema, version_one, b"{not json".to_vec()] {
        let location = Location::new();
        let directory = location.path.join(".riela/web-auth");
        let path = write_store(&directory, &snapshot);
        let service = location.service();
        assert!(service.users().unwrap().is_empty());
        assert!(matches!(
            service.begin_authentication(enrolled.id, now),
            Err(PasskeyError::Unauthorized)
        ));
        assert!(matches!(
            service.begin_invited_registration(&invitation.token, now),
            Err(PasskeyError::Expired)
        ));
        assert!(!location.path.join(".noko").exists());

        let provisioned = service.provision_user("Previously enrolled").unwrap();
        assert_ne!(provisioned.id, enrolled.id);
        assert_eq!(service.users().unwrap(), vec![provisioned]);
        assert_eq!(fs::read(&path).unwrap(), snapshot);
        let entries: Vec<_> = fs::read_dir(&directory)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(entries, ["credentials.json"]);
    }
}

#[test]
fn version_one_current_store_fails_closed_and_is_preserved() {
    let location = Location::new();
    let service = location.service();
    let bytes = serde_json::to_vec(&json!({
        "version":1, "origin":ORIGIN, "invitations":{},
        "users":[{"id":encode(&[17; 32]), "name":"Old shape", "enabled":true, "credentials":[]}]
    }))
    .unwrap();
    let path = write_store(&location.path.join(".noko/web-auth"), &bytes);
    assert!(matches!(
        PasskeyService::new(&location.path, ORIGIN),
        Err(PasskeyError::StoreUnavailable)
    ));
    assert!(matches!(
        service.users(),
        Err(PasskeyError::StoreUnavailable)
    ));
    assert!(matches!(
        service.provision_user("Replacement"),
        Err(PasskeyError::StoreUnavailable)
    ));
    assert_eq!(fs::read(&path).unwrap(), bytes);
}

#[test]
fn current_store_carrying_a_legacy_user_handle_fails_closed() {
    let location = Location::new();
    let service = location.service();
    let user = service.provision_user("Fixture").unwrap();
    enroll(
        &service,
        user.id,
        ID,
        &SoftwareKey::new().cose_key(),
        0x45,
        0,
    );
    let directory = location.path.join(".noko/web-auth");
    let mut state: Value =
        serde_json::from_slice(&fs::read(location.path.join(CREDENTIALS)).unwrap()).unwrap();
    let credential = state["users"][0]["credentials"][0].as_object_mut().unwrap();
    assert!(
        credential
            .insert("legacyUserHandle".into(), json!([17; 32].to_vec()))
            .is_none()
    );
    let bytes = serde_json::to_vec(&state).unwrap();
    let path = write_store(&directory, &bytes);
    assert!(matches!(
        PasskeyService::new(&location.path, ORIGIN),
        Err(PasskeyError::StoreUnavailable)
    ));
    assert!(matches!(
        service.begin_authentication(user.id, now()),
        Err(PasskeyError::StoreUnavailable)
    ));
    assert!(matches!(
        service.revoke_user(user.id),
        Err(PasskeyError::StoreUnavailable)
    ));
    assert_eq!(fs::read(&path).unwrap(), bytes);
}

#[test]
fn authentication_binds_user_handle_backup_eligibility_counter_and_revocation() {
    let location = Location::new();
    let service = location.service();
    let now = now();
    let user = service.provision_user("Two keys").unwrap();
    let key = SoftwareKey::new();
    // Attested, backup eligible, user verified and present, with a used counter.
    enroll(&service, user.id, ID, &key.cose_key(), 0x4d, 3);
    let revoked_id = b"offline-previously-revoked-key";
    enroll(
        &service,
        user.id,
        revoked_id,
        &SoftwareKey::new().cose_key(),
        0x45,
        0,
    );
    service.revoke_credential(&encode(revoked_id)).unwrap();

    let challenge = service.begin_authentication(user.id, now).unwrap();
    let allowed = &challenge.response.public_key.allow_credentials;
    assert_eq!(allowed.len(), 1);
    assert_eq!(allowed[0].id.as_slice(), ID);
    for (handle, flags, counter) in [
        (Uuid::new_v4(), 0x1d, 4),
        (user.id, 0x1d, 3),
        (user.id, 0x05, 4),
    ] {
        let challenge = service.begin_authentication(user.id, now).unwrap();
        let assertion = key.assertion(&challenge.response, handle, flags, counter);
        assert!(matches!(
            service.finish_authentication(&challenge.ceremony_id, &assertion, now),
            Err(PasskeyError::Unauthorized)
        ));
    }
    let challenge = service.begin_authentication(user.id, now).unwrap();
    let assertion = key.assertion(&challenge.response, user.id, 0x1d, 4);
    let session = service
        .finish_authentication(&challenge.ceremony_id, &assertion, now)
        .unwrap();
    assert_eq!(
        service.is_authenticated(&session.token, now).unwrap(),
        Some(user)
    );
    location.service().revoke_credential(&encode(ID)).unwrap();
    assert!(
        service
            .is_authenticated(&session.token, now)
            .unwrap()
            .is_none()
    );
}

#[test]
fn es384_and_rs256_credentials_authenticate_with_their_registered_keys() {
    let location = Location::new();
    let service = location.service();
    let now = now();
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
    let ec_id = b"offline-native-p384-credential";
    let rsa_id = b"offline-native-rsa-credential";
    let user = service.provision_user("Multi-key").unwrap();

    // PS256 is not among the offered algorithms.
    let challenge = service.begin_registration(user.id, now).unwrap();
    let response = serde_json::from_value(registration_response(
        &challenge.response,
        rsa_id,
        &rsa_cose(-37),
        0x45,
        20,
    ))
    .unwrap();
    assert!(matches!(
        service.finish_registration(&challenge.ceremony_id, &response, now),
        Err(PasskeyError::Unauthorized)
    ));
    assert!(matches!(
        service.begin_authentication(user.id, now),
        Err(PasskeyError::Unauthorized)
    ));

    enroll(
        &service,
        user.id,
        ec_id,
        &cose_ecdsa(&ec_key, -35, 2),
        0x45,
        10,
    );
    enroll(&service, user.id, rsa_id, &rsa_cose(-257), 0x45, 20);
    let ec_sign = |data: &[u8]| ec_key.sign(&rng, data).unwrap().as_ref().to_vec();
    let rsa_sign = |data: &[u8]| {
        let mut signature = vec![0; rsa_key.public().modulus_len()];
        rsa_key
            .sign(&RSA_PKCS1_SHA256, &rng, data, &mut signature)
            .unwrap();
        signature
    };
    let handle = user.id.as_bytes();
    for (id, registered_count, sign) in [
        (ec_id.as_slice(), 10, &ec_sign as &dyn Fn(&[u8]) -> Vec<u8>),
        (rsa_id.as_slice(), 20, &rsa_sign),
    ] {
        for (flags, counter) in [(0x05, registered_count), (0x01, registered_count + 1)] {
            let challenge = service.begin_authentication(user.id, now).unwrap();
            let response = signed_assertion(&challenge.response, id, handle, flags, counter, sign);
            assert!(matches!(
                service.finish_authentication(&challenge.ceremony_id, &response, now),
                Err(PasskeyError::Unauthorized)
            ));
        }
        let challenge = service.begin_authentication(user.id, now).unwrap();
        let response = signed_assertion(
            &challenge.response,
            id,
            handle,
            0x05,
            registered_count + 1,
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
