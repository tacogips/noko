//! Bounded IPv4 and IPv6 address cases for the web SSRF guard.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn v4(o: [u8; 4]) -> Value {
    let [a, b, c, d] = o.map(|n| n.to_string());
    json!({"a":a,"b":b,"c":c,"d":d})
}
fn v6(o: [u16; 8]) -> Value {
    let [h0, h1, h2, h3, h4, h5, h6, h7] = o.map(|n| n.to_string());
    json!({"h0":h0,"h1":h1,"h2":h2,"h3":h3,"h4":h4,"h5":h5,"h6":h6,"h7":h7})
}
fn mapped(o: [u8; 4]) -> Value {
    let [a, b, c, d] = o;
    v6([
        0,
        0,
        0,
        0,
        0,
        65535,
        u16::from(a) * 256 + u16::from(b),
        u16::from(c) * 256 + u16::from(d),
    ])
}
fn wrap(kind: &str, addr: Value) -> Value {
    json!({"kind":kind,"fields":{"ip":addr}})
}
fn input(function: &str, addr: Value, kind: &str) -> Value {
    match function {
        "isPublicIPv4" => json!({"ip":addr}),
        "mkIPv4Mapped" | "isIPv4Mapped" | "extractMappedIPv4" | "isPublicIPv6" => json!({"v":addr}),
        "isPublicIp" => json!({"a":wrap(kind,addr)}),
        "checkAllAddrs" => json!({"addrs":[wrap(kind,addr)]}),
        _ => Value::Null,
    }
}
fn origin(scheme: &str, host: &str, port: u16) -> Value {
    json!({"scheme":{"kind":scheme,"fields":{}},"host":host,"port":port.to_string()})
}
fn hop_case(mode: &str, from: Value, to: Value, userinfo: bool, addrs: Vec<Value>) -> Value {
    json!({"mode":{"kind":mode,"fields":{}},"h":{"fromOrigin":from,"toOrigin":to,"hasUserinfo":userinfo,"resolvedAddrs":addrs}})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "checkPrivateAddrs" {
        let addr = wrap("v4", v4([8, 8, 8, 8]));
        return [0, 1, 128, 129]
            .into_iter()
            .map(|count| json!({"addrs":vec![addr.clone(); count]}))
            .collect();
    }
    if function == "evalRedirectChain" {
        let endpoint = origin("https", "example.com", 443);
        let public = wrap("v4", v4([8, 8, 8, 8]));
        let private = wrap("v4", v4([10, 0, 0, 1]));
        let first = hop_case(
            "fetchHttp",
            endpoint.clone(),
            endpoint.clone(),
            false,
            vec![public.clone()],
        );
        let second = hop_case(
            "fetchHttp",
            endpoint.clone(),
            endpoint,
            false,
            vec![private],
        );
        return vec![
            json!({"mode":{"kind":"fetchHttp","fields":{}}, "maxHops":"10", "hops":[first["h"].clone(), second["h"].clone()]}),
            // The same host resolves to a public address first and then to an
            // IPv4-mapped private IPv6 address on a later redirect.
            json!({"mode":{"kind":"fetchHttp","fields":{}}, "maxHops":"10", "hops":[first["h"].clone(), hop_case("fetchHttp", origin("https", "example.com", 443), origin("https", "example.com", 443), false, vec![wrap("v6", mapped([127, 0, 0, 1]))])["h"].clone()]}),
        ];
    }
    if function == "evalSubresource" {
        let origin = origin("https", "example.com", 443);
        let public = wrap("v4", v4([8, 8, 8, 8]));
        let private = wrap("v4", v4([10, 0, 0, 1]));
        return [(false, vec![]), (true, vec![public.clone()]), (false, vec![public.clone()]), (false, vec![private]), (false, vec![public; 129])]
            .into_iter().map(|(has_userinfo, addrs)| json!({"s":{"origin":origin,"hasUserinfo":has_userinfo,"resolvedAddrs":addrs}})).collect();
    }
    if function == "evalHop" {
        let https = origin("https", "a.example", 443);
        let other = origin("https", "b.example", 8443);
        let http = origin("http", "a.example", 80);
        let public = wrap("v4", v4([8, 8, 8, 8]));
        let private = wrap("v4", v4([10, 0, 0, 1]));
        return vec![
            hop_case(
                "rest",
                https.clone(),
                https.clone(),
                false,
                vec![public.clone()],
            ),
            hop_case(
                "fetchApiKeyed",
                https.clone(),
                other.clone(),
                false,
                vec![public.clone()],
            ),
            hop_case(
                "fetchHttp",
                https.clone(),
                http.clone(),
                false,
                vec![public.clone()],
            ),
            hop_case(
                "fetchHttp",
                https.clone(),
                https.clone(),
                true,
                vec![public.clone()],
            ),
            hop_case("fetchHttp", https.clone(), https.clone(), false, vec![]),
            hop_case(
                "fetchHttp",
                https.clone(),
                https.clone(),
                false,
                vec![private],
            ),
            hop_case(
                "fetchHttp",
                https.clone(),
                https.clone(),
                false,
                vec![public.clone(); 129],
            ),
            hop_case("fetchHttp", https.clone(), http, true, vec![public.clone()]),
            hop_case("fetchApiKeyed", https, other, true, vec![public]),
        ];
    }
    if ![
        "isPublicIPv4",
        "mkIPv4Mapped",
        "isIPv4Mapped",
        "extractMappedIPv4",
        "isPublicIPv6",
        "isPublicIp",
        "checkAllAddrs",
    ]
    .contains(&function)
    {
        return vec![];
    }
    let mut values = Vec::new();
    let v4s = [
        [0, 0, 0, 0],
        [0, 255, 255, 255],
        [1, 0, 0, 0],
        [9, 255, 255, 255],
        [10, 0, 0, 0],
        [10, 255, 255, 255],
        [11, 0, 0, 0],
        [100, 63, 255, 255],
        [100, 64, 0, 0],
        [100, 127, 255, 255],
        [100, 128, 0, 0],
        [126, 255, 255, 255],
        [127, 0, 0, 0],
        [127, 255, 255, 255],
        [128, 0, 0, 0],
        [169, 253, 255, 255],
        [169, 254, 0, 0],
        [169, 254, 255, 255],
        [169, 255, 0, 0],
        [172, 15, 255, 255],
        [172, 16, 0, 0],
        [172, 31, 255, 255],
        [172, 32, 0, 0],
        [192, 0, 0, 0],
        [192, 0, 0, 8],
        [192, 0, 0, 9],
        [192, 0, 0, 10],
        [192, 0, 0, 11],
        [192, 0, 0, 255],
        [192, 0, 1, 255],
        [192, 0, 2, 0],
        [192, 0, 2, 255],
        [192, 0, 3, 0],
        [192, 88, 98, 255],
        [192, 88, 99, 0],
        [192, 88, 99, 255],
        [192, 88, 100, 0],
        [192, 167, 255, 255],
        [192, 168, 0, 0],
        [192, 168, 255, 255],
        [192, 169, 0, 0],
        [198, 17, 255, 255],
        [198, 18, 0, 0],
        [198, 19, 255, 255],
        [198, 20, 0, 0],
        [198, 51, 99, 255],
        [198, 51, 100, 0],
        [198, 51, 100, 255],
        [198, 51, 101, 0],
        [203, 0, 112, 255],
        [203, 0, 113, 0],
        [203, 0, 113, 255],
        [203, 0, 114, 0],
        [223, 255, 255, 255],
        [224, 0, 0, 0],
        [255, 255, 255, 255],
        [8, 8, 8, 8],
    ];
    for o in v4s {
        if matches!(
            function,
            "isPublicIPv4" | "mkIPv4Mapped" | "isPublicIp" | "checkAllAddrs"
        ) {
            values.push(input(function, v4(o), "v4"));
        }
        if matches!(
            function,
            "isIPv4Mapped" | "extractMappedIPv4" | "isPublicIPv6" | "isPublicIp" | "checkAllAddrs"
        ) {
            values.push(input(function, mapped(o), "v6"));
        }
    }
    if matches!(
        function,
        "isIPv4Mapped" | "extractMappedIPv4" | "isPublicIPv6" | "isPublicIp" | "checkAllAddrs"
    ) {
        for addr in [
            [0, 0, 0, 0, 0, 0, 0x0808, 0x0808],
            [0, 0, 0, 0, 0, 0xfffe, 0x0808, 0x0808],
            [0, 0, 0, 0, 1, 0xffff, 0x0808, 0x0808],
            [0, 0, 0, 1, 0, 0xffff, 0x0808, 0x0808],
            [0, 0, 0, 0, 0, 0xffff, 0, 0],
            [0, 0, 0, 0, 0, 0xffff, 0xffff, 0xffff],
        ] {
            values.push(input(function, v6(addr), "v6"));
        }
        for a in [
            0, 0x1fff, 0x2000, 0x2001, 0x2002, 0x2003, 0x3ffe, 0x3fff, 0x4000, 0xffff,
        ] {
            for b in [0, 0x1ff, 0x200, 0xdb7, 0xdb8, 0xdb9, 0xfff, 0x1000, 0xffff] {
                values.push(input(function, v6([a, b, 0, 0, 0, 0, 0, 1]), "v6"));
            }
        }
    }
    if function == "checkAllAddrs" {
        let addr = wrap("v4", v4([8, 8, 8, 8]));
        values.push(json!({"addrs":[]}));
        values.push(json!({"addrs":vec![addr.clone();128]}));
        values.push(json!({"addrs":vec![addr;129]}));
        values.push(json!({"addrs":[wrap("v4",v4([8,8,8,8])),wrap("v4",v4([10,0,0,1]))]}));
    }
    values
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "checkPrivateAddrs" {
        return Some(
            (any::<[u8; 3]>(), 1usize..5)
                .prop_map(
                    |([b, c, d], count)| json!({"addrs":vec![wrap("v4", v4([8, b, c, d])); count]}),
                )
                .boxed(),
        );
    }
    if function == "evalRedirectChain" {
        return Some((0usize..4, 0usize..13, any::<[u8; 4]>()).prop_map(|(mode, count, address)| {
            let names = ["strictPublicWeb", "fetchHttp", "fetchApiKeyed", "rest"];
            let endpoint = origin("https", "example.com", 443);
            let hop = hop_case(names[mode], endpoint.clone(), endpoint, false, vec![wrap("v4", v4(address))]);
            json!({"mode":{"kind":names[mode],"fields":{}}, "maxHops": if mode == 0 {"3"} else {"10"}, "hops":vec![hop["h"].clone(); count]})
        }).boxed());
    }
    if function == "evalSubresource" {
        return Some((any::<bool>(), any::<bool>(), any::<[u8; 4]>(), 0usize..4).prop_map(|(https, userinfo, addr, count)| {
            json!({"s":{"origin":origin(if https {"https"} else {"http"}, "example.com", if https {443} else {80}),"hasUserinfo":userinfo,"resolvedAddrs":vec![wrap("v4", v4(addr)); [0, 1, 128, 129][count]]}})
        }).boxed());
    }
    if function == "evalBackendRequest" {
        return Some((any::<bool>(), 0usize..3, any::<bool>(), any::<bool>(), 0usize..4, any::<[u8;4]>(), 0usize..4).prop_map(|(workflow, backend, guarded, private, mode, addr, count)| {
            let ctx = if workflow { json!({"kind":"workflowPlugin","fields":{}}) } else { json!({"kind":"standaloneCli","fields":{"allowPrivate":private && backend != 0}}) };
            let backend = match backend { 0 => json!({"kind":"directHttp","fields":{}}), 1 => json!({"kind":"localBrowser","fields":{"guardedProxy":guarded}}), _ => json!({"kind":"hostedScraper","fields":{}}) };
            let names = ["strictPublicWeb", "fetchHttp", "fetchApiKeyed", "rest"];
            let addrs = vec![wrap("v4",v4(addr)); [0,1,128,129][count]];
            json!({"ctx":ctx,"backend":backend,"mode":{"kind":names[mode],"fields":{}},"maxHops":"0","initialAddrs":addrs,"hops":[],"subresources":[]})
        }).boxed());
    }
    if function == "evalHop" {
        return Some(
            (
                0usize..4,
                any::<bool>(),
                any::<bool>(),
                0usize..3,
                0usize..3,
                0usize..3,
                0usize..3,
                any::<bool>(),
                0usize..4,
                any::<[u8; 4]>(),
            )
                .prop_map(
                    |(
                        mode,
                        from_https,
                        to_https,
                        from_host,
                        from_port,
                        host,
                        port,
                        userinfo,
                        count,
                        addr,
                    )| {
                        let names = ["strictPublicWeb", "fetchHttp", "fetchApiKeyed", "rest"];
                        let hosts = ["a.example", "b.example", "example.com"];
                        let ports = [80, 443, 8443];
                        let from = origin(
                            if from_https { "https" } else { "http" },
                            hosts[from_host],
                            ports[from_port],
                        );
                        let to = origin(
                            if to_https { "https" } else { "http" },
                            hosts[host],
                            ports[port],
                        );
                        hop_case(
                            names[mode],
                            from,
                            to,
                            userinfo,
                            vec![wrap("v4", v4(addr)); [0, 1, 128, 129][count]],
                        )
                    },
                )
                .boxed(),
        );
    }
    if function == "stripCrossOriginHeaders" {
        return Some(
            (
                any::<bool>(),
                proptest::collection::vec((0usize..6, "[a-zA-Z0-9]{0,20}"), 0..6),
            )
                .prop_map(|(same, entries)| {
                    let names = [
                        "authorization",
                        "Proxy-Authorization",
                        "COOKIE",
                        "X-Api-Key",
                        "referer",
                        "Accept",
                    ];
                    let mut seen = [false; 6];
                    let headers: Vec<_> = entries
                        .into_iter()
                        .filter_map(|(i, v)| {
                            if std::mem::replace(&mut seen[i], true) {
                                None
                            } else {
                                Some(json!([names[i], v]))
                            }
                        })
                        .collect();
                    json!({"sameOrigin":same,"headers":headers})
                })
                .boxed(),
        );
    }
    let f = function.to_owned();
    match function {
        "isPublicIPv4" | "mkIPv4Mapped" => Some(
            any::<[u8; 4]>()
                .prop_map(move |o| input(&f, v4(o), "v4"))
                .boxed(),
        ),
        "isIPv4Mapped" | "extractMappedIPv4" | "isPublicIPv6" => Some(
            prop_oneof![
                any::<[u16; 8]>().prop_map(v6),
                any::<[u8; 4]>().prop_map(mapped)
            ]
            .prop_map(move |v| input(&f, v, "v6"))
            .boxed(),
        ),
        "isPublicIp" | "checkAllAddrs" => Some(
            prop_oneof![
                any::<[u8; 4]>().prop_map(|o| (v4(o), "v4")),
                any::<[u16; 8]>().prop_map(|o| (v6(o), "v6")),
                any::<[u8; 4]>().prop_map(|o| (mapped(o), "v6"))
            ]
            .prop_map(move |(v, k)| input(&f, v, k))
            .boxed(),
        ),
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
    module: "Plugins.SocialWebApple.WebPublicIpGuard",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
