//! Generated domains for workflow selection and package framing.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn variant(k: &str) -> Value {
    json!({"kind":k,"fields":{}})
}
fn candidate(n: u64, index: u64) -> Value {
    let ranks = [
        "projectAuthored",
        "userAuthored",
        "projectPackage",
        "userPackage",
        "userMutable",
        "other",
    ];
    json!({"originId":format!("origin-{}",(n / 13 + index * 7)%101),"workflowName":if (n >> (index + 1)) & 1 == 0 {"flow"} else {"other"},"rank":variant(ranks[((n / (index + 1)) % 6) as usize]),"activation":variant(if (n >> (index + 4)) & 1 == 0 {"active"} else {"deactivated"}),"digestCheck":variant(["verified","mismatch","unverified"][((n / (index + 3)) % 3) as usize])})
}
fn arg(f: &str, n: u64) -> Value {
    match f {
        "topoSort" => {
            let nodes = |deps: Vec<Vec<usize>>| {
                deps.iter().enumerate().map(|(i, dependencies)| {
                    json!({"name":format!("p{n}-{i}"),"dependencies":dependencies.iter().map(|d| format!("p{n}-{d}")).collect::<Vec<_>>()})
                }).collect::<Vec<_>>()
            };
            match n % 8 {
                0 => return json!({"graph":nodes(vec![vec![1], vec![0]])}),
                1 => return json!({"graph":nodes(vec![vec![0]])}),
                2 => return json!({"graph":nodes(vec![vec![1]])}),
                3 => return json!({"graph":nodes(vec![vec![], vec![0], vec![0], vec![1, 2]])}),
                _ => {}
            }
            let count = (n % 4 + 1) as usize;
            let graph: Vec<_> = (0..count)
                .map(|i| {
                    let dependencies = if i > 0 && (n >> (i + 3)) & 1 == 1 {
                        vec![format!("p{n}-{}", i - 1)]
                    } else {
                        vec![]
                    };
                    json!({"name":format!("p{n}-{i}"),"dependencies":dependencies})
                })
                .collect();
            json!({"graph":graph})
        }
        "encodeFramedPackage" => {
            let mut v = arg("frame", n);
            if n & 1 == 1 {
                let f = json!({"nfcPath":["102","48"],"execBit":true,"content":[]});
                v["files"] = json!([f.clone(), f]);
            }
            v
        }
        "frame" => {
            let shape = (n % 3) as usize;
            let num = |x: u64| {
                x.to_string()
                    .bytes()
                    .map(|b| b.to_string())
                    .collect::<Vec<_>>()
            };
            let files: Vec<_> = (0..(n%4)).map(|i| json!({"nfcPath":format!("f{i}").bytes().map(|b| b.to_string()).collect::<Vec<_>>(),"execBit":(n >> (i+3)) & 1 != 0,"content":num(n / (i+1))})).collect();
            json!({"shape":variant(["workflow","plugin","combined"][shape]),"workflow":if shape==1 {None} else {Some(num(n))},"plugin":if shape==0 {None} else {Some(num(n/2))},"files":files})
        }
        "resolvePluginWorkflowId" => {
            if n.is_multiple_of(8) {
                return json!({"workflowId":"flow","excludedAppleIds":["flow"],"policyCeiling":[],"entries":[]});
            }
            if n % 8 == 1 {
                return json!({"workflowId":"noko/apple-example","excludedAppleIds":[],"policyCeiling":[],"entries":[]});
            }
            let entries: Vec<_> = (0..(n%4)).map(|i| json!({"id":format!("p{i}"),"scope":variant(["projectPlugin","userPlugin","embeddedOfficial"][(n.wrapping_add(i)%3) as usize]),"enabled":(n>>(i+3))&1==0,"digestCheck":variant(["verified","mismatch","unverified"][(n.wrapping_add(i)/3%3) as usize]),"actions":[{"pluginId":format!("p{i}"),"actionName":"run","workflowIds":if (n>>(i+7))&1==0 {vec!["flow"]} else {vec!["other"]},"pinnedExecutable":format!("/exec-{n}-{i}"),"hostScopes":["read","write"]}]})).collect();
            json!({"workflowId":"flow","excludedAppleIds":[],"policyCeiling":if n&1==0 {vec!["read"]} else {vec!["write"]},"entries":entries})
        }
        "verifyLockReplay" => {
            let digest = format!("sha256:{n:064x}");
            let actual = if n.is_multiple_of(3) {
                vec![]
            } else {
                vec![
                    json!({"name":"pkg","digest":if n%3==1 {digest.clone()} else {format!("sha256:{:064x}",n.wrapping_add(1))}}),
                ]
            };
            json!({"locked":[{"name":"pkg","expectedDigest":digest}],"actual":actual})
        }
        "resolveWorkflow" => {
            json!({"query":{"scope":variant(["project","user","auto"][(n%3) as usize]),"targetName":if n & 1 == 0 {"flow"} else {"other"},"includeDeactivated":n & 2 != 0},"candidates":(0..(n%5)).map(|i| candidate(n,i)).collect::<Vec<_>>() })
        }
        _ => Value::Null,
    }
}
pub fn boundaries(f: &str) -> Vec<Value> {
    if matches!(
        f,
        "frame"
            | "topoSort"
            | "encodeFramedPackage"
            | "resolveWorkflow"
            | "resolvePluginWorkflowId"
            | "verifyLockReplay"
    ) {
        [0, 1, 2, 255, 256, 65535, u64::MAX]
            .into_iter()
            .map(|n| arg(f, n))
            .collect()
    } else {
        Vec::new()
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "topoSort" => Some(any::<u64>().prop_map(|n| arg("topoSort", n)).boxed()),
        "encodeFramedPackage" => Some(
            any::<u64>()
                .prop_map(|n| arg("encodeFramedPackage", n))
                .boxed(),
        ),
        "frame" => Some(any::<u64>().prop_map(|n| arg("frame", n)).boxed()),
        "resolvePluginWorkflowId" => Some(
            any::<u64>()
                .prop_map(|n| arg("resolvePluginWorkflowId", n))
                .boxed(),
        ),
        "verifyLockReplay" => Some(
            any::<u64>()
                .prop_map(|n| arg("verifyLockReplay", n))
                .boxed(),
        ),
        "resolveWorkflow" => Some(any::<u64>().prop_map(|n| arg("resolveWorkflow", n)).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Runtime.PkgRegistryResolve",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
