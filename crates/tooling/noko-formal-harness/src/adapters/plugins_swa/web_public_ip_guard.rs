use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_web_core::ssrf;
use serde_json::{Value, json};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "isPublicIPv4",
        kind: AdapterKind::Direct { call: public4 },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "isIPv4Mapped",
        kind: AdapterKind::Direct { call: mapped },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "extractMappedIPv4",
        kind: AdapterKind::Direct { call: extract },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "mkIPv4Mapped",
        kind: AdapterKind::Direct { call: make },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "isPublicIPv6",
        kind: AdapterKind::Direct { call: public6 },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "isPublicIp",
        kind: AdapterKind::Direct { call: public_ip },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "checkAllAddrs",
        kind: AdapterKind::Direct { call: check },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "evalHop",
        kind: AdapterKind::KnownDivergence {
            call: hop,
            relation: canonical_origin_redirect_decision,
            finding: "P9-DIV-SWA-A-01: Rust checks userinfo before cross-origin and downgrade conditions, while Lean checks it afterward",
            applies: userinfo_precedence_applies,
        },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "evalRedirectChain",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-web-scrape",
            item: "fetch_with_connector redirect loop",
            why: "The redirect loop and its check_redirect_count call are inside the private fetch_with_connector function, which is not exposed to the harness for synthetic redirect chains.",
        }),
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "evalSubresource",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-web-core",
            item: "proxy::handle and proxy::dial URL admission",
            why: "proxy::handle checks authority and userinfo inline; proxy::dial checks scheme and DNS inline before opening a socket. Neither private function can be forwarded from a sibling module without changing proxy.rs.",
        }),
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "checkPrivateAddrs",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-web-core",
            item: "transport::send_standalone",
            why: "transport::send_standalone selects the first address after an inline length check when private access is allowed; check_all_addrs instead rejects non-public addresses. A faithful synthetic hook requires extracting that check from transport.rs.",
        }),
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "evalPrivateHop",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-web-core",
            item: "transport::send_standalone",
            why: "transport::send_standalone performs URL and address checks inline for a single request; it exposes no synthetic private redirect hop. A faithful adapter requires changes outside this slice to transport.rs or its redirect caller.",
        }),
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "evalPrivateChain",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-web-core",
            item: "transport::send_standalone",
            why: "transport::send_standalone handles a single request and exposes neither its private address decision nor a synthetic redirect chain; faithful replay requires changes outside this slice to transport.rs or its redirect caller.",
        }),
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "evalPrivateSubresource",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-web-core",
            item: "proxy::handle",
            why: "proxy::handle and proxy::dial perform admission inline and have no private-access synthetic entry point; exposing those decisions requires changes to proxy.rs outside this slice.",
        }),
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "evalBackendRequest",
        kind: AdapterKind::Relational {
            call: backend_request,
            relation: backend_relation,
            why: "Compare backend admission and DNS pinning with no redirects or subresources; Rust distinguishes delegated-backend rejection from the model's generic rejection.",
        },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "sensitiveHeader",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "stripCrossOriginHeaders",
        }),
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.WebPublicIpGuard",
        function: "stripCrossOriginHeaders",
        kind: AdapterKind::Direct { call: strip },
    },
];

fn get<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn number(v: &Value, k: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(get(v, k)?).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn ip4(v: &Value) -> Result<Ipv4Addr, AdapterError> {
    let byte =
        |k| u8::try_from(number(v, k)?).map_err(|_| AdapterError::Decode(format!("invalid {k}")));
    Ok(Ipv4Addr::new(
        byte("a")?,
        byte("b")?,
        byte("c")?,
        byte("d")?,
    ))
}
fn ip6(v: &Value) -> Result<Ipv6Addr, AdapterError> {
    let word =
        |k| u16::try_from(number(v, k)?).map_err(|_| AdapterError::Decode(format!("invalid {k}")));
    Ok(Ipv6Addr::new(
        word("h0")?,
        word("h1")?,
        word("h2")?,
        word("h3")?,
        word("h4")?,
        word("h5")?,
        word("h6")?,
        word("h7")?,
    ))
}
fn ip(v: &Value) -> Result<IpAddr, AdapterError> {
    let data = get(get(v, "fields")?, "ip")?;
    match get(v, "kind")?.as_str() {
        Some("v4") => Ok(ip4(data)?.into()),
        Some("v6") => Ok(ip6(data)?.into()),
        _ => Err(AdapterError::Decode("ip kind".into())),
    }
}
fn enc4(v: Ipv4Addr) -> Value {
    let [a, b, c, d] = v.octets().map(|n| n.to_string());
    json!({"a":a,"b":b,"c":c,"d":d})
}
fn enc6(v: Ipv6Addr) -> Value {
    let [h0, h1, h2, h3, h4, h5, h6, h7] = v.segments().map(|n| n.to_string());
    json!({"h0":h0,"h1":h1,"h2":h2,"h3":h3,"h4":h4,"h5":h5,"h6":h6,"h7":h7})
}
fn public4(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(ssrf::is_public_ipv4(ip4(get(v, "ip")?)?)))
}
fn public6(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(ssrf::is_public_ipv6(ip6(get(v, "v")?)?)))
}
fn public_ip(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(ssrf::is_public_ip(ip(get(v, "a")?)?)))
}
fn mapped(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(ip6(get(v, "v")?)?.to_ipv4_mapped().is_some()))
}
fn extract(v: &Value) -> Result<Value, AdapterError> {
    let addr = ip6(get(v, "v")?)?;
    let segments = addr.segments();
    let mapped = Ipv6Addr::new(0, 0, 0, 0, 0, 65535, segments[6], segments[7]);
    Ok(enc4(mapped.to_ipv4_mapped().ok_or_else(|| {
        AdapterError::Rust("mapped address".into())
    })?))
}
fn make(v: &Value) -> Result<Value, AdapterError> {
    Ok(enc6(ip4(get(v, "v")?)?.to_ipv6_mapped()))
}
fn check(v: &Value) -> Result<Value, AdapterError> {
    let values = get(v, "addrs")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("addrs".into()))?;
    let ips = values.iter().map(ip).collect::<Result<Vec<_>, _>>()?;
    Ok(match ssrf::check_all_addrs(&ips) {
        Ok(addr) => {
            let value = match addr {
                IpAddr::V4(addr) => json!({"kind":"v4","fields":{"ip":enc4(addr)}}),
                IpAddr::V6(addr) => json!({"kind":"v6","fields":{"ip":enc6(addr)}}),
            };
            json!({"kind":"ok","value":value})
        }
        Err(e) => {
            let kind = match e {
                ssrf::SsrfPolicyError::EmptyAddrs => "emptyAddrs",
                ssrf::SsrfPolicyError::TooManyAddrs => "tooManyAddrs",
                ssrf::SsrfPolicyError::NonPublic => "nonPublic",
                _ => return Err(AdapterError::Rust(format!("{e:?}"))),
            };
            json!({"kind":"error","error":{"kind":kind,"fields":{}}})
        }
    })
}

fn strip(v: &Value) -> Result<Value, AdapterError> {
    let same = get(v, "sameOrigin")?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("sameOrigin".into()))?;
    let pairs = get(v, "headers")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("headers".into()))?;
    let mut map = http::HeaderMap::new();
    let mut seen = std::collections::HashSet::new();
    for pair in pairs {
        let p = pair
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| AdapterError::Decode("header pair".into()))?;
        let name = p[0]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("header name".into()))?;
        let lowercase = name.to_ascii_lowercase();
        let key = match lowercase.as_str() {
            "authorization" => "authorization",
            "proxy-authorization" => "proxy-authorization",
            "cookie" => "cookie",
            "x-api-key" => "x-api-key",
            "referer" => "referer",
            "accept" => "accept",
            _ => return Err(AdapterError::Domain("header outside shared domain".into())),
        };
        if !seen.insert(key) {
            return Err(AdapterError::Domain("duplicate header".into()));
        }
        let value = p[1]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("header value".into()))?
            .parse()
            .map_err(|_| AdapterError::Domain("invalid header value".into()))?;
        map.insert(key, value);
    }
    ssrf::strip_cross_origin_headers(&mut map, same, false);
    Ok(Value::Array(
        pairs
            .iter()
            .filter(|pair| pair[0].as_str().is_some_and(|key| map.contains_key(key)))
            .cloned()
            .collect(),
    ))
}

fn userinfo_precedence_applies(v: &Value) -> bool {
    let h = &v["h"];
    let from = &h["fromOrigin"];
    let to = &h["toOrigin"];
    let mode = v["mode"]["kind"].as_str();
    h["hasUserinfo"] == true
        && mode != Some("rest")
        && ((mode == Some("fetchApiKeyed") && from != to)
            || (from["scheme"]["kind"] == "https" && to["scheme"]["kind"] == "http"))
}

fn canonical_origin_redirect_decision(v: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
        || (userinfo_precedence_applies(v)
            && actual == &json!({"kind":"error","error":{"kind":"userinfoForbidden","fields":{}}})
            && (expected == &json!({"kind":"error","error":{"kind":"httpsDowngrade","fields":{}}})
                || expected
                    == &json!({"kind":"error","error":{"kind":"crossOriginApiKeyRefused","fields":{}}})))
}
fn hop(v: &Value) -> Result<Value, AdapterError> {
    let mode = match get(get(v, "mode")?, "kind")?.as_str() {
        Some("strictPublicWeb") => ssrf::WebMode::StrictPublicWeb,
        Some("fetchHttp") => ssrf::WebMode::FetchHttp,
        Some("fetchApiKeyed") => ssrf::WebMode::FetchApiKeyed,
        Some("rest") => ssrf::WebMode::Rest,
        _ => return Err(AdapterError::Decode("mode".into())),
    };
    let hop = get(v, "h")?;
    let origin = |key| -> Result<(String, String, u64), AdapterError> {
        let o = get(hop, key)?;
        let scheme = get(get(o, "scheme")?, "kind")?
            .as_str()
            .ok_or_else(|| AdapterError::Decode("scheme".into()))?;
        if !["http", "https"].contains(&scheme) {
            return Err(AdapterError::Decode("scheme".into()));
        }
        let host = get(o, "host")?
            .as_str()
            .ok_or_else(|| AdapterError::Decode("host".into()))?;
        if !["a.example", "b.example", "example.com"].contains(&host) {
            return Err(AdapterError::Domain("noncanonical host".into()));
        }
        let port = number(o, "port")?;
        if port == 0 || port > 65535 {
            return Err(AdapterError::Domain("port".into()));
        }
        Ok((scheme.into(), host.into(), port))
    };
    let (fs, fh, fp) = origin("fromOrigin")?;
    let (ts, th, tp) = origin("toOrigin")?;
    let userinfo = get(hop, "hasUserinfo")?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("hasUserinfo".into()))?;
    let from = format!("{fs}://{fh}:{fp}/")
        .parse()
        .map_err(|_| AdapterError::Domain("from URL".into()))?;
    let to = format!("{ts}://{}{th}:{tp}/", if userinfo { "user@" } else { "" })
        .parse()
        .map_err(|_| AdapterError::Domain("to URL".into()))?;
    let addrs = get(hop, "resolvedAddrs")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("resolvedAddrs".into()))?
        .iter()
        .map(ip)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(match ssrf::check_redirect(mode, &from, &to, &addrs) {
        Ok(_) => json!({"kind":"ok","value":null}),
        Err(e) => {
            let kind = match e {
                ssrf::SsrfPolicyError::EmptyAddrs => "emptyAddrs",
                ssrf::SsrfPolicyError::TooManyAddrs => "tooManyAddrs",
                ssrf::SsrfPolicyError::NonPublic => "nonPublic",
                ssrf::SsrfPolicyError::RedirectRefused => "redirectRefused",
                ssrf::SsrfPolicyError::HttpsDowngrade => "httpsDowngrade",
                ssrf::SsrfPolicyError::UserinfoForbidden => "userinfoForbidden",
                ssrf::SsrfPolicyError::CrossOriginApiKeyRefused => "crossOriginApiKeyRefused",
                _ => return Err(AdapterError::Rust(format!("{e:?}"))),
            };
            json!({"kind":"error","error":{"kind":kind,"fields":{}}})
        }
    })
}

fn backend_request(v: &Value) -> Result<Value, AdapterError> {
    let ctx = get(v, "ctx")?;
    let (context, private) = match get(ctx, "kind")?.as_str() {
        Some("workflowPlugin") => (ssrf::ExecContext::WorkflowPlugin, false),
        Some("standaloneCli") => {
            let allow = get(get(ctx, "fields")?, "allowPrivate")?
                .as_bool()
                .ok_or_else(|| AdapterError::Decode("allowPrivate".into()))?;
            (
                ssrf::ExecContext::StandaloneCli {
                    allow_private: allow,
                },
                allow,
            )
        }
        _ => return Err(AdapterError::Decode("ctx".into())),
    };
    let backend_value = get(v, "backend")?;
    let backend = match get(backend_value, "kind")?.as_str() {
        Some("directHttp") => {
            if private {
                return Err(AdapterError::Domain(
                    "private transport is not exposed as an address policy".into(),
                ));
            }
            ssrf::BackendKind::DirectHttp
        }
        Some("localBrowser") => ssrf::BackendKind::LocalBrowser {
            guarded_proxy: get(get(backend_value, "fields")?, "guardedProxy")?
                .as_bool()
                .ok_or_else(|| AdapterError::Decode("guardedProxy".into()))?,
        },
        Some("hostedScraper") => ssrf::BackendKind::HostedScraper,
        _ => return Err(AdapterError::Decode("backend".into())),
    };
    for name in ["hops", "subresources"] {
        if !get(v, name)?
            .as_array()
            .ok_or_else(|| AdapterError::Decode(name.into()))?
            .is_empty()
        {
            return Err(AdapterError::Domain(
                "composite requests require empty hops and subresources".into(),
            ));
        }
    }
    let result = ssrf::check_backend(context, backend, false);
    if let Err(err) = result {
        let kind = match err {
            ssrf::SsrfPolicyError::UnguardableBackend => "unguardableBackend",
            ssrf::SsrfPolicyError::UnguardableDelegatedBackend => "unguardableDelegatedBackend",
            _ => return Err(AdapterError::Rust(format!("{err:?}"))),
        };
        return Ok(json!({"kind":"error","error":{"kind":kind,"fields":{}}}));
    }
    check(&json!({"addrs":get(v,"initialAddrs")?}))
}
fn backend_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    if actual == expected {
        return true;
    }
    input["ctx"]["kind"] == "workflowPlugin"
        && input["backend"]["kind"] == "hostedScraper"
        && actual
            == &json!({"kind":"error","error":{"kind":"unguardableDelegatedBackend","fields":{}}})
        && expected == &json!({"kind":"error","error":{"kind":"unguardableBackend","fields":{}}})
}

#[cfg(test)]
mod tests {
    #[test]
    fn replay_web_public_ip_guard() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.SocialWebApple.WebPublicIpGuard.jsonl");
        crate::vectors::replay_vectors(&path).expect("WebPublicIpGuard vectors must replay");
    }
}
