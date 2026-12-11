//! Inputs in the shared S3 and anydoc policy domain.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn tag(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn fmt(n: u8) -> Value {
    if n == 0 {
        Value::Null
    } else {
        tag([
            "doc", "docx", "odt", "pdf", "ppt", "pptx", "rtf", "epub", "excel", "ods", "odp", "csv",
        ][usize::from((n - 1) % 12)])
    }
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f{
"checkRootWalk" => [false, true].into_iter().flat_map(|root| [false, true].into_iter().flat_map(move |symlink| ["a", "", "../a"].into_iter().map(move |path| json!({"w":{"rootAncestorSymlink":root,"rootComps":[],"relPath":path.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>(),"encounteredSymlink":symlink}})))).collect(),
"checkBoundedRead" => [(true,false,3,3,3),(true,false,4,4,3),(true,false,2,4,3),(false,false,0,0,3),(true,true,0,0,3)].into_iter().map(|(regular,special,stat,stream,max)|json!({"w":{"isRegularFile":regular,"isSpecialOrFifo":special,"statSize":stat.to_string(),"streamBytes":stream.to_string(),"maxInputBytes":max.to_string(),"docCount":"1","maxDocuments":"1"}})).collect(),
"authorizeS3" => vec![json!({"grants":[],"principal":"p","op":"get","bucket":"b","key":"a"}), json!({"grants":[{"principal":"p","op":"list","bucket":"b","keyPrefix":"private/"}],"principal":"p","op":"list","bucket":"b","key":(["private/", "child"].join(""))}), json!({"grants":[{"principal":"p","op":"list","bucket":"b","keyPrefix":"private/"}],"principal":"p","op":"list","bucket":"b","key":"public"})],
"verifyPageTokenScope" => {
let s = json!({"backend":"s3","principal":"p","op":"list","bucket":"b","grantPrefix":"private/","requestedPrefix":"private/a","delimiter":"/","expiresAt":"900"});
let mut other = s.clone(); other["bucket"] = json!("other");
vec![json!({"e":s,"a":s,"now":"900"}),json!({"e":s,"a":s,"now":"901"}),json!({"e":other,"a":s,"now":"900"})]
},
"formatFromExtension"|"parseFormat"=>["doc","docm","XLSX","pptm","","unknown"].iter().map(|s|json!({"s":s})).collect(),
"selectConverter"=>["workflowPlugin","standaloneCli"].iter().flat_map(|m|[None,Some("bin")].iter().flat_map(move |o|[None,Some("over")].iter().map(move |w|json!({"mode":tag(m),"operatorBin":o,"workflowOverride":w})))).collect(),
"resolveFormat"=>vec![json!({"explicit":null,"content":null,"ext":null}),json!({"explicit":tag("pdf"),"content":tag("doc"),"ext":null})],
"verifySigV4Policy"=>[899,900,901].iter().flat_map(|s|[604799,604800,604801].iter().flat_map(move |t|["unsignedPayload","sha256Hex64","streaming","other"].iter().map(move |p|json!({"i":{"skewAbsSecs":s.to_string(),"presignedTtlSecs":t.to_string(),"region":"r","acceptedRegions":["r"],"payload":tag(p)}})))).collect(),
"validAnydocLimits"=>[0,256000000,256000001].iter().flat_map(|a|[0,8000000,8000001].iter().flat_map(move |b|[0,50,51].iter().map(move |c|json!({"l":{"maxInputBytes":a.to_string(),"maxMarkdownBytes":b.to_string(),"maxDocuments":c.to_string()}})))).collect(),"validS3ObjectKey"=>["".to_owned(), "a".into(), "/a".into(), "a/../b".into(), "a/b".into(), ".".into(), "a//b".into(), "a/".repeat(511) + "aa", "a/".repeat(511) + "aaa"].iter().map(|s|json!({"k":s.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>()})).collect(),
"truncatedLen"=>[0,1,255,4096].iter().flat_map(|a|[0,1,256,4096].iter().map(move |b|json!({"rawLen":a.to_string(),"maxBytes":b.to_string()}))).collect(),_=>vec![]}
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f{
"checkRootWalk" => Some((any::<bool>(), any::<bool>(), 0usize..3, "[a-z]{1,8}").prop_map(|(root,link,p,component)| {let path = ["a", "", "../a"][p]; json!({"w":{"rootAncestorSymlink":root,"rootComps":[component.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>()],"relPath":path.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>(),"encounteredSymlink":link}})}).boxed()),
"checkBoundedRead" => Some((any::<bool>(),any::<bool>(),0u32..16,0u32..16,0u32..16).prop_map(|(regular,special,stat,growth,max)|json!({"w":{"isRegularFile":regular,"isSpecialOrFifo":special,"statSize":stat.to_string(),"streamBytes":(stat+growth).to_string(),"maxInputBytes":max.to_string(),"docCount":"1","maxDocuments":"1"}})).boxed()),
"authorizeS3" => Some((any::<bool>(), any::<bool>(), "[a-z/]{0,20}").prop_map(|(grant, matches, key)| json!({"grants":if grant { vec![json!({"principal":"p", "op":"list", "bucket":"b", "keyPrefix":if matches {""} else {"private/"}})] } else { vec![] }, "principal":"p", "op":"list", "bucket":"b", "key":key})).boxed()),
"verifyPageTokenScope" => Some((any::<bool>(), -1000i64..1000, -1000i64..1000).prop_map(|(same, expiry, now)| {let a = json!({"backend":"s3","principal":"p","op":"list","bucket":"b","grantPrefix":"private/","requestedPrefix":"private/a","delimiter":"/","expiresAt":expiry.to_string()}); let mut e = a.clone(); if !same { e["bucket"] = json!("other"); } json!({"e":e,"a":a,"now":now.to_string()})}).boxed()),
"parseFormat"|"formatFromExtension"=>Some(prop_oneof![proptest::sample::select(vec!["doc","docm","XLSX","pptm","xls","pdf","csv"]).prop_map(str::to_owned),"[A-Za-z0-9]{0,12}"].prop_map(|s|json!({"s":s})).boxed()),
"selectConverter"=>Some((any::<bool>(),proptest::option::of("[a-z]{0,10}"),proptest::option::of("[a-z]{0,10}")).prop_map(|(m,o,w)|json!({"mode":tag(if m{"workflowPlugin"}else{"standaloneCli"}),"operatorBin":o,"workflowOverride":w})).boxed()),
"resolveFormat"=>Some((0u8..13,0u8..13,0u8..13).prop_map(|(a,b,c)|json!({"explicit":fmt(a),"content":fmt(b),"ext":fmt(c)})).boxed()),
"verifySigV4Policy"=>Some((0u64..1000,proptest::option::of(0u64..700000),any::<bool>(),0usize..4).prop_map(|(s,t,r,p)|json!({"i":{"skewAbsSecs":s.to_string(),"presignedTtlSecs":t.map(|v|v.to_string()),"region":"r","acceptedRegions":if r{vec!["r"]}else{vec!["x"]},"payload":tag(["unsignedPayload","sha256Hex64","streaming","other"][p])}})).boxed()),
"validAnydocLimits"=>Some((0u64..300000000,0u64..10000000,0u64..100).prop_map(|(a,b,c)|json!({"l":{"maxInputBytes":a.to_string(),"maxMarkdownBytes":b.to_string(),"maxDocuments":c.to_string()}})).boxed()),"validS3ObjectKey"=>Some("[a-z./]{0,40}".prop_map(|s|json!({"k":s.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>()})).boxed()),
"truncatedLen"=>Some((0u32..=4096,any::<u32>()).prop_map(|(a,b)|json!({"rawLen":a.to_string(),"maxBytes":b.to_string()})).boxed()),_=>None}
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.S3AnydocPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
