use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "workflowExitCode" => ["success", "policy", "invalid"].into_iter().map(|case| json!({"case":case})).collect(),
        "pluginModeBlocked" => [false,true].into_iter().flat_map(|plugin_mode| [false,true].into_iter().map(move |workflow| json!({"pluginMode":plugin_mode,"workflow":workflow}))).collect(),
        "operatorPolicyFixture" => vec![json!({"case":"fixed"})],
        "detectFormat" => [b"%PDF-1.7".as_slice(), b"{\\rtf1".as_slice(), b"PK\x03\x04".as_slice(), b"".as_slice()].into_iter().map(|bytes| json!({"content":bytes.iter().map(u8::to_string).collect::<Vec<_>>() })).collect(),
        "admitRequest" => [(false,false,false,false,vec![],0), (false,false,false,false,vec!["a","a","b"],1), (false,false,false,false,vec!["a","a","b"],2), (true,false,false,false,vec!["a"],1), (false,true,false,false,vec!["a"],1), (false,false,true,false,vec!["a"],1), (false,false,false,true,vec!["a"],1)].into_iter().map(|(cli,forbidden,env,version,paths,cap)| json!({"cliOverride":cli,"scopes":if forbidden { json!([[],[],[],["binaryPath"],[],[]]) } else { json!([[],[],[],[],[],[]]) },"envBlocked":env,"badVersion":version,"paths":paths,"maxDocuments":cap.to_string()})).chain((0..6).flat_map(|i| ["binaryPath","anydocBin","anydoc-bin","converter","converterPath","NOKO_ANYDOC_BIN"].into_iter().map(move |key| { let mut scopes = vec![Vec::<&str>::new(); 6]; scopes[i].push(key); json!({"cliOverride":false,"scopes":scopes,"envBlocked":false,"badVersion":false,"paths":["a"],"maxDocuments":"50"}) }))).chain([50,51].into_iter().flat_map(|cap| [cap,cap+1].into_iter().map(move |n| json!({"cliOverride":false,"scopes":[[],[],[],[],[],[]],"envBlocked":false,"badVersion":false,"paths":(0..n).map(|x| format!("p{x}")).collect::<Vec<_>>(),"maxDocuments":cap.to_string()})))).collect(),
        "workflowEnvelope" => vec![json!({"documents":[]}), json!({"documents":[{"ok":true,"markdown":"a"},{"ok":false,"markdown":"b"},{"ok":true,"markdown":"c"}]})],
        "validVersion" => [
            "",
            "1.2.3 (anydoc 1.2.3)\n",
            "1.2.3 (anydoc 1.2.4)",
            " (anydoc )",
            "1 2 (anydoc 1 2)",
        ]
        .into_iter()
        .map(|s| json!({"s":s}))
        .collect(),
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "workflowExitCode" => Some(prop::sample::select(vec!["success", "policy", "invalid"]).prop_map(|case| json!({"case":case})).boxed()),
        "pluginModeBlocked" => Some((any::<bool>(), any::<bool>()).prop_map(|(plugin_mode, workflow)| json!({"pluginMode":plugin_mode,"workflow":workflow})).boxed()),
        "operatorPolicyFixture" => Some(Just(json!({"case":"fixed"})).boxed()),
        "detectFormat" => Some(prop_oneof![Just(b"%PDF-1.7".to_vec()), Just(b"{\\rtf1".to_vec()), prop::collection::vec(any::<u8>(), 0..24)].prop_map(|bytes| json!({"content":bytes.iter().map(u8::to_string).collect::<Vec<_>>()})).boxed()),
        "admitRequest" => Some((any::<bool>(),any::<bool>(),any::<bool>(),any::<bool>(),prop::collection::vec("[a-z]{0,4}",0..8),0u8..8).prop_map(|(cli,forbidden,env,version,paths,cap)|json!({"cliOverride":cli,"scopes":if forbidden { json!([[],[],[],["binaryPath"],[],[]]) } else { json!([[],[],[],[],[],[]]) },"envBlocked":env,"badVersion":version,"paths":paths,"maxDocuments":cap.to_string()})).boxed()),
        "workflowEnvelope" => Some(prop::collection::vec((any::<bool>(), "[a-z ]{0,20}"),0..8).prop_map(|docs|json!({"documents":docs.into_iter().map(|(ok,markdown)|json!({"ok":ok,"markdown":markdown})).collect::<Vec<_>>()})).boxed()),
        "validVersion" => Some(
            prop_oneof![
                "[A-Za-z0-9. ()]{0,40}",
                "[0-9.]{1,12}".prop_map(|s| format!("{s} (anydoc {s})"))
            ]
            .prop_map(|s| json!({"s":s}))
            .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    match f {
        "workflowExitCode" => Some(3),
        "pluginModeBlocked" => Some(4),
        "operatorPolicyFixture" => Some(1),
        _ => None,
    }
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(f).map(|_| boundaries(f))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Storage.Anydoc",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
