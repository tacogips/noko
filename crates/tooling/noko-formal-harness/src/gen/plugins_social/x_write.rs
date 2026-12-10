//! Boundary inputs for X write admission.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "admitMutation" => [false, true].into_iter().flat_map(|supported| [false, true].into_iter().map(move |decoded| json!({"supported":supported,"decoded":decoded}))).collect(),
        "readerOptions" => [false, true].into_iter().flat_map(|contains_write| [false, true].into_iter().map(move |valid| json!({"containsWriteOption":contains_write,"optionsValid":valid}))).collect(),
        "attachmentFixture" => ["regular", "relative", "symlink", "fifo", "device", "oversize"].into_iter().map(|scenario|json!({"scenario":scenario})).collect(),
        "readBounded" => [(0,0,0),(4,4,4),(4,5,4),(5,4,4),(0,1,0)].into_iter()
            .map(|(advertised,size,limit)| json!({"advertised":advertised.to_string(),"size":size.to_string(),"limit":limit.to_string()})).collect(),
        "validId" => ["", "1", "12345678901234567890", "1a", "１２", "-1"].into_iter().map(|value|json!({"value":value})).collect(),
        "listSupports" | "articleSupports" | "dmSupports" | "openapiSupports" => ["", "createList", "publishArticle", "deleteDirectMessage", "hideReply", "unknown"].into_iter().map(|field|json!({"field":field})).collect(),
        "listSelection" | "articleSelection" | "dmSelection" => ["createList","deleteList","publishArticle","deleteDirectMessage","unknown"].into_iter().flat_map(|field| ["id","name","postId","deleted","text","unknown"].into_iter().map(move |selection|json!({"field":field,"selection":selection}))).collect(),
        "openapiSelection" => ["ok","payload","id", ""].into_iter().map(|selection|json!({"selection":selection})).collect(),
        _ => vec![],
    }
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "admitMutation" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "readerOptions" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "attachmentFixture" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "readBounded" => Some((0u64..1000, 0u64..1000, 0u64..1000)
            .prop_map(|(advertised, size, limit)| json!({"advertised":advertised.to_string(),"size":size.to_string(),"limit":limit.to_string()})).boxed()),
        "validId" => Some("[0-9a-z-]{0,30}".prop_map(|value| json!({"value":value})).boxed()),
        "listSupports" | "articleSupports" | "dmSupports" | "openapiSupports" => Some(
            "[a-zA-Z]{0,30}".prop_map(|field| json!({"field":field})).boxed()),
        "listSelection" | "articleSelection" | "dmSelection" => Some(
            (prop_oneof![Just("createList".to_owned()), Just("deleteDirectMessage".to_owned()), "[a-zA-Z]{0,20}"],
             "[a-zA-Z]{0,20}").prop_map(|(field, selection)| json!({"field":field,"selection":selection})).boxed()),
        "openapiSelection" => Some("[a-zA-Z]{0,30}".prop_map(|selection| json!({"selection":selection})).boxed()),
        _ => None,
    }
}
fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|domain| domain.len())
}
fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    matches!(
        function,
        "attachmentFixture" | "readerOptions" | "admitMutation"
    )
    .then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.XWrite",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
