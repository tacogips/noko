//! Inputs for the GatewayKit GraphQL resource budgets.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const LIMITS: &[&str] = &[
    "limitDocumentBytes",
    "limitTokens",
    "limitDepth",
    "limitSelections",
    "limitRootFields",
    "limitContainerEntries",
    "limitInputValueNodes",
    "limitResolverResultNodes",
    "limitConcurrentQueryResolvers",
];
const KINDS: &[&str] = &[
    "documentBytes",
    "tokens",
    "depth",
    "selections",
    "rootFields",
    "containerEntries",
    "inputValueNodes",
    "resolverResultNodes",
];
fn document(n: usize) -> Value {
    json!({"doc":{"isMutation":false,"bytes":n.to_string(),"tokensWithComments":"0","depth":"0","selections":"0","rootFields":[{"name":"field"}],"maxContainerEntries":"0","astInputValues":[],"suppliedVarValues":[]}})
}
fn null() -> Value {
    json!({"kind":"null","fields":{}})
}
fn array(xs: Vec<Value>) -> Value {
    json!({"kind":"arr","fields":{"xs":xs}})
}
fn result_nodes(last_width: usize) -> Value {
    let mut children = vec![array(vec![null(); 999]); 9];
    children.push(array(vec![null(); last_width]));
    array(children)
}
fn object(width: usize) -> Value {
    json!({"kind":"obj","fields":{"fields":(0..width).map(|i| json!({"name":format!("f{i}"),"value":(null())})).collect::<Vec<_>>()}})
}
fn deep(n: usize) -> Value {
    (0..n).fold(null(), |value, _| array(vec![value]))
}

fn document_nodes(n: usize) -> Value {
    let mut value = document(7);
    // One outer array plus arrays of at most 999 nulls.
    let mut remaining = n.saturating_sub(1);
    let mut children = Vec::new();
    while remaining > 0 {
        let width = remaining.saturating_sub(1).min(999);
        children.push(array(vec![null(); width]));
        remaining -= width + 1;
    }
    value["doc"]["suppliedVarValues"] = json!([array(children)]);
    value
}
fn ast_value() -> BoxedStrategy<Value> {
    prop_oneof![Just(json!({"kind":"scalar","fields":{}})), Just(json!({"kind":"variable","fields":{}}))]
        .prop_recursive(4, 64, 6, |inner| prop_oneof![
            prop::collection::vec(inner.clone(), 0..5).prop_map(|xs| json!({"kind":"list","fields":{"xs":xs}})),
            prop::collection::vec(inner, 0..5).prop_map(|xs| json!({"kind":"object","fields":{"fields":xs.into_iter().enumerate().map(|(i,value)| json!({"name":format!("f{i}"),"value":value})).collect::<Vec<_>>()}}))
        ]).boxed()
}

fn result_value() -> BoxedStrategy<Value> {
    prop_oneof![
        Just(null()),
        any::<bool>().prop_map(|value| json!({"kind":"bool","fields":{"value":value}})),
        ".{0,24}".prop_map(|value| json!({"kind":"str","fields":{"value":value}})),
    ]
    .prop_recursive(4, 64, 6, |inner| prop_oneof![
        prop::collection::vec(inner.clone(), 0..5).prop_map(array),
        prop::collection::vec(inner, 0..5).prop_map(|xs| json!({"kind":"obj","fields":{"fields":xs.into_iter().enumerate().map(|(i,value)| json!({"name":format!("f{i}"),"value":value})).collect::<Vec<_>>()}})),
    ]).boxed()
}

pub fn boundaries(function: &str) -> Vec<Value> {
    if LIMITS.contains(&function) {
        return vec![json!({})];
    }
    match function {
        "inputNodes" => vec![document(7), document_nodes(1)],
        "checkMaterializedDefaultsBudget" => [(0,0),(9999,1),(10000,1)].into_iter().map(|(n,d)| json!({"n":n.to_string(),"defaults":d.to_string()})).collect(),
        "activeQueryResolvers" => (1..=64).map(|n| json!({"n":n.to_string()})).collect(),
        "runtimeExitCode" | "resultData" => ["invalid", "denied", "fieldErrors", "clean"]
            .iter()
            .map(|kind| json!({"x":{"kind":kind,"fields":{}}}))
            .collect(),
        "ResourceLimitKind.maxValue" => KINDS
            .iter()
            .map(|kind| json!({"x":{"kind":kind,"fields":{}}}))
            .collect(),
        "checkDocumentBudget" => [7, 262143, 262144, 262145]
            .into_iter()
            .map(document)
            .chain([9999, 10000, 10001].into_iter().map(document_nodes))
            .collect(),
        "classifyEnvelope" => [true, false].into_iter().flat_map(|ok| ["first", "second"].into_iter().map(move |raw| json!({"o":{"raw":raw,"exitCode":"1","data":null,"requestId":null,"isObject":true,"validJson":true,"ok":ok,"invalidOk":false,"hasError":false,"errorIsObject":false,"hasData":false,"errorsPresent":false,"errorsValidArray":false,"parsedErrors":[]}}))).collect(),
        "checkResultBudget" => vec![
            json!({"value":(null())}),
            json!({"value":{"kind":"bool","fields":{"value":true}}}),
            json!({"value":{"kind":"str","fields":{"value":"text"}}}),
            json!({"value":{"kind":"obj","fields":{"fields":[{"name":"key","value":(null())}]}}}),
            json!({"value":result_nodes(998)}),
            json!({"value":result_nodes(999)}),
            json!({"value":(deep(31))}),
            json!({"value":(deep(32))}),
            json!({"value":(array(vec![null(); 1000]))}),
            json!({"value":(array(vec![null(); 1001]))}),
            json!({"value":object(1000)}),
            json!({"value":object(1001)}),
        ],
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if LIMITS.contains(&function) {
        return Some(Just(json!({})).boxed());
    }
    match function {
        "inputNodes" => Some((prop::collection::vec(ast_value(), 0..5), prop::collection::vec(result_value(), 0..5)).prop_map(|(ast, vars)| { let mut d = document(7); d["doc"]["astInputValues"] = json!(ast); d["doc"]["suppliedVarValues"] = json!(vars); d }).boxed()),
        "checkMaterializedDefaultsBudget" => Some((0u64..=10000, 0u64..=100).prop_map(|(n,d)| json!({"n":n.to_string(),"defaults":d.to_string()})).boxed()),
        "activeQueryResolvers" => Some((1usize..=64).prop_map(|n| json!({"n":n.to_string()})).boxed()),
        "runtimeExitCode" | "resultData" => Some(proptest::sample::select(vec!["invalid", "denied", "fieldErrors", "clean"]).prop_map(|kind| json!({"x":{"kind":kind,"fields":{}}})).boxed()),
        "ResourceLimitKind.maxValue" => Some(proptest::sample::select(KINDS.to_vec()).prop_map(|kind| json!({"x":{"kind":kind,"fields":{}}})).boxed()),
        "orderedResults" => Some((any::<usize>(), 1usize..12).prop_map(|(seed, count)| { let mut roots = (0..count).map(|i| format!("f{seed}{}", "x".repeat(i))).collect::<Vec<_>>(); roots.rotate_left(seed % count); if seed % 2 == 0 { roots.reverse(); } json!({"roots":roots}) }).boxed()),
        "classifyEnvelope" => Some(any::<u32>().prop_map(|n| json!({"o":{"raw":format!("bad{n}"),"exitCode":"1","data":null,"requestId":null,"isObject":false,"validJson":false,"ok":null,"invalidOk":false,"hasError":false,"errorIsObject":false,"hasData":false,"errorsPresent":false,"errorsValidArray":false,"parsedErrors":[]}})).boxed()),
        "checkDocumentBudget" => Some(prop_oneof![(7usize..262146).prop_map(document), (1usize..11000).prop_map(document_nodes)].boxed()),
        "checkDiagnostics" => Some((0u16..1000, 0u32..200000).prop_map(|(status, code)| json!({"d":{"httpStatus":status.to_string(),"providerErrorCode":code.to_string()}})).boxed()),
        "validateMutation" => Some((any::<u32>(), any::<bool>(), 1usize..5).prop_map(|(seed, mutation, count)| json!({"doc":{"isMutation":mutation,"bytes":"0","tokensWithComments":"0","depth":"0","selections":"0","rootFields":(0..count).map(|i| json!({"name":format!("f{seed}_{i}")})).collect::<Vec<_>>(),"maxContainerEntries":"0","astInputValues":[],"suppliedVarValues":[]}})).boxed()),
        "astNodeCount" => Some(ast_value().prop_map(|v| json!({"v":v})).boxed()),
        "astListCount" => Some(prop::collection::vec(ast_value(), 0..8).prop_map(|xs| json!({"xs":xs})).boxed()),
        "astFieldsCount" => Some(prop::collection::vec(ast_value(), 0..8).prop_map(|xs| json!({"fields":xs.into_iter().enumerate().map(|(i,value)| json!({"name":format!("f{i}"),"value":value})).collect::<Vec<_>>() })).boxed()),
        "checkResultBudget" => Some(prop_oneof![result_value(), (0usize..36, 0usize..100).prop_map(|(depth, width)| array(vec![deep(depth);width]))].prop_map(|value| json!({"value":value})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    if LIMITS.contains(&function) {
        Some(1)
    } else if function == "activeQueryResolvers" {
        Some(64)
    } else if ["runtimeExitCode", "resultData"].contains(&function) {
        Some(4)
    } else if function == "ResourceLimitKind.maxValue" {
        Some(KINDS.len())
    } else {
        None
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Protocol.GatewayKitGqlBudget",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
