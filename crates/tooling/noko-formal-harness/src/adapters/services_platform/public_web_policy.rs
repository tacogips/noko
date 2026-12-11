use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use serde_json::{Value, json};

macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: "Services.PublicWebPolicy",
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! hook {
    ($name:literal, $crate_name:literal, $item:literal, $why:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: $crate_name,
                item: $item,
                why: $why,
            })
        )
    };
}
macro_rules! helper {
    ($name:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::ModelHelper {
                covered_by: "isPublicIp"
            })
        )
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    hook!(
        "consumeContinuation",
        "noko-publicweb",
        "browser::hops::Mediator::route_hop",
        "browser::hops::Mediator::route_hop: removes a stored pending continuation, validates request identity, and advances a live hop session; a pure state transition requires separating pending-state mutation and transport effects."
    ),
    hook!(
        "stepRedirect",
        "noko-publicweb",
        "transport::hop::HopSession::send",
        "transport::hop::HopSession::send, admit, and redirect_input: the pure redirect parser does not implement the modeled hop counter, URL-policy result, resolved addresses, and pinned peer. Those checks are combined with asynchronous resolution, budgets, and transport; exposing the complete model transition requires separating the decision from effects."
    ),
    hook!(
        "allowBrowserEgress",
        "noko-publicweb",
        "noko_publicweb::browser::confined::ConfinedBrowserBridge::render_inner",
        "noko_publicweb::browser::confined::ConfinedBrowserBridge::render_inner routes browser requests through browser::hops::Mediator::route_hop inside an asynchronous confined browser lifecycle. A pure egress decision requires separating namespace, hop state, URL, budget and transport effects."
    ),
    entry!(
        "checkResolvedAddrs",
        AdapterKind::Direct {
            call: check_resolved_addrs
        }
    ),
    entry!("isPublicIp", AdapterKind::Direct { call: is_public_ip }),
    entry!(
        "hasDtdMarker",
        AdapterKind::KnownDivergence {
            call: has_dtd_marker,
            relation: dtd_divergence,
            applies: extra_dtd_marker,
            finding: "P9-DIV-PUBLICWEB-DTD: Lean also rejects the bare model token DTD (not XML syntax); validate_feed_xml rejects every markup declaration (DOCTYPE, ENTITY, ELEMENT, ATTLIST, NOTATION) since D-P9-WEB-DTD"
        }
    ),
    entry!(
        "validateXmlHasNoDtd",
        AdapterKind::KnownDivergence {
            call: validate_xml,
            relation: dtd_divergence,
            applies: extra_dtd_marker,
            finding: "P9-DIV-PUBLICWEB-DTD: Lean also rejects the bare model token DTD (not XML syntax); validate_feed_xml rejects every markup declaration (DOCTYPE, ENTITY, ELEMENT, ATTLIST, NOTATION) since D-P9-WEB-DTD"
        }
    ),
    helper!("isPublicIpv4"),
    helper!("isPublicIpv6"),
    helper!("isMapped"),
    helper!("mappedIpv4"),
    helper!("ipv4Mapped"),
];

fn xml_tokens(args: &Value) -> Result<Vec<&str>, AdapterError> {
    if let Some(token) = args.get("token").and_then(Value::as_str) {
        return Ok(vec![token]);
    }
    args.get("tokens")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("tokens".into()))?
        .iter()
        .map(|v| {
            v.as_str()
                .ok_or_else(|| AdapterError::Decode("token".into()))
        })
        .collect()
}

fn validate_xml(args: &Value) -> Result<Value, AdapterError> {
    let tokens = xml_tokens(args)?;
    Ok(json!(
        noko_plugin_web_strategy::validate_feed_xml(&tokens.join("\n")).is_ok()
    ))
}

fn has_dtd_marker(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(!validate_xml(args)?.as_bool().ok_or_else(|| {
        AdapterError::Rust("invalid validation result".into())
    })?))
}

fn extra_dtd_marker(args: &Value) -> bool {
    let Ok(tokens) = xml_tokens(args) else {
        return false;
    };
    let mut extra = false;
    for token in tokens {
        let upper = token.to_ascii_uppercase();
        if [
            "<!DOCTYPE",
            "<!ENTITY",
            "<!ELEMENT",
            "<!ATTLIST",
            "<!NOTATION",
        ]
        .iter()
        .any(|marker| upper.contains(marker))
        {
            return false;
        }
        extra |= token == "DTD";
    }
    extra
}

fn dtd_divergence(args: &Value, actual: &Value, expected: &Value) -> bool {
    if args.get("token").is_some() {
        *actual == json!(false) && *expected == json!(true)
    } else {
        *actual == json!(true) && *expected == json!(false)
    }
}

fn is_public_ip(args: &Value) -> Result<Value, AdapterError> {
    let ip = args
        .get("ip")
        .ok_or_else(|| AdapterError::Decode("missing ip".into()))?;
    Ok(json!(noko_publicweb::address::is_public_ip(decode_ip(ip)?)))
}

fn decode_ip(ip: &Value) -> Result<IpAddr, AdapterError> {
    let kind = ip
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing ip kind".into()))?;
    let address = ip
        .get("fields")
        .and_then(|v| v.get("addr"))
        .ok_or_else(|| AdapterError::Decode("missing ip address".into()))?;
    let word = |name: &str| -> Result<u16, AdapterError> {
        let v = address
            .get(name)
            .ok_or_else(|| AdapterError::Decode(format!("missing {name}")))?;
        let n = crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))?;
        u16::try_from(n).map_err(|_| AdapterError::Decode(format!("invalid {name}")))
    };
    let ip = match kind {
        "v4" => {
            let byte = |name| {
                u8::try_from(word(name)?)
                    .map_err(|_| AdapterError::Decode(format!("invalid {name}")))
            };
            IpAddr::V4(Ipv4Addr::new(
                byte("a")?,
                byte("b")?,
                byte("c")?,
                byte("d")?,
            ))
        }
        "v6" => IpAddr::V6(Ipv6Addr::new(
            word("a")?,
            word("b")?,
            word("c")?,
            word("d")?,
            word("e")?,
            word("f")?,
            word("g")?,
            word("h")?,
        )),
        _ => return Err(AdapterError::Decode("unknown ip kind".into())),
    };
    Ok(ip)
}

struct FakeResolver(Vec<IpAddr>);

impl noko_publicweb::dns::Resolver for FakeResolver {
    fn lookup(
        &self,
        _host: String,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = std::io::Result<Vec<IpAddr>>> + Send>>
    {
        let answers = self.0.clone();
        Box::pin(async move { Ok(answers) })
    }
}

fn check_resolved_addrs(args: &Value) -> Result<Value, AdapterError> {
    use noko_publicweb::dns::{ResolveError, ResolverService};
    let inputs = args["addrs"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("addrs".into()))?;
    let addresses = inputs
        .iter()
        .map(decode_ip)
        .collect::<Result<Vec<_>, _>>()?;
    let first = addresses.first().copied();
    let service = ResolverService::new(FakeResolver(addresses));
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = runtime.block_on(async {
        service
            .resolve(
                "https://example.com/",
                &[],
                tokio::time::Instant::now() + std::time::Duration::from_secs(5),
                &tokio_util::sync::CancellationToken::new(),
            )
            .await
    });
    match result {
        Ok(addr) if Some(addr.ip()) == first && addr.port() == 443 => {
            Ok(json!({"kind":"ok", "value": inputs[0]}))
        }
        Ok(_) => Err(AdapterError::Rust(
            "resolver pinned an unexpected address".into(),
        )),
        // Rust uses one error for both cases; Lean's text is reconstructed from input.
        Err(ResolveError::BlockedDestination) => Ok(
            json!({"kind":"error", "error": if inputs.is_empty() { "empty DNS answer" } else { "unsafe DNS answer" }}),
        ),
        Err(e) => Err(AdapterError::Rust(format!("resolver: {e:?}"))),
    }
}
