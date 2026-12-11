use noko_pkg::trust_root::{OFFICIAL_MIN_SERIAL, OFFICIAL_REGISTRY_ID, official_trust};

#[test]
fn trust_root_is_reserved_and_fails_closed_until_owner_provisions_key() {
    let trust = official_trust();
    assert_eq!(trust.registry_id, OFFICIAL_REGISTRY_ID);
    assert_eq!(trust.min_serial, OFFICIAL_MIN_SERIAL);
    assert!(
        trust.keys.is_empty(),
        "owner provisioning requires updating this guard"
    );
}
