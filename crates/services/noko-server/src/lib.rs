//! Bounded HTTP request admission, transport, and GraphQL adapter.
use noko_workspace_hack as _;

pub mod api_keys;
mod application;
pub mod assets;
pub mod builtin_execution;
pub mod configuration;
pub mod console;
mod identity;
mod listener;
pub mod overview;
pub mod passkey_http;
pub mod passkeys;
pub mod plugin_ingress;
mod principal;
pub mod serving_admission;
pub mod work_execution;
pub mod workflow_ops;

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub use serving_admission::formal_hooks;

pub use application::{
    AdditionalRequest, AdditionalRoutes, AuthenticatedPrincipal, BootstrapSource, HttpApplication,
    PluginAuthentication, PrincipalSourceError, PrincipalSources, ServerAdmission,
};
use http::{HeaderMap, HeaderValue, Method, StatusCode, header};
pub use identity::{SERVER_ID_HEADER, ServerIdentity, ServerIdentityError};
pub use listener::{ConnectionLimits, HTTP_MAX_HEADER_BYTES, bind_address, serve};
#[cfg(unix)]
pub use listener::{bind_private_unix, serve_unix};
use subtle::ConstantTimeEq;

pub(crate) use noko_plugin::invocation::PLUGIN_BEARER_PREFIX as PLUGIN_TOKEN_PREFIX;
pub use principal::{BROWSER_SESSION_COOKIE, BrowserSessionPolicy, HostPrincipalSources};

/// Mint an unpredictable CSRF token encoded as lowercase hexadecimal.
pub fn mint_csrf_token() -> Result<Vec<u8>, &'static str> {
    use ring::rand::{SecureRandom, SystemRandom};
    use zeroize::Zeroizing;

    let mut random = Zeroizing::new([0u8; 32]);
    SystemRandom::new()
        .fill(random.as_mut())
        .map_err(|_| "random generation failed")?;
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut token = Vec::with_capacity(64);
    for byte in random.iter().copied() {
        token.push(HEX[usize::from(byte >> 4)]);
        token.push(HEX[usize::from(byte & 15)]);
    }
    Ok(token)
}

impl Drop for ServerAdmission {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.csrf_token.zeroize();
    }
}

const MIB: usize = 1024 * 1024;
const CSP: &str = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Route {
    Auth,
    Health,
    Overview,
    Graphql,
    Api,
    Static,
}

impl Route {
    #[must_use]
    pub const fn body_limit(self) -> usize {
        match self {
            Self::Auth => 64 * 1024,
            Self::Api => 2 * MIB,
            Self::Graphql => 5 * MIB,
            Self::Health | Self::Overview | Self::Static => 0,
        }
    }
    #[must_use]
    pub const fn no_store(self) -> bool {
        matches!(self, Self::Auth)
    }
}

/// Method is explicit, so unsupported methods can never become SPA requests.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RequestMethod {
    Get,
    Head,
    Post,
    Other(Method),
}
impl From<&Method> for RequestMethod {
    fn from(method: &Method) -> Self {
        match *method {
            Method::GET => Self::Get,
            Method::HEAD => Self::Head,
            Method::POST => Self::Post,
            _ => Self::Other(method.clone()),
        }
    }
}
impl RequestMethod {
    fn read_only(&self) -> bool {
        matches!(self, Self::Get | Self::Head)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rejection {
    pub status: StatusCode,
    pub code: &'static str,
}
impl Rejection {
    fn new(status: StatusCode, code: &'static str) -> Self {
        Self { status, code }
    }
    #[must_use]
    pub fn headers(&self) -> HeaderMap {
        security_headers(None, true)
    }
}
fn bad(status: StatusCode, code: &'static str) -> Rejection {
    Rejection::new(status, code)
}

/// Configuration values come from the trusted server configuration, never a request.
pub struct GateConfig<'a> {
    pub authority: &'a str,
    pub origin: &'a str,
    pub csrf_token: &'a [u8],
}
/// Borrowed bearer text is intentionally omitted from Debug output and is not authenticated yet.
pub struct AdmittedRequest<'a> {
    pub method: RequestMethod,
    pub route: Route,
    pub components: Vec<String>,
    pub body_limit: usize,
    pub browser: bool,
    pub bearer: Option<&'a str>,
}

fn decode_path(path: &str) -> Result<Vec<String>, Rejection> {
    let invalid = || bad(StatusCode::BAD_REQUEST, "invalid_path");
    if !path.starts_with('/') || path.contains('?') || path.contains('#') {
        return Err(invalid());
    }
    if path == "/" {
        return Ok(Vec::new());
    }
    let mut result = Vec::new();
    for segment in path[1..].split('/') {
        if segment.is_empty() {
            return Err(invalid());
        }
        let bytes = segment.as_bytes();
        let mut decoded = Vec::with_capacity(bytes.len());
        let mut i = 0;
        while i < bytes.len() {
            let byte = if bytes[i] == b'%' {
                if i + 2 >= bytes.len() {
                    return Err(invalid());
                }
                let hex = |b: u8| (b as char).to_digit(16).map(|n| n as u8);
                let value = hex(bytes[i + 1])
                    .zip(hex(bytes[i + 2]))
                    .ok_or_else(invalid)?;
                i += 3;
                value.0 * 16 + value.1
            } else {
                let value = bytes[i];
                i += 1;
                value
            };
            if byte == 0 || byte == b'\\' || byte == b'/' || byte.is_ascii_control() {
                return Err(invalid());
            }
            decoded.push(byte);
        }
        let component = String::from_utf8(decoded).map_err(|_| invalid())?;
        if component == "." || component == ".." {
            return Err(invalid());
        }
        result.push(component);
    }
    Ok(result)
}

fn classify(method: &RequestMethod, c: &[String]) -> Result<Route, Rejection> {
    let p: Vec<&str> = c.iter().map(String::as_str).collect();
    let post = matches!(method, RequestMethod::Post);
    let get = matches!(method, RequestMethod::Get);
    let method_error = || bad(StatusCode::METHOD_NOT_ALLOWED, "method_not_allowed");
    match p.as_slice() {
        ["api", "v1", "pairing", "redeem"] | ["distributed", "v1", "worker"] => {
            Err(bad(StatusCode::NOT_FOUND, "not_found"))
        }
        ["api", "v1", "auth", ..] => Ok(Route::Auth),
        ["healthz"] => {
            if get {
                Ok(Route::Health)
            } else {
                Err(method_error())
            }
        }
        ["overview"] => {
            if get {
                Ok(Route::Overview)
            } else {
                Err(method_error())
            }
        }
        ["graphql"] => {
            if post {
                Ok(Route::Graphql)
            } else {
                Err(method_error())
            }
        }
        ["api", "v1", "workflow-editor", "generations", ..] => {
            Err(bad(StatusCode::NOT_FOUND, "not_found"))
        }
        ["api", "v1", ..] if p.len() > 2 => Ok(Route::Api),
        [
            "api" | "graphql" | "healthz" | "overview" | "distributed" | "note",
            ..,
        ] => Err(bad(StatusCode::NOT_FOUND, "not_found")),
        _ if method.read_only() => Ok(Route::Static),
        _ => Err(method_error()),
    }
}

fn one<'a>(headers: &'a HeaderMap, name: &str) -> Result<Option<&'a str>, ()> {
    let mut values = headers.get_all(name).iter();
    let first = values
        .next()
        .map(|v| v.to_str().map_err(|_| ()))
        .transpose()?;
    if values.next().is_some() {
        return Err(());
    }
    Ok(first)
}
fn valid_authority(value: &str) -> bool {
    if value.is_empty()
        || !value.is_ascii()
        || value
            .bytes()
            .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
        || value.contains(['@', '/', '?', '#', ','])
    {
        return false;
    }
    let Ok(authority) = value.parse::<http::uri::Authority>() else {
        return false;
    };
    let host = authority.host();
    if value.starts_with('[') {
        let Some(literal) = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')) else {
            return false;
        };
        if literal.parse::<std::net::Ipv6Addr>().is_err() {
            return false;
        }
    } else if host.is_empty()
        || !host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    {
        return false;
    }
    let suffix = if value.starts_with('[') {
        match value.find(']') {
            Some(i) => &value[i + 1..],
            None => return false,
        }
    } else {
        match value.find(':') {
            Some(i) => &value[i..],
            None => "",
        }
    };
    if !suffix.is_empty() {
        let Some(port) = suffix.strip_prefix(':') else {
            return false;
        };
        if port.is_empty()
            || !port.bytes().all(|b| b.is_ascii_digit())
            || !matches!(port.parse::<u16>(), Ok(1..=65535))
        {
            return false;
        }
    }

    true
}
fn json_type(value: Option<&str>) -> bool {
    value.is_some_and(|v| {
        v.split(';')
            .next()
            .is_some_and(|s| s.trim().eq_ignore_ascii_case("application/json"))
    })
}
fn bearer(value: Option<&str>, cap: usize) -> Result<Option<&str>, Rejection> {
    let Some(value) = value else { return Ok(None) };
    if value.len() > cap {
        return Err(bad(StatusCode::UNAUTHORIZED, "invalid_bearer"));
    }
    let Some((scheme, token)) = value.split_once(' ') else {
        return Err(bad(StatusCode::UNAUTHORIZED, "invalid_bearer"));
    };
    if !scheme.eq_ignore_ascii_case("bearer")
        || token.is_empty()
        || token.bytes().any(|b| b <= 0x20 || b == 0x7f)
    {
        return Err(bad(StatusCode::UNAUTHORIZED, "invalid_bearer"));
    }
    Ok(Some(token))
}

/// Admit request metadata before reading the body. The returned cap must be enforced while streaming.
pub fn admit<'a>(
    config: &GateConfig<'_>,
    method: &Method,
    path: &str,
    headers: &'a HeaderMap,
    body_bytes: usize,
) -> Result<AdmittedRequest<'a>, Rejection> {
    let host = one(headers, "host")
        .map_err(|_| bad(StatusCode::FORBIDDEN, "invalid_host"))?
        .ok_or_else(|| bad(StatusCode::FORBIDDEN, "invalid_host"))?;
    if !valid_authority(host)
        || !valid_authority(config.authority)
        || !host.eq_ignore_ascii_case(config.authority)
    {
        return Err(bad(StatusCode::FORBIDDEN, "invalid_host"));
    }
    let components = decode_path(path)?;
    let method = RequestMethod::from(method);
    let route = classify(&method, &components)?;
    if body_bytes > route.body_limit() {
        return Err(bad(StatusCode::PAYLOAD_TOO_LARGE, "body_too_large"));
    }
    one(headers, "content-type").map_err(|_| {
        bad(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "json_content_type_required",
        )
    })?;
    let origin =
        one(headers, "origin").map_err(|_| bad(StatusCode::FORBIDDEN, "invalid_origin"))?;
    let csrf =
        one(headers, "x-noko-csrf").map_err(|_| bad(StatusCode::FORBIDDEN, "invalid_csrf"))?;
    // Riela browser clients still send the x-riela-* names (D-P11-RIELA-COMPAT).
    let legacy =
        one(headers, "x-riela-csrf").map_err(|_| bad(StatusCode::FORBIDDEN, "invalid_csrf"))?;
    if csrf.is_some() && legacy.is_some() {
        return Err(bad(StatusCode::FORBIDDEN, "invalid_csrf"));
    }
    let profile = one(headers, "x-noko-profile")
        .map_err(|_| bad(StatusCode::FORBIDDEN, "invalid_profile"))?;
    let legacy_profile = one(headers, "x-riela-profile")
        .map_err(|_| bad(StatusCode::FORBIDDEN, "invalid_profile"))?;
    if profile.is_some() && legacy_profile.is_some() {
        return Err(bad(StatusCode::FORBIDDEN, "invalid_profile"));
    }
    let browser = origin.is_some()
        || csrf.is_some()
        || legacy.is_some()
        || profile.is_some()
        || legacy_profile.is_some();
    let auth = one(headers, "authorization")
        .map_err(|_| bad(StatusCode::UNAUTHORIZED, "invalid_bearer"))?;
    let token = bearer(auth, 256)?;
    if browser && !method.read_only() {
        if origin != Some(config.origin) {
            return Err(bad(StatusCode::FORBIDDEN, "invalid_origin"));
        }
        let token = csrf.or(legacy).unwrap_or("").as_bytes();
        if config.csrf_token.is_empty() || !bool::from(token.ct_eq(config.csrf_token)) {
            return Err(bad(StatusCode::FORBIDDEN, "invalid_csrf"));
        }
        if !json_type(one(headers, "content-type").map_err(|_| {
            bad(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                "json_content_type_required",
            )
        })?) {
            return Err(bad(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                "json_content_type_required",
            ));
        }
    }
    Ok(AdmittedRequest {
        method,
        route,
        components,
        body_limit: route.body_limit(),
        browser,
        bearer: token,
    })
}

/// Apply to every response, including rejections. Static responses also receive the CSP.
#[must_use]
pub fn security_headers(route: Option<Route>, rejection: bool) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(header::X_FRAME_OPTIONS, HeaderValue::from_static("DENY"));
    headers.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    if rejection || route.is_some_and(Route::no_store) {
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }
    if route == Some(Route::Static) {
        headers.insert(
            header::CONTENT_SECURITY_POLICY,
            HeaderValue::from_static(CSP),
        );
    }
    headers
}

#[cfg(test)]
mod tests;
