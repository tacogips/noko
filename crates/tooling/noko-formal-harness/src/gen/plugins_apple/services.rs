use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const ERROR_CODES: &[&str] = &[
    "INVALID_ARGUMENT",
    "INVALID_CONFIG",
    "CONFIG_NOT_FOUND",
    "PERMISSION_DENIED",
    "FULL_DISK_ACCESS_REQUIRED",
    "MAIL_STORE_NOT_FOUND",
    "APP_UNAVAILABLE",
    "APPLE_EVENT_TIMEOUT",
    "TIMEOUT",
    "NOT_FOUND",
    "CONFLICT",
    "AMBIGUOUS_TARGET",
    "DOMAIN_DISABLED",
    "WRITE_DISABLED_IN_READER",
    "PLATFORM_UNAVAILABLE",
    "EXCLUDED_BY_D16",
    "UNSUPPORTED_OPERATION",
    "GRAPHQL_SYNTAX_ERROR",
    "GRAPHQL_VALIDATION_ERROR",
    "INVALID_DOWNLOAD_KEY",
    "FILE_TOO_LARGE",
    "STORAGE_ERROR",
    "HELPER_UNAVAILABLE",
    "AUDIO_DEVICE_UNAVAILABLE",
    "WRITE_OUTCOME_UNKNOWN",
    "NATIVE_FAILURE",
    "INTERNAL_ERROR",
];

fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "mutationArgumentsValid" => [false, true].into_iter().flat_map(|is_input| [false, true].into_iter().flat_map(move |input_ok| [false, true].into_iter().map(move |number_ok| json!({"requiresInput":is_input,"inputIsObject":input_ok,"requiresNumber":!is_input,"numberIsString":number_ok})))).collect(),
        "calendarCursorAccepted" => vec![json!({"expectedScope":"a","cursorScope":"a","expectedCursor":"x","actualCursor":"x"}),json!({"expectedScope":"a","cursorScope":"b","expectedCursor":"x","actualCursor":"x"}),json!({"expectedScope":"a","cursorScope":"a","expectedCursor":"x","actualCursor":"forged"})],
        "calendarPage" => vec![json!({"first":0,"maxItems":64,"count":4,"offset":0,"sameScope":true}), json!({"first":2,"maxItems":3,"count":4,"offset":0,"sameScope":true}), json!({"first":2,"maxItems":3,"count":4,"offset":2,"sameScope":true}), json!({"first":64,"maxItems":64,"count":64,"offset":0,"sameScope":true}), json!({"first":1,"maxItems":2,"count":4,"offset":0,"sameScope":false}), json!({"first":2,"maxItems":2,"count":4,"offset":4,"sameScope":true})],
        "validateTelUri" => ["tel:+12*#", "tel:1%0A", "tel:1;phone-context=x", "javascript:1", "tel:", "tel:123"].into_iter().map(|uri| json!({"uri":uri})).collect(),
        "matchAxButton" => ["AXButton", "AXText"].into_iter().flat_map(|role| ["Call", "発信", "Answer", "Mute", "Hold", "Resume", "other"].into_iter().flat_map(move |title| ["place", "answer", "decline", "end", "mute", "unmute", "hold", "resume"].into_iter().map(move |action| json!({"role":role,"title":title,"action":action})))).collect(),
        "encodeWithSecret" => vec![json!({"secret":"ab","value":"ab"}), json!({"secret":"REDA","value":"REDA"}), json!({"secret":"TED]a","value":"TED]aa"}), json!({"secret":"abcd","value":"abcd"}), json!({"secret":"abcd","value":"abcdabcd"}), json!({"secret":"token","value":"before token after"})],
        "redactionSafe" => vec![json!({"secret":"ab","value":"ab"}), json!({"secret":"REDA","value":"REDA"}), json!({"secret":"TED]a","value":"TED]aa"}), json!({"secret":"abcd","value":"before abcd after"})],
        "readPage" => vec![json!({"first":0,"maxItems":64,"count":4,"offset":0,"sameScope":true}), json!({"first":2,"maxItems":3,"count":4,"offset":0,"sameScope":true}), json!({"first":64,"maxItems":64,"count":64,"offset":64,"sameScope":true}), json!({"first":1,"maxItems":2,"count":4,"offset":0,"sameScope":false})],
        "planSearchWindows" => vec![json!({"start":0,"finish":0,"width":1}), json!({"start":0,"finish":64,"width":1}), json!({"start":2,"finish":1,"width":1}), json!({"start":0,"finish":64,"width":0}), json!({"start":0,"finish":64,"width":30})],
        "resolveAudioDevice" => vec![json!({"names":["speaker", "Speaker"],"preferred":"Speaker"}), json!({"names":[],"preferred":"missing"}), json!({"names":["speaker"],"preferred":"SPEAKER"})],
        "phonePreDispatchOutcome" => ["PERMISSION_DENIED", "INVALID_ARGUMENT", "NOT_FOUND"].into_iter().map(|code| json!({"code":code})).collect(),
        "validPhoneNumber" | "buildTelUri" => ["", "+12*#", "+", "*", "#", "tel:123%0A", "tel:123;phone-context=x", "javascript:1", "1+2", "１"].into_iter().map(|number| json!({"number":number})).collect(),
        "errorExitCode" | "shouldRetryReadback" => ERROR_CODES.iter().map(|code| json!({"code":code})).collect(),
        "placeCallHasNumber" => vec![json!({"valueIsString":false}), json!({"valueIsString":true})],
        "selectOccurrence" => (0..=3).flat_map(|count| [false, true].into_iter().flat_map(move |series| [false, true].into_iter().map(move |date| json!({"matchingCount":count,"seriesTarget":series,"hasDate":date})))).collect(),
        "readLimit" | "pageLimit" => vec![json!({"first":0,"maxItems":0}),json!({"first":0,"maxItems":64}),json!({"first":64,"maxItems":64}),json!({"first":64,"maxItems":1})],
        "readCursorAccepted" => vec![json!({"expectedScope":"a","cursorScope":"b","offset":0,"itemCount":0}),json!({"expectedScope":"a","cursorScope":"a","offset":1,"itemCount":0}),json!({"expectedScope":"calendar:work","cursorScope":"calendar:other","offset":0,"itemCount":64}),json!({"expectedScope":"a","cursorScope":"forged.cursor.payload","offset":64,"itemCount":1})],

        _ => vec![],
    }
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "mutationArgumentsValid" => Some((any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(is_input, input_ok, number_ok)| json!({"requiresInput":is_input,"inputIsObject":input_ok,"requiresNumber":!is_input,"numberIsString":number_ok})).boxed()),
        "calendarCursorAccepted" => Some(("[a-z]{0,6}", "[a-z]{0,6}", any::<bool>(), any::<bool>()).prop_map(|(scope, other, same_scope, same_cursor)| json!({"expectedScope":scope,"cursorScope":if same_scope {&scope} else {&other},"expectedCursor":"x","actualCursor":if same_cursor {"x"} else {"changed"}})).boxed()),
        "calendarPage" => Some((0_u8..=64, 0_u8..=64, 0_u8..=64, 0_u8..=64, any::<bool>()).prop_map(|(first, maximum, count, offset, same)| json!({"first":first,"maxItems":maximum,"count":count,"offset":offset,"sameScope":same})).boxed()),
        "validateTelUri" => Some("[a-z0-9+*#%;:]{0,24}".prop_map(|uri| json!({"uri":uri})).boxed()),
        "matchAxButton" => Some((proptest::sample::select(vec!["AXButton", "AXText"]), proptest::sample::select(vec!["Call", "発信", "Answer", "Mute", "Hold", "Resume", "other"]), proptest::sample::select(vec!["place", "answer", "decline", "end", "mute", "unmute", "hold", "resume"])).prop_map(|(role, title, action)| json!({"role":role,"title":title,"action":action})).boxed()),
        "encodeWithSecret" => Some(("[a-zA-Z0-9]{0,12}", "[a-zA-Z0-9 ]{0,32}").prop_map(|(secret, value)| json!({"secret":secret,"value":value})).boxed()),
        "redactionSafe" => Some(("[a-zA-Z0-9]{1,12}", "[a-zA-Z0-9 ]{0,32}").prop_map(|(secret, value)| json!({"secret":secret,"value":value})).boxed()),
        "readPage" => Some((0_u8..=64, 0_u8..=64, 0_u8..=64, 0_u8..=64, any::<bool>()).prop_map(|(first, maximum, count, offset, same)| json!({"first":first,"maxItems":maximum,"count":count,"offset":offset,"sameScope":same})).boxed()),
        "planSearchWindows" => Some((0_u8..=64, 0_u8..=64, 0_u8..=64).prop_map(|(start, finish, width)| json!({"start":start,"finish":finish,"width":width})).boxed()),
        "resolveAudioDevice" => Some((proptest::collection::vec("[a-zA-Z]{0,10}", 0..8), "[a-zA-Z]{0,10}").prop_map(|(names, preferred)| json!({"names":names,"preferred":preferred})).boxed()),
        "phonePreDispatchOutcome" => Some(proptest::sample::select(vec!["PERMISSION_DENIED", "INVALID_ARGUMENT", "NOT_FOUND"]).prop_map(|code| json!({"code":code})).boxed()),
        "validPhoneNumber" | "buildTelUri" => Some("[0-9+*#;a-z%]{0,32}".prop_map(|number| json!({"number":number})).boxed()),
        "errorExitCode" | "shouldRetryReadback" => Some(proptest::sample::select(ERROR_CODES.to_vec()).prop_map(|code| json!({"code":code})).boxed()),
        "placeCallHasNumber" => Some(any::<bool>().prop_map(|value| json!({"valueIsString":value})).boxed()),
        "selectOccurrence" => Some((0_u8..=64, any::<bool>(), any::<bool>()).prop_map(|(count, series, date)| json!({"matchingCount":count,"seriesTarget":series,"hasDate":date})).boxed()),
        "readLimit" | "pageLimit" => Some((0_u8..=64, 0_u8..=64).prop_map(|(first, maximum)| json!({"first":first,"maxItems":maximum})).boxed()),
        "readCursorAccepted" => Some(("[a-z]{0,6}", "[a-z]{0,6}", 0_u8..=32, 0_u8..=32, any::<bool>()).prop_map(|(scope, other, offset, count, same)| json!({"expectedScope":scope,"cursorScope":if same {&scope} else {&other},"offset":offset,"itemCount":count})).boxed()),

        _ => None,
    }
}
fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "matchAxButton" => Some(112),
        "mutationArgumentsValid" => Some(8),
        "phonePreDispatchOutcome" => Some(3),
        "placeCallHasNumber" => Some(2),
        "errorExitCode" | "shouldRetryReadback" => Some(ERROR_CODES.len()),
        _ => None,
    }
}
fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Apple.Services",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
