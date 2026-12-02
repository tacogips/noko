#![cfg(unix)]
use noko_server::passkeys::PasskeyService;

#[test]
fn passkey_users_lists_enabled_and_revoked() {
    let home = tempfile::tempdir().unwrap();
    let service = PasskeyService::new(
        &home.path().canonicalize().unwrap(),
        "https://noko.fixture.test",
    )
    .unwrap();
    let z = service.provision_user("Zoe").unwrap();
    let a = service.provision_user("Alice").unwrap();
    service.revoke_user(z.id).unwrap();
    let mut revoked = z;
    revoked.enabled = false;
    assert!(a.enabled);
    assert_eq!(service.users().unwrap(), vec![a, revoked.clone()]);
    assert_eq!(service.user_by_name("Zoe").unwrap(), Some(revoked));
}

#[test]
fn passkey_user_by_name_unknown_is_none() {
    let home = tempfile::tempdir().unwrap();
    let service = PasskeyService::new(
        &home.path().canonicalize().unwrap(),
        "https://noko.fixture.test",
    )
    .unwrap();
    assert_eq!(service.user_by_name("absent").unwrap(), None);
}
