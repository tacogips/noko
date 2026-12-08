use crate::RequestError;
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QueryItem {
    pub key: String,
    pub value: Option<String>,
}
pub fn percent_encode_rfc3986(input: &str) -> String {
    let mut out = String::new();
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
            out.push(char::from(b));
        } else {
            out.push('%');
            out.push(char::from(HEX[usize::from(b >> 4)]));
            out.push(char::from(HEX[usize::from(b & 15)]));
        }
    }
    out
}
pub fn encode_form(items: &[(String, String)]) -> String {
    let mut sorted = items.to_vec();
    sorted.sort();
    sorted
        .iter()
        .map(|(k, v)| {
            format!(
                "{}={}",
                percent_encode_rfc3986(k),
                percent_encode_rfc3986(v)
            )
        })
        .collect::<Vec<_>>()
        .join("&")
}
pub fn build_auth_code_grant(
    code: &str,
    redirect_uri: &str,
    client_id: &str,
    client_secret: &str,
    verifier: &str,
) -> String {
    let mut fields = vec![
        ("grant_type".into(), "authorization_code".into()),
        ("code".into(), code.into()),
        ("redirect_uri".into(), redirect_uri.into()),
        ("client_id".into(), client_id.into()),
        ("code_verifier".into(), verifier.into()),
    ];
    if !client_secret.is_empty() {
        fields.push(("client_secret".into(), client_secret.into()));
    }
    encode_form(&fields)
}
pub fn build_refresh_token_grant(
    refresh_token: &str,
    client_id: &str,
    client_secret: &str,
) -> String {
    let mut fields = vec![
        ("grant_type".into(), "refresh_token".into()),
        ("refresh_token".into(), refresh_token.into()),
        ("client_id".into(), client_id.into()),
    ];
    if !client_secret.is_empty() {
        fields.push(("client_secret".into(), client_secret.into()));
    }
    encode_form(&fields)
}
/// Decode one `application/x-www-form-urlencoded` key or value.
fn decode_form_component(input: &str) -> Result<String, RequestError> {
    let bytes = input.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err(RequestError::MalformedPercentEncoding);
            }
            let h = char::from(bytes[i + 1])
                .to_digit(16)
                .ok_or(RequestError::MalformedPercentEncoding)?;
            let l = char::from(bytes[i + 2])
                .to_digit(16)
                .ok_or(RequestError::MalformedPercentEncoding)?;
            out.push((h * 16 + l) as u8);
            i += 3;
        } else {
            // Only a literal `+` means space; `%2B` is handled above.
            out.push(if bytes[i] == b'+' { b' ' } else { bytes[i] });
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|_| RequestError::InvalidUtf8)
}
pub fn parse_query(target: &str) -> Result<Vec<QueryItem>, RequestError> {
    if !target.starts_with('/')
        || target.contains('#')
        || target.bytes().any(|b| b <= 32 || b == 127)
    {
        return Err(RequestError::InvalidTarget);
    }
    let Some((_, query)) = target.split_once('?') else {
        return Ok(Vec::new());
    };
    if query.is_empty() {
        return Ok(Vec::new());
    }
    query
        .split('&')
        .map(|part| {
            let (key, value) = match part.split_once('=') {
                Some((k, v)) => (k, Some(v)),
                None => (part, None),
            };
            Ok(QueryItem {
                key: decode_form_component(key)?,
                value: value.map(decode_form_component).transpose()?,
            })
        })
        .collect()
}
