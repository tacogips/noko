use noko_plugin_ganalytics_core::scopes::ScopeRequirement;
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const HOSTS: [&str; 3] = [
    "analyticsadmin.googleapis.com",
    "analyticsdata.googleapis.com",
    "tagmanager.googleapis.com",
];
fn parsed(scheme: &str, host: &str, port: u16, user: bool, pass: bool) -> Value {
    json!({"scheme":scheme,"host":host,"port":port.to_string(),"hasUser":user,"hasPassword":pass})
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "mutationRequestUnsupported" | "mutationRequestOutcome" => {
            let unsupported: Vec<_> = noko_plugin_ganalytics_write::capabilities::MUTATIONS
                .iter().filter(|spec| !spec.supported).map(|spec| spec.field).collect();
            noko_plugin_ganalytics_write::capabilities::MUTATIONS.iter()
                .filter(|spec| f != "mutationRequestOutcome" || !spec.supported)
                .map(|spec| json!({"field":spec.field,"unsupported":unsupported})).collect()
        },
        "tierDenied" => {
            use noko_plugin_ganalytics_core::tiers::{WRITER_MUTATIONS, ADMIN_MUTATIONS, ADMIN_QUERIES};
            WRITER_MUTATIONS.iter().map(|f| (*f, true)).chain(ADMIN_MUTATIONS.iter().map(|f| (*f, true))).chain(ADMIN_QUERIES.iter().map(|f| (*f, false))).chain([("unknown", false)]).flat_map(|(field, mutation)| ["reader", "writer", "admin"].into_iter().map(move |tier| json!({"field":field,"mutation":mutation,"tier":tier}))).collect()
        },
        "accountRequest" => ["accounts/123", "accounts/a-b_~.z", "accounts/..", "accounts/*", "accounts/a/b", "accounts/", "properties/123", "", "accounts/a%2Fb"].into_iter().map(|name| json!({"name":name})).collect(),
        "knownTier" => {
            use noko_plugin_ganalytics_core::tiers::{WRITER_MUTATIONS, ADMIN_MUTATIONS, ADMIN_QUERIES};
            WRITER_MUTATIONS.iter().chain(ADMIN_MUTATIONS).chain(ADMIN_QUERIES).copied().chain(["unknown", "gaUnknown"]).flat_map(|field| [false,true].into_iter().map(move |mutation| json!({"field":field,"mutation":mutation}))).collect()
        },
        "profileIdsAreUnique" => [vec![], vec!["alpha"], vec!["alpha", "ALPHA"], vec!["a-b", "a_b"], vec!["alpha", "beta"], vec!["é"]].into_iter().map(|ids| json!({"ids":ids})).collect(),
        "selectionDepth" => (0..=10).flat_map(|depth| (0..=12).map(move |levels| json!({"depth":depth.to_string(),"levels":[levels.to_string()]}))).chain([json!({"depth":"0","levels":[]})]).collect(),
        "matchesResourcePattern" => ["properties/123", "properties/123/extra", "properties/..", "properties/*", "properties/a-b", "", "properties//123"].into_iter().map(|value| json!({"value":value,"patterns":["properties/{property}"]})).collect(),
        "permitsUrl" => HOSTS.iter().flat_map(|host| {
            [(*host, "https", 443, false, false), (*host, "http", 80, false, false), (*host, "https", 443, true, false), (*host, "https", 443, false, true), ("googleapis.com.evil", "https", 443, false, false), ("xn--e1afmkfd.xn--p1ai", "https", 443, false, false)].into_iter().map(move |(url_host,scheme,port,user,pass)| json!({"host":host,"scheme":scheme,"urlHost":url_host,"port":port.to_string(),"hasUser":user,"hasPassword":pass}))
        }).collect(),
        "permitsRedirect" => HOSTS.iter().flat_map(|host| [true, false].into_iter().flat_map(move |is_get| [parsed("https", host,443,false,false), parsed("http",host,80,false,false), parsed("https","googleapis.com.evil",443,false,false), parsed("https",host,443,true,false)].into_iter().map(move |target| json!({"host":host,"isGet":is_get,"source":parsed("https",host,443,false,false),"target":target})))).collect(),
        "deleteConfirmValid" => [("", ""), ("properties/123", "properties/123"), ("properties/123", "properties/124"), ("properties/123", "PROPERTIES/123")].into_iter().map(|(target,confirm)| json!({"target":target,"confirm":confirm})).collect(),
        "scopeMonotoneSpec" => boundaries("scopeSatisfied").into_iter().flat_map(|v| {
            let accepted = v["accepted"].clone();
            let granted = v["granted"].as_array().cloned().unwrap_or_default();
            let mut extended = granted.clone();
            extended.push(json!("unrelated"));
            [json!({"accepted":accepted,"granted":granted,"extended":extended}), json!({"accepted":accepted,"granted":granted,"extended":granted})]
        }).collect(),
        "scopeSatisfied" => {
            use ScopeRequirement::*;
            [AnalyticsReadonly, AnalyticsEdit, AnalyticsFull, AnalyticsManageUsers, AnalyticsManageUsersReadonly, TagManagerReadonly, TagManagerEditContainers, TagManagerEditContainerVersions, TagManagerPublish, TagManagerDeleteContainers, TagManagerManageAccounts, TagManagerManageUsers].into_iter().flat_map(|r| {
                let accepted = r.accepted_suffixes();
                [vec![],vec!["unrelated".to_owned()],vec![format!("https://www.googleapis.com/auth/{}",accepted[0])],vec![accepted[0].to_owned()]].into_iter().map(move |granted| json!({"accepted":accepted,"granted":granted}))
            }).collect()
        },
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "mutationRequestUnsupported" | "mutationRequestOutcome" | "tierDenied" => Some(proptest::sample::select(boundaries(f)).boxed()),
        "accountRequest" => Some((0u32..1_000_000, 0u8..4).prop_map(|(n, kind)| json!({"name": match kind { 0 => format!("accounts/{n}"), 1 => format!("accounts/id-{n}_~"), 2 => format!("accounts/{n}/extra"), _ => format!("accounts/{n}*"), }})).boxed()),
        "knownTier" => Some((0u32..1_000_000, any::<bool>()).prop_map(|(n, mutation)| json!({"field": format!("unknown{n}"), "mutation":mutation})).boxed()),
        "profileIdsAreUnique" => Some((0u32..1_000_000, 0u8..4).prop_map(|(n, kind)| { let id = format!("profile-{n}"); let second = match kind {0 => id.to_uppercase(), 1 => id.replace('-', "_"), 2 => format!("other-{n}"), _ => "é".into()}; json!({"ids":[id,second]}) }).boxed()),
        "selectionDepth" => Some((0u8..12, proptest::collection::vec(0u8..15, 0..6)).prop_map(|(depth, levels)| json!({"depth":depth.to_string(),"levels":levels.into_iter().map(|x| x.to_string()).collect::<Vec<_>>() })).boxed()),
        "matchesResourcePattern" => Some((0u32..1_000_000, 0u8..5).prop_map(|(n,k)| json!({"value": match k {0 => format!("properties/{n}"),1 => format!("properties/{n}/extra"),2 => format!("properties/{n}*"),3 => format!("properties/{n}/.."),_ => format!("accounts/{n}")}, "patterns":["properties/{property}"]})).boxed()),
        "permitsUrl" => Some((0usize..3, 0usize..4, 1u16..=65535, any::<bool>(), any::<bool>()).prop_map(|(h,other,port,user,pass)| json!({"host":HOSTS[h],"urlHost":([HOSTS[h].to_owned(),"googleapis.com.evil".to_owned(),["xn--e1afmkfd", ".xn--p1ai"].join(""),"other.example".to_owned()][other].clone()),"scheme":"https","port":port.to_string(),"hasUser":user,"hasPassword":pass})).boxed()),
        "permitsRedirect" => Some((0usize..3, 1u16..=65535, any::<bool>(), any::<bool>()).prop_map(|(h,port,is_get,user)| json!({"host":HOSTS[h],"isGet":is_get,"source":parsed("https",HOSTS[h],443,false,false),"target":parsed("https",HOSTS[h],port,user,false)})).boxed()),
        "deleteConfirmValid" => Some((0u32..1_000_000, any::<bool>()).prop_map(|(n,equal)| { let target = format!("properties/{n}"); json!({"confirm":if equal {target.clone()} else {format!("properties/{}", n+1)},"target":target}) }).boxed()),
        "scopeMonotoneSpec" => Some(proptest::sample::select(boundaries(f)).boxed()),
        "scopeSatisfied" => {
            let base = boundaries(f);
            Some((proptest::sample::select(base), 0u32..1_000_000).prop_map(|(mut v,n)| { v["granted"].as_array_mut().expect("generated array").push(json!(format!("unrelated-{n}"))); v }).boxed())
        },
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|domain| domain.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "scopeMonotoneSpec"
        | "mutationRequestUnsupported"
        | "mutationRequestOutcome"
        | "tierDenied" => {
            let mut domain = boundaries(function);
            if matches!(
                function,
                "mutationRequestUnsupported" | "mutationRequestOutcome"
            ) && noko_plugin_ganalytics_write::capabilities::MUTATIONS
                .iter()
                .any(|spec| spec.field == "gtmCreateBuiltInVariable" && !spec.supported)
            {
                domain.push(json!({"field":"gtmCreateBuiltInVariable", "unsupported":["gtmCreateBuiltInVariable"]}));
            }
            domain.sort_by_cached_key(Value::to_string);
            domain.dedup();
            Some(domain)
        }
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.AnalyticsApis",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
