use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const NOTES_OPERATIONS: &[&str] = &[
    "accounts",
    "folders",
    "hydrate_metadata",
    "note_get",
    "body_search",
    "attachment_export",
    "create_folder",
    "replace_folder",
    "move_folder",
    "delete_folder",
    "create_note",
    "replace_note",
    "move_note",
    "delete_note",
    "add_attachment",
    "delete_attachment",
    "unknown",
];
const LITERALS: &[&str] = &[
    "",
    "simple",
    "quote \" & do shell script",
    "slash \\ newline\n",
    "\u{2028}\u{2029}",
    "\t\u{0008}\u{000c}",
];

fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "notesScript" => NOTES_OPERATIONS.iter().flat_map(|operation| LITERALS.iter().map(move |value| json!({"operation":operation,"a":value,"b":value,"c":value}))).collect(),
        "notesCreateNote" => LITERALS.iter().map(|value| json!({"folder":value,"name":value,"body":value})).collect(),
        "notesFolders" | "scriptLiteral" => LITERALS.iter().map(|value| json!({"value":value})).collect(),
        "clockEnabled" => vec![json!({"configured":false}), json!({"configured":true})],
        "helperCandidates" => vec![json!({})],
        "osaPreDispatch" => [-1712, -600, -609, -1, 0].into_iter().flat_map(|number| [false, true].into_iter().map(move |marker| json!({"launchTransient":false,"signaled":false,"marker":marker,"errorNumber":number.to_string()}))).collect(),
        "frameWriteScript" => ["", "a", "\" & do shell script", "\\\n\u{2028}\u{2029}"].into_iter().map(|script| json!({"script":script})).collect(),
        "permissionState" => [-1, 0, 1, 2, 3, 4, 5].into_iter().map(|code| json!({"code":code.to_string()})).collect(),
        "notifierVersionAccepted" => [false, true].into_iter().flat_map(|valid| [0, 1, 2].into_iter().map(move |version| json!({"jsonValid":valid,"version":version}))).collect(),
        "audioDirectoryPrivate" => vec![json!({"symlinkFixture":false}), json!({"symlinkFixture":true})],
        "listenerExistingBytes" => vec![json!({"events":0,"chunks":[]}), json!({"events":3,"chunks":[2,4]}),json!({"events":1_000_000,"chunks":[1_000_000]}),json!({"events":1_000_000_000_000_u64,"chunks":[1]})],
        _ => vec![],
    }
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "notesScript" => Some((proptest::sample::select(NOTES_OPERATIONS.to_vec()), ".{0,80}", ".{0,80}", ".{0,80}").prop_map(|(operation,a,b,c)| json!({"operation":operation,"a":a,"b":b,"c":c})).boxed()),
        "notesCreateNote" => Some((".{0,80}", ".{0,80}", ".{0,80}").prop_map(|(folder,name,body)| json!({"folder":folder,"name":name,"body":body})).boxed()),
        "notesFolders" | "scriptLiteral" => Some(".{0,80}".prop_map(|value| json!({"value":value})).boxed()),
        "clockEnabled" => Some(any::<bool>().prop_map(|configured| json!({"configured":configured})).boxed()),
        "helperCandidates" => Some(Just(json!({})).boxed()),
        "osaPreDispatch" => Some((any::<bool>(), any::<bool>(), any::<i64>()).prop_map(|(signaled,marker,number)| json!({"launchTransient":false,"signaled":signaled,"marker":marker,"errorNumber":number.to_string()})).boxed()),
        "frameWriteScript" => Some(".{0,80}".prop_map(|script| json!({"script":script})).boxed()),
        "permissionState" => Some(any::<i64>().prop_map(|code| json!({"code":code.to_string()})).boxed()),
        "notifierVersionAccepted" => Some((any::<bool>(),any::<u32>()).prop_map(|(valid,version)| json!({"jsonValid":valid,"version":version})).boxed()),
        "audioDirectoryPrivate" => Some(any::<bool>().prop_map(|linked| json!({"symlinkFixture":linked})).boxed()),
        "listenerExistingBytes" => Some((0u64..1000, proptest::collection::vec(0u64..1000, 0..8)).prop_map(|(events,chunks)| json!({"events":events,"chunks":chunks})).boxed()),
        _ => None,
    }
}
fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "audioDirectoryPrivate" | "clockEnabled" => Some(2),
        "helperCandidates" => Some(1),
        _ => None,
    }
}
fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Apple.Automation",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
