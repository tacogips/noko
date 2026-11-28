use noko_acp::{
    patch::{Patch, apply_metadata},
    server::select_version,
    wire::{Dialect, LineBuffer, RequestId, WireMessage, encode_message, parse_message},
};
use proptest::prelude::*;
use serde_json::{Map, Value, json};

proptest! {
    #[test]
    fn ids_are_type_distinct(n in any::<i64>(), s in ".*") {
        prop_assert_ne!(RequestId::Int(n), RequestId::Str(s));
    }

    #[test]
    fn selection_is_highest_compatible(hosted in prop::collection::vec(any::<u16>(), 0..80), requested in any::<u16>()) {
        let selected = select_version(&hosted, requested);
        prop_assert_eq!(selected, hosted.iter().copied().filter(|v| *v <= requested).max());
    }

    #[test]
    fn chunks_match_single_input(bytes in prop::collection::vec(any::<u8>(), 0..256), chunk in 1usize..40) {
        let mut single = LineBuffer::new(256);
        let mut expected = single.feed(&bytes).unwrap();
        expected.extend(single.flush().unwrap());
        let mut split = LineBuffer::new(256);
        let mut actual = Vec::new();
        for part in bytes.chunks(chunk) { actual.extend(split.feed(part).unwrap()); }
        actual.extend(split.flush().unwrap());
        prop_assert!(actual.iter().all(|frame| !frame.is_empty() && !frame.contains(&b'\n') && frame.len() <= 256));
        prop_assert_eq!(actual, expected);
    }

    #[test]
    fn metadata_patch_laws(value in any::<i64>()) {
        let mut current = Map::new();
        current.insert("keep".into(), json!(value));
        current.insert("remove".into(), json!(1));
        let before = current.clone();
        apply_metadata(&mut current, Patch::Unchanged);
        prop_assert_eq!(&current, &before);
        apply_metadata(&mut current, Patch::Set(json!({"remove": null})));
        prop_assert_eq!(current.get("keep"), Some(&json!(value)));
        prop_assert!(!current.contains_key("remove"));
        apply_metadata(&mut current, Patch::Clear);
        prop_assert!(current.is_empty());
    }

    #[test]
    fn request_round_trips(id in any::<i64>(), method in "[a-z]{1,20}", value in any::<i64>(), acp in any::<bool>()) {
        let dialect = if acp { Dialect::acp() } else { Dialect::codex_app_server() };
        let message = WireMessage::Request { id: RequestId::Int(id), method, params: json!({"value": value}) };
        let encoded = encode_message(dialect, &message).unwrap();
        prop_assert_eq!(parse_message(dialect, &encoded), message);
        prop_assert!(!encoded.contains(&b'\n'));
        let _: Value = serde_json::from_slice(&encoded).unwrap();
    }
}
