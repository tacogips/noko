//! IPv4, IPv6, and IPv4-mapped address classification inputs.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn input4(octets: [u8; 4]) -> Value {
    let [a, b, c, d] = octets.map(|n| n.to_string());
    json!({"ip":{"kind":"v4","fields":{"addr":{"a":a,"b":b,"c":c,"d":d}}}})
}
fn input6(segments: [u16; 8]) -> Value {
    let [a, b, c, d, e, f, g, h] = segments.map(|n| n.to_string());
    json!({"ip":{"kind":"v6","fields":{"addr":{"a":a,"b":b,"c":c,"d":d,"e":e,"f":f,"g":g,"h":h}}}})
}
fn mapped(octets: [u8; 4]) -> Value {
    let [a, b, c, d] = octets;
    input6([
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
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "hasDtdMarker" || function == "validateXmlHasNoDtd" {
        let mut tokens = vec![
            "".to_string(),
            "DTD".into(),
            "dtd".into(),
            "xDTD".into(),
            "<rss/>".into(),
        ];
        for marker in [
            "<!DOCTYPE",
            "<!ENTITY",
            "<!ELEMENT",
            "<!ATTLIST",
            "<!NOTATION",
        ] {
            let mixed: String = marker
                .chars()
                .enumerate()
                .map(|(i, c)| {
                    if i % 2 == 0 {
                        c.to_ascii_lowercase()
                    } else {
                        c
                    }
                })
                .collect();
            tokens.extend([
                marker.to_string(),
                marker.to_ascii_lowercase(),
                mixed,
                marker[..marker.len() - 1].to_string(),
                format!("prefix{marker}suffix"),
            ]);
        }
        return tokens
            .into_iter()
            .map(|token| {
                if function == "hasDtdMarker" {
                    json!({"token": token})
                } else {
                    json!({"tokens": ["<rss>", token, "</rss>"]})
                }
            })
            .chain((function == "validateXmlHasNoDtd").then(|| json!({"tokens": []})))
            .collect();
    }
    if function == "checkResolvedAddrs" {
        let mut result = vec![json!({"addrs": []})];
        for v in boundaries("isPublicIp") {
            result.push(json!({"addrs": [v["ip"]]}));
        }
        let public = input4([8, 8, 8, 8])["ip"].clone();
        let private = input4([10, 0, 0, 1])["ip"].clone();
        result.push(json!({"addrs": [public, private]}));
        for n in [127, 128, 129] {
            result.push(json!({"addrs": vec![public.clone(); n]}));
        }
        return result;
    }
    if function != "isPublicIp" {
        return vec![];
    }
    let mut values = vec![];
    for a in [
        0, 1, 9, 10, 11, 100, 127, 169, 172, 192, 198, 203, 223, 224, 255,
    ] {
        for b in [0, 15, 16, 31, 32, 63, 64, 127, 128, 168, 254] {
            values.push(input4([a, b, 0, 1]));
        }
    }
    for d in [8, 9, 10, 11] {
        values.push(input4([192, 0, 0, d]));
    }
    for octets in [
        [192, 0, 1, 255],
        [192, 0, 2, 0],
        [192, 0, 2, 255],
        [192, 0, 3, 0],
        [192, 88, 98, 255],
        [192, 88, 99, 0],
        [192, 88, 99, 255],
        [192, 88, 100, 0],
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
    ] {
        values.push(input4(octets));
        values.push(mapped(octets));
    }
    for a in [
        0, 0x1fff, 0x2000, 0x2001, 0x2002, 0x2003, 0x3fef, 0x3ff0, 0x3fff, 0x4000,
    ] {
        for b in [0, 0x1ff, 0x200, 0xdb8, 0xdb9, 0xffff] {
            values.push(input6([a, b, 0, 0, 0, 0, 0, 1]));
        }
    }
    values.extend(
        [[8, 8, 8, 8], [10, 0, 0, 1], [192, 0, 0, 9]]
            .into_iter()
            .map(mapped),
    );
    values
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "hasDtdMarker" || function == "validateXmlHasNoDtd" {
        let single = function == "hasDtdMarker";
        return Some(
            (any::<u32>(), 0u8..10)
                .prop_map(move |(n, kind)| {
                    let token = match kind {
                        0 => "DTD".to_string(),
                        1 => format!("x{n}<!DOCTYPE"),
                        2 => format!("x{n}<!entity"),
                        3 => format!("x{n}<!ELEMENT"),
                        4 => format!("x{n}<!attlist"),
                        5 => format!("x{n}<!NOTATION"),
                        6 => format!("DTD{n}"),
                        7 => format!("x{n}<!DOCTYP"),
                        8 => format!("x{n}<!ELEMENTS"),
                        _ => format!("<rss>{n}</rss>"),
                    };
                    if single {
                        json!({"token": token})
                    } else {
                        json!({"tokens": ["<rss>", token, "</rss>"]})
                    }
                })
                .boxed(),
        );
    }
    if function == "checkResolvedAddrs" {
        let ip = prop_oneof![
            any::<[u8; 4]>().prop_map(input4),
            any::<[u16; 8]>().prop_map(input6),
            any::<[u8; 4]>().prop_map(mapped)
        ];
        return Some(proptest::collection::vec(ip, 0..5)
            .prop_map(|ips| json!({"addrs": ips.into_iter().map(|ip| ip["ip"].clone()).collect::<Vec<_>>()})).boxed());
    }
    if function != "isPublicIp" {
        return None;
    }
    Some(
        prop_oneof![
            any::<[u8; 4]>().prop_map(input4),
            any::<[u16; 8]>().prop_map(input6),
            any::<[u8; 4]>().prop_map(mapped),
            (0x1ff0u16..0x4010, any::<u16>(), any::<[u16; 6]>()).prop_map(|(a, b, rest)| input6([
                a, b, rest[0], rest[1], rest[2], rest[3], rest[4], rest[5]
            ])),
        ]
        .boxed(),
    )
}
pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_function: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.PublicWebPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
