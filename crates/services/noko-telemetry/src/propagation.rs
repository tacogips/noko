use noko_redact::Redactor;
use std::collections::{BTreeMap, HashSet};

/// Validated inbound propagation headers, suitable for forwarding unchanged.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Propagation {
    traceparent: String,
    tracestate: Option<String>,
    baggage: Option<String>,
}
fn hex(s: &str) -> bool {
    s.bytes()
        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn token(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b))
}
fn printable(s: &str) -> bool {
    s.bytes().all(|b| (0x20..=0x7e).contains(&b))
}
fn valid_traceparent(s: &str) -> bool {
    if s.len() != 55 {
        return false;
    }
    let parts: Vec<_> = s.split('-').collect();
    parts.len() == 4
        && parts[0] == "00"
        && parts[1].len() == 32
        && hex(parts[1])
        && parts[1].bytes().any(|b| b != b'0')
        && parts[2].len() == 16
        && hex(parts[2])
        && parts[2].bytes().any(|b| b != b'0')
        && parts[3].len() == 2
        && hex(parts[3])
}
fn state_key(key: &str) -> bool {
    fn part(s: &str, max: usize, digit_first: bool) -> bool {
        !s.is_empty()
            && s.len() <= max
            && s.bytes()
                .next()
                .is_some_and(|c| c.is_ascii_lowercase() || (digit_first && c.is_ascii_digit()))
            && s.bytes()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || b"_-*/".contains(&c))
    }
    match key.split_once('@') {
        Some((tenant, system)) => part(tenant, 241, true) && part(system, 14, false),
        None => part(key, 256, false),
    }
}
fn baggage_value(value: &str) -> bool {
    let bytes = value.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let c = bytes[i];
        if !(0x21..=0x7e).contains(&c) || b"\",;\\".contains(&c) {
            return false;
        }
        if c == b'%' {
            if i + 2 >= bytes.len()
                || !bytes[i + 1].is_ascii_hexdigit()
                || !bytes[i + 2].is_ascii_hexdigit()
            {
                return false;
            }
            i += 2;
        }
        i += 1;
    }
    true
}
fn valid_tracestate(s: &str) -> bool {
    if s.is_empty() || s.len() > 512 || !printable(s) {
        return false;
    }
    let mut keys = HashSet::new();
    let entries: Vec<_> = s.split(',').collect();
    entries.len() <= 32
        && entries.into_iter().all(|entry| {
            let Some((key, value)) = entry.trim().split_once('=') else {
                return false;
            };
            state_key(key)
                && keys.insert(key)
                && !value.is_empty()
                && value.len() <= 256
                && !value.ends_with(' ')
                && value
                    .bytes()
                    .all(|c| (0x20..=0x7e).contains(&c) && c != b'=' && c != b',')
        })
}
fn valid_baggage(s: &str) -> bool {
    if s.is_empty() || s.len() > 8192 || !printable(s) {
        return false;
    }
    let mut keys = HashSet::new();
    let entries: Vec<_> = s.split(',').collect();
    entries.len() <= 64
        && entries.into_iter().all(|entry| {
            let mut sections = entry.trim().split(';');
            let Some((key, value)) = sections.next().and_then(|v| v.trim().split_once('=')) else {
                return false;
            };
            token(key)
                && keys.insert(key)
                && baggage_value(value)
                && sections.all(|p| {
                    let p = p.trim();
                    let (k, v) = p.split_once('=').map_or((p, None), |(k, v)| (k, Some(v)));
                    token(k) && v.is_none_or(baggage_value)
                })
        })
}
fn filter_header(value: &str, redactor: &Redactor) -> Option<String> {
    let retained = value
        .split(',')
        .map(str::trim)
        .filter(|member| safe_text(member, redactor))
        .collect::<Vec<_>>()
        .join(",");
    (!retained.is_empty()).then_some(retained)
}

fn safe_text(value: &str, redactor: &Redactor) -> bool {
    !crate::sensitive(value) && redactor.redact_str(value) == value
}

fn decode_baggage_value(value: &str) -> Option<String> {
    fn nibble(byte: u8) -> Option<u8> {
        match byte {
            b'0'..=b'9' => Some(byte - b'0'),
            b'A'..=b'F' => Some(byte - b'A' + 10),
            b'a'..=b'f' => Some(byte - b'a' + 10),
            _ => None,
        }
    }
    // W3C baggage values use percent-encoded UTF-8. Plus signs remain literal,
    // and each input octet is consumed once.
    let mut encoded = value.bytes();
    let mut bytes = Vec::with_capacity(value.len());
    while let Some(byte) = encoded.next() {
        bytes.push(if byte == b'%' {
            (nibble(encoded.next()?)? << 4) | nibble(encoded.next()?)?
        } else {
            byte
        });
    }
    // Drop ambiguous members before forwarding their original bytes.
    let decoded = String::from_utf8(bytes).ok()?;
    (!decoded.chars().any(char::is_control)).then_some(decoded)
}

fn filter_baggage(value: &str, redactor: &Redactor) -> Option<String> {
    let retained = value
        .split(',')
        .filter(|entry| {
            let member = entry.trim();
            safe_text(member, redactor)
                && member
                    .split(';')
                    .filter_map(|part| part.split_once('=').map(|(_, value)| value.trim()))
                    .filter(|value| value.contains('%'))
                    .all(|value| {
                        decode_baggage_value(value)
                            .is_some_and(|decoded| safe_text(&decoded, redactor))
                    })
        })
        .collect::<Vec<_>>()
        .join(",");
    (!retained.is_empty()).then_some(retained)
}
impl Propagation {
    /// Parse and validate headers. A missing or malformed parent invalidates the context.
    pub fn parse(
        traceparent: &str,
        tracestate: Option<&str>,
        baggage: Option<&str>,
    ) -> Result<Self, &'static str> {
        Self::parse_with_redactor(traceparent, tracestate, baggage, &Redactor::new())
    }
    /// Parse headers with the host's registered secret policy before retaining state.
    pub fn parse_with_redactor(
        traceparent: &str,
        tracestate: Option<&str>,
        baggage: Option<&str>,
        redactor: &Redactor,
    ) -> Result<Self, &'static str> {
        if !valid_traceparent(traceparent) {
            return Err("invalid traceparent");
        }
        if tracestate.is_some_and(|s| !valid_tracestate(s)) {
            return Err("invalid tracestate");
        }
        if baggage.is_some_and(|s| !valid_baggage(s)) {
            return Err("invalid baggage");
        }
        Ok(Self {
            traceparent: traceparent.into(),
            tracestate: tracestate.and_then(|value| filter_header(value, redactor)),
            baggage: baggage.and_then(|value| filter_baggage(value, redactor)),
        })
    }
    pub(crate) fn sanitize(&mut self, redactor: &Redactor) {
        self.tracestate = self
            .tracestate
            .as_deref()
            .and_then(|value| filter_header(value, redactor));
        self.baggage = self
            .baggage
            .as_deref()
            .and_then(|value| filter_baggage(value, redactor));
    }
    pub(crate) fn local() -> Self {
        use opentelemetry_sdk::trace::{IdGenerator, RandomIdGenerator};
        let ids = RandomIdGenerator::default();
        Self {
            traceparent: format!("00-{}-{}-01", ids.new_trace_id(), ids.new_span_id()),
            tracestate: None,
            baggage: None,
        }
    }
    pub(crate) fn span_context(&self) -> opentelemetry::trace::SpanContext {
        use opentelemetry::trace::{SpanContext, SpanId, TraceFlags, TraceId, TraceState};
        let trace = TraceId::from_hex(&self.traceparent[3..35]).unwrap_or(TraceId::INVALID);
        let span = SpanId::from_hex(&self.traceparent[36..52]).unwrap_or(SpanId::INVALID);
        let flags = u8::from_str_radix(&self.traceparent[53..55], 16).unwrap_or(0);
        SpanContext::new(
            trace,
            span,
            TraceFlags::new(flags),
            true,
            self.tracestate
                .as_deref()
                .and_then(|s| s.parse::<TraceState>().ok())
                .unwrap_or_default(),
        )
    }
    pub(crate) fn child(&self) -> Self {
        use opentelemetry_sdk::trace::{IdGenerator, RandomIdGenerator};
        let id = RandomIdGenerator::default().new_span_id();
        Self {
            traceparent: format!(
                "00-{}-{}-{}",
                &self.traceparent[3..35],
                id,
                &self.traceparent[53..55]
            ),
            tracestate: self.tracestate.clone(),
            baggage: self.baggage.clone(),
        }
    }
    /// Export validated headers for the transport adapter.
    pub fn headers(&self) -> BTreeMap<String, String> {
        let mut headers = BTreeMap::from([("traceparent".into(), self.traceparent.clone())]);
        if let Some(value) = &self.tracestate {
            headers.insert("tracestate".into(), value.clone());
        }
        if let Some(value) = &self.baggage {
            headers.insert("baggage".into(), value.clone());
        }
        headers
    }
}
