//! Conformance tests for the bounded embedding-runtime user memory exchange.

use noko_plugin_x_core::{
    env::EnvMap,
    error::XErrorCode,
    memory::{UserMemory, UserMetadata},
};
use serde_json::json;

const JSON: &str = "X_GW_USER_MEMORY_JSON";
const PARTS: &str = "X_GW_USER_MEMORY_PARTS";

#[test]
fn multipart_matches_single_json_and_takes_precedence() {
    assert!(UserMemory::from_env(&EnvMap::new()).unwrap().is_none());
    let fixture =
        r#"[{"id":"123","username":"kite_a","name":"凧"},{"id":"321","username":"kite_b"}]"#;
    let direct = UserMemory::from_env(&EnvMap::from([(JSON.to_owned(), fixture.to_owned())]))
        .unwrap()
        .unwrap();
    let split = fixture.find('凧').unwrap();
    let parts = EnvMap::from([
        (PARTS.to_owned(), "2".to_owned()),
        (JSON.to_owned(), "ignored stale value".to_owned()),
        (format!("{JSON}_0"), fixture[..split].to_owned()),
        (format!("{JSON}_1"), fixture[split..].to_owned()),
    ]);
    let multipart = UserMemory::from_env(&parts).unwrap().unwrap();
    assert!(multipart.entries().eq(direct.entries()));
    let user = multipart.get("123").unwrap();
    assert_eq!(
        (user.id(), user.username(), user.name()),
        ("123", "kite_a", Some("凧"))
    );
    assert_eq!(multipart.get("321").unwrap().name(), None);
    assert_eq!(multipart.delta().count(), 0);
}

#[test]
fn validates_part_count_per_part_and_assembled_byte_limits() {
    for bad_count in ["0", "101", "one", " 1", ""] {
        let env = EnvMap::from([(PARTS.to_owned(), bad_count.to_owned())]);
        assert_eq!(
            UserMemory::from_env(&env).unwrap_err().message,
            "Invalid X user memory transport parts."
        );
    }
    for part in [None, Some(" ".repeat(80_001))] {
        let mut env = EnvMap::from([(PARTS.to_owned(), "1".to_owned())]);
        if let Some(part) = part {
            env.insert(format!("{JSON}_0"), part);
        }
        assert_eq!(
            UserMemory::from_env(&env).unwrap_err().message,
            "Missing or oversized X user memory transport part."
        );
    }

    let mut env = EnvMap::from([(PARTS.to_owned(), "100".to_owned())]);
    for idx in 0..100 {
        env.insert(format!("{JSON}_{idx}"), String::new());
    }
    env.insert(format!("{JSON}_0"), format!("[]{}", " ".repeat(79_998)));
    assert_eq!(
        UserMemory::from_env(&env).unwrap().unwrap().entries().len(),
        0
    );

    let mut env = EnvMap::from([(PARTS.to_owned(), "11".to_owned())]);
    for idx in 0..10 {
        env.insert(format!("{JSON}_{idx}"), " ".repeat(80_000));
    }
    env.insert(format!("{JSON}_10"), "[]".to_owned());
    assert!(UserMemory::from_env(&env).is_err());

    let at_limit = format!("[]{}", " ".repeat(799_998));
    assert!(UserMemory::from_json(&at_limit).is_ok());
    assert!(UserMemory::from_json(&(at_limit + " ")).is_err());
}

#[test]
fn rejects_ambiguous_or_unsafe_metadata_without_echoing_input() {
    for invalid in [
        r#"{"id":"123","username":"kite"}"#,
        r#"[["123","kite"]]"#,
        r#"[null]"#,
        r#"[{"id":"123","username":"kite","name":null}]"#,
        r#"[{"id":"123","username":"kite","invented-separate-credential-field":"fixture-secret"}]"#,
        r#"[{"id":"123","username":"kite","username":"other"}]"#,
        r#"[{"id":123,"username":"kite"}]"#,
        r#"[{"id":"123","username":"kite","name":1}]"#,
        r#"[{"id":"123","name":"missing username"}]"#,
        r#"[{"id":"12
","username":"kite"}]"#,
        r#"[{"id":"１２","username":"kite"}]"#,
        r#"[{"id":"123","username":"kite-name"}]"#,
        r#"[{"id":"123","username":"凧"}]"#,
        r#"[{"id":"123","username":"1234567890123456"}]"#,
        r#"[{"id":"123456789012345678901234567890123","username":"kite"}]"#,
    ] {
        let error = UserMemory::from_json(invalid).unwrap_err();
        assert_eq!(error.code, XErrorCode::ValidationError);
        let rendered = format!("{error:?} {error}");
        assert!(!rendered.contains("fixture-secret"));
        assert!(!rendered.contains("invented-separate-credential-field"));
    }

    let max = json!([{"id":"1".repeat(32),"username":"x_".repeat(7) + "x","name":"é".repeat(256)}]);
    assert!(UserMemory::from_json(&max.to_string()).is_ok());
    let too_long = json!([{"id":"123","username":"kite","name":"é".repeat(257)}]);
    assert!(UserMemory::from_json(&too_long.to_string()).is_err());
}

#[test]
fn validates_row_count_before_deduplication_and_keeps_the_last_row() {
    let mut rows = vec![json!({"id":"123","username":"first"}); 9_999];
    rows.push(json!({"id":"123","username":"last","name":""}));
    let memory = UserMemory::from_json(&json!(rows).to_string()).unwrap();
    assert_eq!(memory.entries().len(), 1);
    assert_eq!(memory.get("123").unwrap().username(), "last");
    assert_eq!(memory.get("123").unwrap().name(), Some(""));
    rows.push(json!({"id":"123","username":"overflow"}));
    assert!(UserMemory::from_json(&json!(rows).to_string()).is_err());
}

#[test]
fn queries_unknown_ids_and_emits_only_valid_new_metadata() {
    let mut memory = UserMemory::from_json(r#"[{"id":"123","username":"already"}]"#).unwrap();
    assert_eq!(
        memory.unknown_ids(["999", "200", "123", "999"]).unwrap(),
        ["200", "999"]
    );
    assert!(memory.unknown_ids(["123", "invalid"]).is_err());
    assert!(memory.remember(UserMetadata::new("999".into(), "last".into(), None).unwrap()));
    assert!(memory.remember(
        UserMetadata::new("200".into(), "new_2".into(), Some("Invented".into())).unwrap()
    ));
    assert!(!memory.remember(UserMetadata::new("123".into(), "replacement".into(), None).unwrap()));
    assert_eq!(
        serde_json::to_value(memory.delta().collect::<Vec<_>>()).unwrap(),
        json!([
            {"id":"200","username":"new_2","name":"Invented"},
            {"id":"999","username":"last"}
        ])
    );
    assert!(
        memory
            .unknown_ids(["999", "200", "123"])
            .unwrap()
            .is_empty()
    );
    assert!(!format!("{memory:?} {:?}", memory.get("200")).contains("Invented"));
}

#[test]
fn exact_serialized_budget_caps_even_expensive_names() {
    let mut memory = UserMemory::from_json("[]").unwrap();
    assert_eq!(memory.lookup_capacity(), 1_041);
    let escaped_name = "\0".repeat(512);
    let accepted = (1..1_000)
        .take_while(|id| {
            memory.remember(
                UserMetadata::new(id.to_string(), "kite".into(), Some(escaped_name.clone()))
                    .unwrap(),
            )
        })
        .count();
    assert!((200..300).contains(&accepted));
    assert_eq!(memory.entries().len(), accepted);
    assert_eq!(memory.delta().count(), accepted);
    let json = serde_json::to_string(&memory.entries().collect::<Vec<_>>()).unwrap();
    assert!(json.len() <= 800_000);
    assert!(UserMemory::from_json(&json).is_ok());
}
