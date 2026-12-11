#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use ring::{digest, hmac};
use subtle::ConstantTimeEq;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PayloadPolicy {
    UnsignedPayload,
    Sha256Hex64(String),
    Streaming,
    Other(String),
}

impl PayloadPolicy {
    #[must_use]
    pub fn parse(value: &str) -> Self {
        if value == "UNSIGNED-PAYLOAD" {
            Self::UnsignedPayload
        } else if value.starts_with("STREAMING-") {
            Self::Streaming
        } else if value.len() == 64
            && value
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            Self::Sha256Hex64(value.to_owned())
        } else {
            Self::Other(value.to_owned())
        }
    }
}

#[derive(Clone, Debug, thiserror::Error, PartialEq, Eq)]
pub enum SigV4Error {
    #[error("invalid payload policy")]
    InvalidPayloadPolicy,
    #[error("request time is outside the permitted window")]
    InvalidTime,
    #[error("unaccepted signing region")]
    InvalidRegion,
    #[error("invalid signature")]
    InvalidSignature,
    #[error("invalid percent encoding")]
    InvalidEncoding,
}

pub fn verify_sigv4_policy(
    skew_abs_secs: u64,
    presigned_ttl_secs: Option<u64>,
    region: &str,
    accepted_regions: &[String],
    payload: &PayloadPolicy,
) -> Result<(), SigV4Error> {
    if skew_abs_secs > 900 || presigned_ttl_secs.is_some_and(|ttl| ttl > 604_800) {
        return Err(SigV4Error::InvalidTime);
    }
    if !accepted_regions.iter().any(|accepted| accepted == region) {
        return Err(SigV4Error::InvalidRegion);
    }
    match payload {
        PayloadPolicy::UnsignedPayload => Ok(()),
        PayloadPolicy::Sha256Hex64(value)
            if matches!(PayloadPolicy::parse(value), PayloadPolicy::Sha256Hex64(_)) =>
        {
            Ok(())
        }
        _ => Err(SigV4Error::InvalidPayloadPolicy),
    }
}

/// URI bytes as received, without path normalization.
#[derive(Clone, Copy, Debug)]
pub struct RawPath<'a>(pub &'a str);
#[derive(Clone, Copy, Debug)]
pub struct RawQuery<'a>(pub &'a str);

fn encode(raw: &str, slash: bool) -> Result<String, SigV4Error> {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::new();
    let bytes = raw.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'%' {
            if i + 2 >= bytes.len()
                || !bytes[i + 1].is_ascii_hexdigit()
                || !bytes[i + 2].is_ascii_hexdigit()
            {
                return Err(SigV4Error::InvalidEncoding);
            }
            out.push('%');
            out.push(char::from(bytes[i + 1].to_ascii_uppercase()));
            out.push(char::from(bytes[i + 2].to_ascii_uppercase()));
            i += 3;
            continue;
        }
        if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) || (slash && b == b'/') {
            out.push(char::from(b));
        } else {
            out.push('%');
            out.push(char::from(HEX[usize::from(b >> 4)]));
            out.push(char::from(HEX[usize::from(b & 15)]));
        }
        i += 1;
    }
    Ok(out)
}

impl RawPath<'_> {
    pub fn canonicalize(self) -> Result<String, SigV4Error> {
        if self.0.is_empty() {
            Ok("/".into())
        } else {
            encode(self.0, true)
        }
    }
}
impl RawQuery<'_> {
    pub fn canonicalize(self) -> Result<String, SigV4Error> {
        if self.0.is_empty() {
            return Ok(String::new());
        }
        let mut pairs = self
            .0
            .split('&')
            .map(|pair| {
                let (name, value) = pair.split_once('=').unwrap_or((pair, ""));
                Ok((encode(name, false)?, encode(value, false)?))
            })
            .collect::<Result<Vec<_>, SigV4Error>>()?;
        pairs.sort();
        Ok(pairs
            .into_iter()
            .map(|(name, value)| format!("{name}={value}"))
            .collect::<Vec<_>>()
            .join("&"))
    }
}

fn mac(key: &[u8], value: &[u8]) -> Vec<u8> {
    hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), value)
        .as_ref()
        .to_vec()
}

/// Compute the AWS signing key for a date, region and service.
#[must_use]
pub fn signing_key(secret: &[u8], date: &str, region: &str, service: &str) -> Vec<u8> {
    let mut initial = b"AWS4".to_vec();
    initial.extend_from_slice(secret);
    let date_key = mac(&initial, date.as_bytes());
    let region_key = mac(&date_key, region.as_bytes());
    let service_key = mac(&region_key, service.as_bytes());
    mac(&service_key, b"aws4_request")
}

#[must_use]
pub fn sha256_hex(data: &[u8]) -> String {
    digest::digest(&digest::SHA256, data)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

#[must_use]
pub fn sign_string(key: &[u8], string_to_sign: &str) -> String {
    mac(key, string_to_sign.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn verify_signature(expected: &str, supplied: &str) -> Result<(), SigV4Error> {
    if bool::from(expected.as_bytes().ct_eq(supplied.as_bytes())) {
        Ok(())
    } else {
        Err(SigV4Error::InvalidSignature)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn streaming_is_always_denied(skew in 0u64..=900, ttl in 0u64..=604_800) {
            prop_assert_eq!(verify_sigv4_policy(skew, Some(ttl), "us-east-1", &["us-east-1".into()], &PayloadPolicy::Streaming), Err(SigV4Error::InvalidPayloadPolicy));
        }
    }
    #[test]
    fn policy_bounds_and_signature_tampering() {
        let regions = vec!["us-east-1".to_owned()];
        let payload = PayloadPolicy::UnsignedPayload;
        assert!(verify_sigv4_policy(901, None, "us-east-1", &regions, &payload).is_err());
        assert!(verify_sigv4_policy(0, Some(604_801), "us-east-1", &regions, &payload).is_err());
        assert!(verify_sigv4_policy(0, None, "other", &regions, &payload).is_err());
        let sig = sign_string(
            &signing_key(b"secret", "20200101", "us-east-1", "s3"),
            "test",
        );
        assert!(verify_signature(&sig, &sig).is_ok());
        let replacement = if sig.starts_with('0') { '1' } else { '0' };
        assert!(verify_signature(&sig, &format!("{replacement}{}", &sig[1..])).is_err());
    }
    #[test]
    fn raw_path_does_not_normalize() {
        assert_eq!(
            RawPath("/a/%2f/../b").canonicalize().unwrap(),
            "/a/%2F/../b"
        );
        assert_eq!(RawQuery("z=2&a=1").canonicalize().unwrap(), "a=1&z=2");
    }
}

/// A request's raw target and headers; header names are compared case-insensitively.
#[derive(Clone, Debug)]
pub struct SigningRequest {
    pub method: String,
    pub raw_path: String,
    pub raw_query: String,
    pub headers: Vec<(String, String)>,
}

fn header<'a>(request: &'a SigningRequest, name: &str) -> Result<&'a str, SigV4Error> {
    let mut values = request
        .headers
        .iter()
        .filter(|(key, _)| key.eq_ignore_ascii_case(name));
    let value = values.next().ok_or(SigV4Error::InvalidSignature)?;
    if values.next().is_some() {
        return Err(SigV4Error::InvalidSignature);
    }
    Ok(&value.1)
}

fn canonical_request(
    request: &SigningRequest,
    names: &[&str],
    payload: &str,
) -> Result<String, SigV4Error> {
    if names.is_empty() || !names.contains(&"host") || names.windows(2).any(|w| w[0] >= w[1]) {
        return Err(SigV4Error::InvalidSignature);
    }
    let mut canonical_headers = String::new();
    for name in names {
        if name.is_empty()
            || !name
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        {
            return Err(SigV4Error::InvalidSignature);
        }
        let value = header(request, name)?;
        canonical_headers.push_str(name);
        canonical_headers.push(':');
        canonical_headers.push_str(&value.split_ascii_whitespace().collect::<Vec<_>>().join(" "));
        canonical_headers.push('\n');
    }
    Ok(format!(
        "{}\n{}\n{}\n{}\n{}\n{}",
        request.method,
        RawPath(&request.raw_path).canonicalize()?,
        RawQuery(&request.raw_query).canonicalize()?,
        canonical_headers,
        names.join(";"),
        payload
    ))
}

fn parse_timestamp(value: &str) -> Result<chrono::DateTime<chrono::Utc>, SigV4Error> {
    let parsed = chrono::NaiveDateTime::parse_from_str(value, "%Y%m%dT%H%M%SZ")
        .map_err(|_| SigV4Error::InvalidTime)?;
    Ok(parsed.and_utc())
}

fn request_signature(
    request: &SigningRequest,
    secret: &[u8],
    date: &str,
    timestamp: &str,
    region: &str,
    names: &[&str],
    payload: &str,
) -> Result<String, SigV4Error> {
    if timestamp.len() != 16 || !timestamp.starts_with(date) {
        return Err(SigV4Error::InvalidTime);
    }
    parse_timestamp(timestamp)?;
    let scope = format!("{date}/{region}/s3/aws4_request");
    let canonical = canonical_request(request, names, payload)?;
    let string = format!(
        "AWS4-HMAC-SHA256\n{timestamp}\n{scope}\n{}",
        sha256_hex(canonical.as_bytes())
    );
    Ok(sign_string(
        &signing_key(secret, date, region, "s3"),
        &string,
    ))
}

/// Sign a request using the host, content hash and date headers already present.
pub fn sign_upstream_request(
    request: &SigningRequest,
    credentials: &noko_plugin_s3_core::UpstreamCredentials,
    region: &str,
) -> Result<String, SigV4Error> {
    let timestamp = header(request, "x-amz-date")?;
    let payload = header(request, "x-amz-content-sha256")?;
    if !matches!(
        PayloadPolicy::parse(payload),
        PayloadPolicy::UnsignedPayload | PayloadPolicy::Sha256Hex64(_)
    ) {
        return Err(SigV4Error::InvalidPayloadPolicy);
    }
    let date = timestamp.get(..8).ok_or(SigV4Error::InvalidTime)?;
    let names = ["host", "x-amz-content-sha256", "x-amz-date"];
    let signature = request_signature(
        request,
        credentials.secret_access_key.expose(),
        date,
        timestamp,
        region,
        &names,
        payload,
    )?;
    Ok(format!(
        "AWS4-HMAC-SHA256 Credential={}/{date}/{region}/s3/aws4_request, SignedHeaders={}, Signature={signature}",
        credentials.access_key_id,
        names.join(";")
    ))
}

/// Verify the Authorization header against an explicitly selected inbound credential.
pub fn verify_inbound_header(
    request: &SigningRequest,
    credential: &noko_plugin_s3_core::InboundCredential,
    accepted_regions: &[String],
    now: chrono::DateTime<chrono::Utc>,
) -> Result<(), SigV4Error> {
    let auth = header(request, "authorization")?
        .strip_prefix("AWS4-HMAC-SHA256 ")
        .ok_or(SigV4Error::InvalidSignature)?;
    let mut fields = std::collections::BTreeMap::new();
    for part in auth.split(',') {
        let (name, value) = part
            .trim()
            .split_once('=')
            .ok_or(SigV4Error::InvalidSignature)?;
        if fields.insert(name, value).is_some() {
            return Err(SigV4Error::InvalidSignature);
        }
    }
    if fields.len() != 3 {
        return Err(SigV4Error::InvalidSignature);
    }
    let scope = fields
        .get("Credential")
        .ok_or(SigV4Error::InvalidSignature)?
        .split('/')
        .collect::<Vec<_>>();
    if scope.len() != 5
        || scope[0] != credential.access_key_id
        || scope[3] != "s3"
        || scope[4] != "aws4_request"
    {
        return Err(SigV4Error::InvalidSignature);
    }
    let names = fields
        .get("SignedHeaders")
        .ok_or(SigV4Error::InvalidSignature)?
        .split(';')
        .collect::<Vec<_>>();
    if !names.contains(&"x-amz-date") || !names.contains(&"x-amz-content-sha256") {
        return Err(SigV4Error::InvalidSignature);
    }
    let timestamp = header(request, "x-amz-date")?;
    let payload = header(request, "x-amz-content-sha256")?;
    let skew = now
        .signed_duration_since(parse_timestamp(timestamp)?)
        .num_seconds()
        .unsigned_abs();
    verify_sigv4_policy(
        skew,
        None,
        scope[2],
        accepted_regions,
        &PayloadPolicy::parse(payload),
    )?;
    let expected = request_signature(
        request,
        credential.secret_access_key.expose(),
        scope[1],
        timestamp,
        scope[2],
        &names,
        payload,
    )?;
    verify_signature(
        &expected,
        fields
            .get("Signature")
            .ok_or(SigV4Error::InvalidSignature)?,
    )
}

#[cfg(test)]
mod request_tests {
    use super::*;
    use noko_plugin_s3_core::{InboundCredential, PrincipalId, SecretBytes, UpstreamCredentials};
    #[test]
    fn signer_and_header_verifier_roundtrip_and_reject_tampering() {
        let credentials = UpstreamCredentials {
            access_key_id: "id".into(),
            secret_access_key: SecretBytes::new(b"a sufficiently long secret".to_vec()),
        };
        let inbound = InboundCredential {
            access_key_id: credentials.access_key_id.clone(),
            secret_access_key: credentials.secret_access_key.clone(),
            principal_id: PrincipalId::parse("principal").unwrap(),
        };
        let mut request = SigningRequest {
            method: "GET".into(),
            raw_path: "/a%2Fb".into(),
            raw_query: "a=1".into(),
            headers: vec![
                ("host".into(), "example.test".into()),
                ("x-amz-date".into(), "20200101T000000Z".into()),
                ("x-amz-content-sha256".into(), "UNSIGNED-PAYLOAD".into()),
            ],
        };
        let authorization = sign_upstream_request(&request, &credentials, "us-east-1").unwrap();
        request
            .headers
            .push(("authorization".into(), authorization));
        let now = parse_timestamp("20200101T000000Z").unwrap();
        assert!(verify_inbound_header(&request, &inbound, &["us-east-1".into()], now).is_ok());
        request.raw_query.push('x');
        assert!(verify_inbound_header(&request, &inbound, &["us-east-1".into()], now).is_err());
    }
}

/// Verify a presigned URL against an explicitly selected inbound credential.
pub fn verify_inbound_presigned(
    request: &SigningRequest,
    credential: &noko_plugin_s3_core::InboundCredential,
    accepted_regions: &[String],
    now: chrono::DateTime<chrono::Utc>,
) -> Result<(), SigV4Error> {
    let mut params = std::collections::BTreeMap::new();
    let mut remaining = Vec::new();
    let mut query_payload = None;
    for raw in request.raw_query.split('&') {
        let (raw_name, raw_value) = raw.split_once('=').unwrap_or((raw, ""));
        // Reject malformed escapes before decoding, including in unsigned parameters.
        encode(raw_name, false)?;
        encode(raw_value, false)?;
        let decoded = form_urlencoded::parse(raw.as_bytes())
            .next()
            .ok_or(SigV4Error::InvalidSignature)?;
        if decoded.0.eq_ignore_ascii_case("x-amz-content-sha256")
            && query_payload.replace(decoded.1.to_string()).is_some()
        {
            return Err(SigV4Error::InvalidSignature);
        }
        if decoded.0.starts_with("X-Amz-") && (raw_name.contains('+') || raw_value.contains('+')) {
            return Err(SigV4Error::InvalidEncoding);
        }
        if decoded.0.starts_with("X-Amz-")
            && params
                .insert(decoded.0.to_string(), decoded.1.to_string())
                .is_some()
        {
            return Err(SigV4Error::InvalidSignature);
        }
        if decoded.0 != "X-Amz-Signature" {
            remaining.push(raw);
        }
    }
    let get = |name: &str| {
        params
            .get(name)
            .map(String::as_str)
            .ok_or(SigV4Error::InvalidSignature)
    };
    if get("X-Amz-Algorithm")? != "AWS4-HMAC-SHA256" {
        return Err(SigV4Error::InvalidSignature);
    }
    let scope = get("X-Amz-Credential")?.split('/').collect::<Vec<_>>();
    if scope.len() != 5
        || scope[0] != credential.access_key_id
        || scope[3] != "s3"
        || scope[4] != "aws4_request"
    {
        return Err(SigV4Error::InvalidSignature);
    }
    let timestamp = get("X-Amz-Date")?;
    let signed_at = parse_timestamp(timestamp)?;
    let ttl = get("X-Amz-Expires")?
        .parse::<u64>()
        .map_err(|_| SigV4Error::InvalidTime)?;
    let elapsed = now.signed_duration_since(signed_at).num_seconds();
    if elapsed < -900
        || (elapsed >= 0 && u64::try_from(elapsed).map_err(|_| SigV4Error::InvalidTime)? > ttl)
    {
        return Err(SigV4Error::InvalidTime);
    }
    let names = get("X-Amz-SignedHeaders")?.split(';').collect::<Vec<_>>();
    let mut payload_headers = request
        .headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("x-amz-content-sha256"));
    let header_payload = payload_headers.next().map(|(_, value)| value.as_str());
    if payload_headers.next().is_some()
        || (header_payload.is_some() && !names.contains(&"x-amz-content-sha256"))
    {
        return Err(SigV4Error::InvalidSignature);
    }
    if let (Some(header), Some(query)) = (header_payload, query_payload.as_deref())
        && header != query
    {
        return Err(SigV4Error::InvalidPayloadPolicy);
    }
    let payload = header_payload
        .or(query_payload.as_deref())
        .unwrap_or("UNSIGNED-PAYLOAD");
    let future_skew = if elapsed < 0 {
        elapsed.unsigned_abs()
    } else {
        0
    };
    verify_sigv4_policy(
        future_skew,
        Some(ttl),
        scope[2],
        accepted_regions,
        &PayloadPolicy::parse(payload),
    )?;
    let mut canonical = request.clone();
    canonical.raw_query = remaining.join("&");
    let expected = request_signature(
        &canonical,
        credential.secret_access_key.expose(),
        scope[1],
        timestamp,
        scope[2],
        &names,
        payload,
    )?;
    verify_signature(&expected, get("X-Amz-Signature")?)
}

#[cfg(test)]
mod presigned_tests {
    use super::*;
    use noko_plugin_s3_core::{InboundCredential, PrincipalId, SecretBytes};

    #[test]
    fn presigned_roundtrip_tamper_and_expiry() {
        let credential = InboundCredential {
            access_key_id: "id".into(),
            secret_access_key: SecretBytes::new(b"a sufficiently long secret".to_vec()),
            principal_id: PrincipalId::parse("principal").unwrap(),
        };
        let mut request = SigningRequest { method: "GET".into(), raw_path: "/object".into(), raw_query: "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=id%2F20200101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20200101T000000Z&X-Amz-Expires=30&X-Amz-SignedHeaders=host".into(), headers: vec![("host".into(), "example.test".into())] };
        let signature = request_signature(
            &request,
            credential.secret_access_key.expose(),
            "20200101",
            "20200101T000000Z",
            "us-east-1",
            &["host"],
            "UNSIGNED-PAYLOAD",
        )
        .unwrap();
        request
            .raw_query
            .push_str(&format!("&X-Amz-Signature={signature}"));
        let now = parse_timestamp("20200101T000000Z").unwrap();
        let regions = vec!["us-east-1".into()];
        assert!(verify_inbound_presigned(&request, &credential, &regions, now).is_ok());
        assert!(
            verify_inbound_presigned(
                &request,
                &credential,
                &regions,
                now + chrono::Duration::seconds(31)
            )
            .is_err()
        );
        let mut streaming = request.clone();
        streaming
            .raw_query
            .push_str("&X-Amz-Content-Sha256=STREAMING-AWS4-HMAC-SHA256-PAYLOAD");
        assert_eq!(
            verify_inbound_presigned(&streaming, &credential, &regions, now),
            Err(SigV4Error::InvalidPayloadPolicy)
        );
        streaming = request.clone();
        streaming.headers.push((
            "x-amz-content-sha256".into(),
            "STREAMING-AWS4-HMAC-SHA256-PAYLOAD".into(),
        ));
        assert!(verify_inbound_presigned(&streaming, &credential, &regions, now).is_err());
        request.raw_path.push('x');
        assert!(verify_inbound_presigned(&request, &credential, &regions, now).is_err());
    }
    fn presigned_request(
        ttl: u64,
        signed_headers: &str,
        payload: &str,
    ) -> (SigningRequest, InboundCredential) {
        let credential = InboundCredential {
            access_key_id: "id".into(),
            secret_access_key: SecretBytes::new(b"a sufficiently long secret".to_vec()),
            principal_id: PrincipalId::parse("principal").unwrap(),
        };
        let mut request = SigningRequest {
            method: "GET".into(),
            raw_path: "/object".into(),
            raw_query: format!(
                "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=id%2F20200101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20200101T000000Z&X-Amz-Expires={ttl}&X-Amz-SignedHeaders={signed_headers}"
            ),
            headers: vec![("host".into(), "example.test".into())],
        };
        if signed_headers.contains("x-amz-content-sha256") {
            request
                .headers
                .push(("x-amz-content-sha256".into(), payload.into()));
        }
        let names: Vec<_> = signed_headers.split(';').collect();
        let signature = request_signature(
            &request,
            credential.secret_access_key.expose(),
            "20200101",
            "20200101T000000Z",
            "us-east-1",
            &names,
            payload,
        )
        .unwrap();
        request
            .raw_query
            .push_str(&format!("&X-Amz-Signature={signature}"));
        (request, credential)
    }

    #[test]
    fn presigned_lifetime_and_skew_are_independent() {
        let (request, credential) = presigned_request(3600, "host", "UNSIGNED-PAYLOAD");
        let now = parse_timestamp("20200101T000000Z").unwrap();
        let regions = vec!["us-east-1".into()];
        assert_eq!(
            verify_inbound_presigned(
                &request,
                &credential,
                &regions,
                now + chrono::Duration::seconds(1200)
            ),
            Ok(())
        );
        assert_eq!(
            verify_inbound_presigned(
                &request,
                &credential,
                &regions,
                now + chrono::Duration::seconds(3601)
            ),
            Err(SigV4Error::InvalidTime)
        );
        assert_eq!(
            verify_inbound_presigned(
                &request,
                &credential,
                &regions,
                now - chrono::Duration::seconds(901)
            ),
            Err(SigV4Error::InvalidTime)
        );
        let (too_long, credential) = presigned_request(604801, "host", "UNSIGNED-PAYLOAD");
        assert_eq!(
            verify_inbound_presigned(&too_long, &credential, &regions, now),
            Err(SigV4Error::InvalidTime)
        );
    }

    #[test]
    fn presigned_streaming_header_must_be_signed_and_is_forbidden() {
        let payload = "STREAMING-AWS4-HMAC-SHA256-PAYLOAD";
        let (request, credential) = presigned_request(3600, "host;x-amz-content-sha256", payload);
        let now = parse_timestamp("20200101T000000Z").unwrap();
        let regions = vec!["us-east-1".into()];
        assert_eq!(
            verify_inbound_presigned(&request, &credential, &regions, now),
            Err(SigV4Error::InvalidPayloadPolicy)
        );
        let (mut unsigned, credential) = presigned_request(3600, "host", "UNSIGNED-PAYLOAD");
        unsigned
            .headers
            .push(("x-amz-content-sha256".into(), payload.into()));
        assert_eq!(
            verify_inbound_presigned(&unsigned, &credential, &regions, now),
            Err(SigV4Error::InvalidSignature)
        );
    }
}
