//! Bounded, serializable examples for PDF page operations.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "mergeWithinLimits" => [(3u64, 8u64, 3u64, 8u64), (3, 8, 2, 8), (3, 8, 3, 7), (3, 8, 4, 9)].into_iter().map(|(pages,objects,max_pages,max_objects)| json!({"pages":pages.to_string(),"objects":objects.to_string(),"maxPages":max_pages.to_string(),"maxObjects":max_objects.to_string()})).collect(),
        "clearMetadata" => vec![json!({"info":null,"xmp":null}), json!({"info":[["Title","secret"]],"xmp":"<xmp>secret</xmp>"})],
        "defaultEncryption" => vec![json!({})],
        "metadataPatchKey" => ["Title", "Author", "Subject", "Keywords", "Creator", "Producer", "title", "Other"].into_iter().map(|key| json!({"key":key})).collect(),
        "setMetadata" => ["Title", "Author", "title", "Other"].into_iter().flat_map(|key| ["Title", "Other"].into_iter().map(move |query| json!({"old":"old","key":key,"value":"new","query":query}))).chain(std::iter::once(json!({"old":null,"key":"Title","value":"new","query":"Title"}))).collect(),
        "dedupeNames" => vec![json!({"names": []}), json!({"names": ["a", "a", "a-2", "a"]}), json!({"names": ["", "", "b"]})],
        "splitEach" => [(1,0), (1,1), (3,2), (3,3), (4,5)].into_iter().map(|(page_count,max_files)| json!({"pageCount":page_count.to_string(),"maxFiles":max_files.to_string()})).collect(),
        "parsePermutation" => [("1",1),("1-4",4),("4,3,2,1",4),("1,1",2),("0,1",2),("1,3",2),("1",2),("",1)].into_iter().map(|(spec,count)| json!({"spec":spec,"pageCount":count.to_string()})).collect(),
        "splitRanges" => vec![json!({"pageCount":"3","maxFiles":"2","ranges":[["1","2"],["2","3"]]}),json!({"pageCount":"3","maxFiles":"2","ranges":[[]]}),json!({"pageCount":"3","maxFiles":"1","ranges":[["1"],["2"]]}),json!({"pageCount":"3","maxFiles":"2","ranges":[["1","1"]]}),json!({"pageCount":"3","maxFiles":"2","ranges":[["0"]]}),json!({"pageCount":"3","maxFiles":"2","ranges":[["4"]]}),json!({"pageCount":"3","maxFiles":"2","ranges":[]})],
        "rotate" => [-90, 0, 90, 180, 270, 450].into_iter().flat_map(|degrees| [-360, -90, 0, 17, 270, 450].into_iter().map(move |inherited| json!({"inherited":inherited.to_string(),"degrees":degrees.to_string()}))).collect(),
        "saveBounded" => crate::adapters::plugins_pdf::page_ops::fixture_sizes()
            .into_iter()
            .flat_map(|size| {
                [size.saturating_sub(1), size, size.saturating_add(1)]
                    .into_iter()
                    .map(move |limit| json!({"size":size.to_string(),"limit":limit.to_string()}))
            })
            .collect(),
        "decodeBudget" => {
            let mut cases: Vec<_> = [(0,0,0),(1,1,1),(1,1,2),(2,1,2),(1,2,2),(1024,1024,1024)].into_iter().map(|(remaining,max,size): (u64,u64,u64)| json!({"remaining":remaining.to_string(),"maxStreamBytes":max.to_string(),"size":size.to_string()})).collect();
            // The adapter compresses this highly repetitive fixture before bounded decoding.
            cases.push(json!({"remaining":"32","maxStreamBytes":"32","size":"65536"}));
            cases
        }
        "encryptionAllowed" => ["aes256", "aes128", "rc4_128", "v1", "r5"]
            .into_iter()
            .flat_map(|algorithm| {
                [false, true]
                    .into_iter()
                    .map(move |flag| json!({"algorithm":algorithm,"allowLegacyRc4":flag}))
            })
            .collect(),
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "mergeWithinLimits" => Some((0u64..16, 0u64..16, 0u64..20, 0u64..36).prop_map(|(pages, extra, max_pages, max_objects)| json!({"pages":pages.to_string(),"objects":(pages + 4 + extra).to_string(),"maxPages":max_pages.to_string(),"maxObjects":max_objects.to_string()})).boxed()),
        "clearMetadata" => Some(("[a-zA-Z]{1,12}", "[a-zA-Z0-9]{0,20}", any::<bool>()).prop_map(|(key, value, xmp)| json!({"info":[[key,value]],"xmp":if xmp {Some("xml")} else {None}})).boxed()),
        "defaultEncryption" => Some(Just(json!({})).boxed()),
        "metadataPatchKey" => Some("[a-zA-Z]{1,16}".prop_map(|key| json!({"key":key})).boxed()),
        "setMetadata" => Some((proptest::sample::select(vec!["Title", "Author", "Subject", "Keywords", "Creator", "Producer", "Other"]), "[a-zA-Z0-9]{1,16}", "[a-zA-Z0-9]{1,16}", proptest::sample::select(vec!["Title", "Author", "Other"]), any::<bool>()).prop_map(|(key, value, old, query, present)| json!({"key":key,"value":value,"old":if present {Some(old)} else {None},"query":query})).boxed()),
        "dedupeNames" => Some(proptest::collection::vec("[a-z]{0,5}", 0..12).prop_map(|names| json!({"names":names})).boxed()),
        "splitEach" => Some((1u32..32, 0u32..40).prop_map(|(pages, files)| json!({"pageCount":pages.to_string(),"maxFiles":files.to_string()})).boxed()),
        "parsePermutation" => Some((1u32..128, 0u8..6).prop_map(|(count, mode)| {
            let spec = match mode {
                0 => format!("1-{count}"),
                1 => (1..=count).rev().map(|n| n.to_string()).collect::<Vec<_>>().join(","),
                2 => format!("1,{count}"),
                3 => format!("0,{count}"),
                4 => format!("1,{}", count + 1),
                _ => format!("1-{},1", count),
            };
            json!({"spec":spec,"pageCount":count.to_string()})
        }).boxed()),
        "rotate" => Some((any::<i16>(), prop_oneof![Just(-90i16), Just(0), Just(90), Just(180), Just(270), Just(450), any::<i16>()]).prop_map(|(inherited,degrees)| json!({"inherited":inherited.to_string(),"degrees":degrees.to_string()})).boxed()),
        "splitRanges" => Some((1u32..9, 0u32..9, prop::collection::vec(prop::collection::vec(0u32..11, 0..5), 0..5)).prop_map(|(page_count,max_files,ranges)| {
            let ranges: Vec<Vec<String>> = ranges.into_iter().map(|range| range.into_iter().map(|n| n.to_string()).collect()).collect();
            json!({"pageCount":page_count.to_string(),"maxFiles":max_files.to_string(),"ranges":ranges})
        }).boxed()),
        "saveBounded" => {
            let sizes = crate::adapters::plugins_pdf::page_ops::fixture_sizes();
            Some((proptest::sample::select(sizes), any::<u16>()).prop_map(|(size,limit)| json!({"size":size.to_string(),"limit":limit.to_string()})).boxed())
        }
        "decodeBudget" => Some((0u16..2048,0u16..2048,0u16..2048).prop_map(|(remaining,max,size)| json!({"remaining":remaining.to_string(),"maxStreamBytes":max.to_string(),"size":size.to_string()})).boxed()),
        _ => { let values = boundaries(function); if values.is_empty() { None } else { Some(proptest::sample::select(values).boxed()) } }
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "encryptionAllowed" => Some(10),
        "defaultEncryption" => Some(1),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Pdf.PageOps",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
