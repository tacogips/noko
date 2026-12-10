//! Generator definitions for Services.PluginSystem.
use proptest::prelude::*;
use serde_json::json;

fn command_package(n: u16, state: u8, flag: bool) -> serde_json::Value {
    let id = format!("example-{n}");
    let state = match state {
        0 => json!({"kind":"available","fields":{"autoInstallSuppressed":flag}}),
        1 => json!({"kind":"installed","fields":{"enabled":flag,"generation":n.to_string()}}),
        _ => json!({"kind":"linked","fields":{"enabled":flag}}),
    };
    let command = json!({"name":"inspect","pinnedExecutable":"run","declaredHostScopes":[],"fixedArgs":[],"timeoutSeconds":"120"});
    let manifest = json!({"id":id,"actions":[],"commands":[command],"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[],"minNokoVersion":{"major":"1","minor":"0","patch":"0"}});
    json!({"id":id,"scope":{"kind":"user","fields":{}},"release":{"origin":{"kind":"defaultCatalog","fields":{}},"pluginId":id,"version":{"major":"1","minor":"0","patch":n.to_string()},"target":{"kind":"linuxX64","fields":{}},"sha256":"abc"},"state":state,"manifest":manifest})
}

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    match function {
        "isPackageActiveForExec" => (0..3).flat_map(|state| [false, true].map(move |flag| json!({"pkg":command_package(0,state,flag)}))).collect(),
        "packageCommandMatches" => (0..3).flat_map(|state| [false, true].into_iter().flat_map(move |flag| ["inspect", "other"].map(move |name| json!({"pkg":command_package(0,state,flag),"cmdName":name})))).collect(),
        "resolveExecTarget" => vec![
            json!({"catalog":[],"cmdName":"inspect"}),
            json!({"catalog":[command_package(1,0,false),command_package(2,0,false)],"cmdName":"inspect"}),
            json!({"catalog":[command_package(1,1,true),command_package(2,0,false)],"cmdName":"inspect"}),
            json!({"catalog":[command_package(1,1,true),command_package(1,0,false)],"cmdName":"inspect"}),
            json!({"catalog":[command_package(1,1,false)],"cmdName":"inspect"}),
            json!({"catalog":[command_package(1,2,false)],"cmdName":"inspect"}),
            json!({"catalog":[command_package(1,1,true)],"cmdName":"kaiba-x"}),
        ],
        "resolveWorkflowId" => {
            let record = |id: &str, enabled: bool| json!({"id":id,"installKind":{"kind":"installed","fields":{}},"enabled":enabled,"sourceDirDeleted":false,"manifest":{"id":id,"actions":[{"name":"run","workflowIds":["noko/run-0"],"pinnedExecutable":"bin/run","declaredHostScopes":[]}],"commands":[],"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[],"minNokoVersion":{"major":"1","minor":"0","patch":"0"}}});
            vec![json!({"reg":[],"wf":"noko/apple-0","callerArgs":[]}), json!({"reg":[],"wf":"kaiba/x","callerArgs":[]}), json!({"reg":[record("example",false),record("another",true)],"wf":"noko/run-0","callerArgs":[]})]
        },
        "nextBackoff" => [0, 1, 29, 30, 31, 60]
            .into_iter()
            .flat_map(|b| [false, true].map(move |productive| json!({"b":b.to_string(),"productive":productive})))
            .collect(),
        "nextStep" => ["cancelled", "deadline", "grantDenied", "transientFailure"]
            .into_iter()
            .map(|kind| json!({"outcome":{"kind":kind,"fields":{}},"productive":false,"backoff":"60"}))
            .chain([0, 2, 4, 5].into_iter().flat_map(|code| [false, true].map(move |signaled| json!({"outcome":{"kind":"exited","fields":{"code":code.to_string(),"signaled":signaled}},"productive":false,"backoff":"1"}))))
            .collect(),
        "dispatchHttpBearer" => vec![
            json!({"clientKeys":[],"registry":[],"token":{"kind":"clientKey","fields":{"digest":"ordinary-missing"}}}),
            json!({"clientKeys":[],"registry":[],"token":{"kind":"clientKey","fields":{"digest":"noko_plg_unrecognized"}}}),
        ],
        "authorizeHostCall" => vec![
            json!({"_transport":{"kind":"pluginSocket","fields":{}},"ctx":{"active":true,"confinementEstablished":true,"effectiveScopes":["read"],"pluginId":"example"},"op":{"kind":"scoped","fields":{"reqScope":"read","targetPlugin":"another"}}}),
        ],
        "validPluginId" => ["", "example", "apple", "-x", "local"]
            .into_iter()
            .map(|id| json!({"id":id}))
            .collect(),
        "validSlug" => ["", "run-1", "-run", "a"]
            .into_iter()
            .map(|s| json!({"s":s}))
            .collect(),
        "validWorkflowId" => [
            "noko/run",
            "kaiba/run",
            "riela/calendar-x",
            "noko/",
            "riela/a",
        ]
        .into_iter()
        .map(|s| json!({"s":s}))
        .collect(),
        "validExecutable" => ["", "bin/run", "../run", "/run", "a//b"]
            .into_iter()
            .map(|s| json!({"s":s}))
            .collect(),
        "effectiveExecConfig" => vec![json!({"userCfg":{"deniedCommands":[["delete"]],"sandbox":true,"unsandboxedReleases":[],"autoInstall":true},"projectCfg":{"deniedCommands":[["delete"],["remove"],["remove"]],"sandbox":true,"unsandboxedReleases":[],"autoInstall":true},"offlineFlag":true})],
        "effectiveScopes" => vec![
            json!({"declared":[],"ceiling":[]}),
            json!({"declared":["read","write"],"ceiling":["read"]}),
        ],
        "semVerGe" => vec![
            json!({"a":{"major":"2","minor":"0","patch":"0"},"b":{"major":"1","minor":"9","patch":"9"}}),
            json!({"a":{"major":"1","minor":"2","patch":"2"},"b":{"major":"1","minor":"2","patch":"3"}}),
        ],
        _ => Vec::new(),
    }
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    match function {
        "effectiveExecConfig" => Some((0u16..1000, any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(n, user_auto, project_auto, offline)| {
            let rule = format!("run-{n}");
            json!({"userCfg":{"deniedCommands":[[rule.clone()]],"sandbox":true,"unsandboxedReleases":[],"autoInstall":user_auto},"projectCfg":{"deniedCommands":[[rule],["other"]],"sandbox":true,"unsandboxedReleases":[],"autoInstall":project_auto},"offlineFlag":offline})
        }).boxed()),
        "isPackageActiveForExec" => Some((0u16..1000, 0u8..3, any::<bool>()).prop_map(|(n,state,flag)| json!({"pkg":command_package(n,state,flag)})).boxed()),
        "packageCommandMatches" => Some((0u16..1000, 0u8..3, any::<bool>(), any::<bool>()).prop_map(|(n,state,flag,matched)| json!({"pkg":command_package(n,state,flag),"cmdName":if matched {"inspect"} else {"other"}})).boxed()),
        "resolveExecTarget" => Some((0u16..1000, 0u8..3, 0u8..3, 0u8..3, any::<bool>(), any::<bool>(), 0u8..3).prop_map(|(n,count,state1,state2,first,second,command)| {
            let catalog = (0..count).map(|i| command_package(n + u16::from(i),if i == 0 {state1} else {state2},if i == 0 {first} else {second})).collect::<Vec<_>>();
            json!({"catalog":catalog,"cmdName":(["inspect", "other", "kaiba-x"][usize::from(command)])})
        }).boxed()),
        "nextBackoff" => Some((0u8..=120, any::<bool>()).prop_map(|(b, productive)| json!({"b":b.to_string(),"productive":productive})).boxed()),
        "nextStep" => Some((0u8..5, 0u8..=60, any::<bool>(), 0u16..=1024, any::<bool>()).prop_map(|(kind, backoff, productive, code, signaled)| {
            let outcome = match kind {
                0 => json!({"kind":"cancelled","fields":{}}),
                1 => json!({"kind":"deadline","fields":{}}),
                2 => json!({"kind":"grantDenied","fields":{}}),
                3 => json!({"kind":"transientFailure","fields":{}}),
                _ => json!({"kind":"exited","fields":{"code":code.to_string(),"signaled":signaled}}),
            };
            json!({"outcome":outcome,"productive":productive,"backoff":backoff.to_string()})
        }).boxed()),
        "uninstallCatalogPackage" => Some((0u16..1000, 0u8..3, any::<bool>()).prop_map(|(n,state,flag)| {
            let id = format!("example-{n}");
            let manifest = json!({"id":id,"actions":[],"commands":[],"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[],"minNokoVersion":{"major":"1","minor":"0","patch":"0"}});
            let state = match state { 0 => json!({"kind":"available","fields":{"autoInstallSuppressed":flag}}), 1 => json!({"kind":"installed","fields":{"enabled":flag,"generation":"1"}}), _ => json!({"kind":"linked","fields":{"enabled":flag}}) };
            json!({"pkg":{"id":id,"scope":{"kind":"user","fields":{}},"release":{"origin":{"kind":"defaultCatalog","fields":{}},"pluginId":id,"version":{"major":"1","minor":"0","patch":"0"},"target":{"kind":"linuxX64","fields":{}},"sha256":"abc"},"state":state,"manifest":manifest}})
        }).boxed()),
        "applyLifecycle" => Some((0u16..1000, any::<bool>()).prop_map(|(n,linked)| {
            let id = format!("example-{n}");
            let manifest = json!({"id":id,"actions":[],"commands":[],"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[],"minNokoVersion":{"major":"1","minor":"0","patch":"0"}});
            let record = json!({"id":id,"installKind":{"kind":if linked {"linked"} else {"installed"},"fields":{}},"enabled":true,"sourceDirDeleted":false,"manifest":manifest});
            json!({"op":{"kind":"update","fields":{}},"r":record})
        }).boxed()),
        "reservedEnvName" => Some((proptest::sample::select(vec!["NOKO_", "RIELA_", "VEMNA_", "DYLD_", "LD_", "CUSTOM_"]), 0u32..100000).prop_map(|(prefix,n)| json!({"n":format!("{prefix}{n}")})).boxed()),
        "resolveWorkflowId" => Some((0u16..1000, 0u8..6, 0u8..5).prop_map(|(n,prefix,scenario)| {
            let prefix = ["noko/run-", "kaiba/", "riela/calendar-", "riela/event-", "noko/apple-", "riela/apple-"][usize::from(prefix)];
            let wf = format!("{prefix}{n}");
            let record = |id: &str, enabled: bool, matches: bool| {
                let bound = if matches { wf.clone() } else { format!("noko/other-{n}") };
                let action = json!({"name":"run","workflowIds":[bound],"pinnedExecutable":"bin/run","declaredHostScopes":[]});
                let manifest = json!({"id":id,"actions":[action],"commands":[],"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[],"minNokoVersion":{"major":"1","minor":"0","patch":"0"}});
                json!({"id":id,"installKind":{"kind":"installed","fields":{}},"enabled":enabled,"sourceDirDeleted":false,"manifest":manifest})
            };
            let reg = match scenario {
                0 => vec![],
                1 => vec![record("example", true, true)],
                2 => vec![record("example", true, true), record("another", true, true)],
                3 => vec![record("example", false, true)],
                _ => vec![record("example", true, false)],
            };
            json!({"reg":reg,"wf":wf,"callerArgs":[]})
        }).boxed()),
        "manifestValid" => Some((0u16..1000, 0u8..10, 0u8..10, any::<bool>()).prop_map(|(n,min,version,linux)| {
            let m = json!({"id":format!("example-{n}"),"actions":[],"commands":[],"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[{"kind":"linuxX64","fields":{}}],"minNokoVersion":{"major":min.to_string(),"minor":"0","patch":"0"}});
            json!({"m":m,"platform":{"kind":if linux {"linuxX64"} else {"darwinX64"},"fields":{}},"version":{"major":version.to_string(),"minor":"0","patch":"0"}})
        }).boxed()),
        "dispatchHttpBearer" => Some((0u16..1000, 0u8..3, any::<bool>(), any::<bool>()).prop_map(|(n,kind,active,present)| {
            let digest = format!("key-{n}");
            let token = match kind { 0 => json!({"kind":"missing","fields":{}}), 1 => json!({"kind":"pluginToken","fields":{"digest":digest}}), _ => json!({"kind":"clientKey","fields":{"digest":digest}}) };
            json!({"clientKeys":if present {vec![digest.clone()]} else {vec![]},"registry":[{"ctx":{"active":active,"confinementEstablished":true,"effectiveScopes":[],"pluginId":"example"},"digest":digest}],"token":token})
        }).boxed()),
        "authorizeHostCall" => Some((0u16..1000, any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(n,active,scoped,has_scope,cross)| {
            let scope = format!("scope-{n}");
            let op = if scoped {json!({"kind":"scoped","fields":{"reqScope":scope,"targetPlugin":if cross {"another"} else {"example"}}})} else {json!({"kind":"ownerControl","fields":{}})};
            json!({"_transport":{"kind":"pluginSocket","fields":{}},"ctx":{"active":active,"confinementEstablished":true,"effectiveScopes":if has_scope {vec![scope]} else {vec![]},"pluginId":"example"},"op":op})
        }).boxed()),
        "effectiveScopes" => Some((0u16..1024, 0u16..1024).prop_map(|(a,b)| {
            let scopes = |mask: u16| (0..10).filter(|i| mask & (1 << i) != 0).map(|i| format!("scope-{i}")).collect::<Vec<_>>();
            json!({"declared":scopes(a),"ceiling":scopes(b)})
        }).boxed()),
        "semVerGe" => Some((0u16..1000, 0u8..20, 0u8..20, 0u16..1000, 0u8..20, 0u8..20).prop_map(|(a,b,c,d,e,f)| json!({"a":{"major":a.to_string(),"minor":b.to_string(),"patch":c.to_string()},"b":{"major":d.to_string(),"minor":e.to_string(),"patch":f.to_string()}})).boxed()),
        "eventHookValid" => Some((0u16..1000, 0u32..100000, any::<bool>()).prop_map(|(n,timeout,stream)| json!({"h":{"name":format!("event-{n}"),"on":[if stream {"source.stream"} else {"other.event"}],"mode":{"kind":if stream {"stream"} else {"oneshot"},"fields":{}},"network":{"kind":"egress","fields":{}},"declaredHostScopes":[],"envGrant":[],"timeoutSeconds":timeout.to_string()}})).boxed()),
        "isDeniedCommand" => Some((0u16..1000, any::<bool>()).prop_map(|(n,denied)| json!({"cfg":{"autoInstall":true,"deniedCommands":[["cmd",if denied {format!("op-{n}")} else {format!("other-{n}")}]],"sandbox":true,"unsandboxedReleases":[]},"cmdName":"cmd","finalChildArgv":["--timeout-ms","5000",format!("op-{n}")],"valueFlags":["--timeout-ms"]})).boxed()),
        "isExcludedCommandName" => Some((0u16..65535, any::<bool>()).prop_map(|(n,excluded)| json!({"s":format!("{}{n}",if excluded {"kaiba-"} else {"run-"})})).boxed()),
        "supportsCmd" => Some((0u16..1000, any::<bool>()).prop_map(|(n,present)| {
            let command = json!({"name":format!("cmd-{n}"),"pinnedExecutable":"run","declaredHostScopes":[],"fixedArgs":[],"timeoutSeconds":"120"});
            let m = json!({"id":"example","actions":[],"commands":if present {vec![command]} else {vec![]},"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[],"minNokoVersion":{"major":n.to_string(),"minor":"0","patch":"0"}});
            json!({"m":m})
        }).boxed()),
        "actionBindings" => Some((0u16..1000, any::<bool>()).prop_map(|(n,matched)| {
            let wf = format!("noko/run-{n}");
            let action = json!({"name":"run","workflowIds":[wf],"pinnedExecutable":"bin/run","declaredHostScopes":[]});
            let manifest = json!({"id":"example","actions":[action],"commands":[],"sandbox":{"kind":"mode","fields":{"value":{"kind":"auto","fields":{}}}},"platforms":[],"minNokoVersion":{"major":"1","minor":"0","patch":"0"}});
            let record = json!({"id":"example","installKind":{"kind":"installed","fields":{}},"enabled":true,"sourceDirDeleted":false,"manifest":manifest});
            json!({"r":record,"wf":if matched {wf} else {format!("noko/other-{n}")}})
        }).boxed()),
        "validPluginId" => Some("[a-z0-9-]{0,70}".prop_map(|s| json!({"id":s})).boxed()),
        "validSlug" => Some("[a-z0-9-]{0,70}".prop_map(|s| json!({"s":s})).boxed()),
        "validExecutable" => Some("[a-zA-Z0-9/_-]{0,70}".prop_map(|s| json!({"s":s})).boxed()),
        "validWorkflowId" => Some((prop::sample::select(vec!["noko/", "riela/", "kaiba/", "other/"]), "[a-z0-9-]{0,65}").prop_map(|(prefix, slug)| json!({"s":format!("{prefix}{slug}")})).boxed()),
        _ => None,
    }
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    let _ = function;
    None
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.PluginSystem",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
