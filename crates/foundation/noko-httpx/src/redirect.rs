//! Redirect policy evaluation with effective HTTPS authorities.
use crate::RedirectRefusalReason;
use http::{HeaderMap, HeaderName, StatusCode};
use url::Url;
#[derive(Debug, Clone)]
pub struct RedirectRules {
    pub hosts: Vec<String>,
    pub same_host_only: bool,
    pub keep_credentials_on_same_host: bool,
    pub resend_body: bool,
    pub sensitive_headers: Vec<HeaderName>,
    pub max_redirects: usize,
}
impl Default for RedirectRules {
    fn default() -> Self {
        Self {
            hosts: Vec::new(),
            same_host_only: false,
            keep_credentials_on_same_host: false,
            resend_body: false,
            sensitive_headers: Vec::new(),
            max_redirects: 10,
        }
    }
}
#[derive(Debug, Clone, Default)]
pub enum RedirectPolicy {
    #[default]
    RefuseRedirects,
    AllowHosts(Vec<String>),
    Follow(RedirectRules),
}
impl RedirectPolicy {
    pub fn allow_hosts(hosts: Vec<String>) -> Self {
        Self::AllowHosts(hosts)
    }
}
#[derive(Debug, Clone)]
pub struct RedirectRequest<'a> {
    pub origin: &'a Url,
    pub target: &'a Url,
    pub status: StatusCode,
    pub carries_body: bool,
    pub hop_count: usize,
    pub headers: &'a HeaderMap,
}
#[derive(Debug, Clone)]
pub enum RedirectDecision {
    Refuse(RedirectRefusalReason),
    Follow(HeaderMap),
}
fn authority(url: &Url) -> Option<String> {
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
        return None;
    }
    let host = url.host_str()?;
    let port = url.port_or_known_default()?;
    if port == 0 {
        return None;
    }
    Some(format!("{}:{}", host.to_ascii_lowercase(), port))
}
fn normalized_entry(entry: &str) -> Option<String> {
    if entry.is_empty()
        || entry.ends_with(':')
        || entry.contains(['/', '\\', '?', '#', '@'])
        || entry.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return None;
    }
    let url = Url::parse(&format!("https://{entry}/")).ok()?;
    authority(&url)
}
pub fn strip_redirect_headers(headers: &HeaderMap, sensitive: &[HeaderName]) -> HeaderMap {
    let mut copy = headers.clone();
    for name in [
        http::header::AUTHORIZATION,
        http::header::PROXY_AUTHORIZATION,
        http::header::COOKIE,
    ] {
        copy.remove(name);
    }
    for name in sensitive {
        copy.remove(name);
    }
    copy
}
pub fn keep_headers(headers: &HeaderMap, names: &[HeaderName]) -> HeaderMap {
    let mut out = HeaderMap::new();
    for name in names {
        for value in headers.get_all(name) {
            out.append(name, value.clone());
        }
    }
    out
}
pub fn evaluate_redirect(
    policy: &RedirectPolicy,
    request: &RedirectRequest<'_>,
) -> RedirectDecision {
    let rules = match policy {
        RedirectPolicy::RefuseRedirects => {
            return RedirectDecision::Refuse(RedirectRefusalReason::HostNotAllowed);
        }
        RedirectPolicy::AllowHosts(hosts) => RedirectRules {
            hosts: hosts.clone(),
            ..RedirectRules::default()
        },
        RedirectPolicy::Follow(rules) => rules.clone(),
    };
    if request.target.scheme() != "https" {
        return RedirectDecision::Refuse(RedirectRefusalReason::Insecure);
    }
    if !request.target.username().is_empty() || request.target.password().is_some() {
        return RedirectDecision::Refuse(RedirectRefusalReason::UserInfo);
    }
    let Some(target) = authority(request.target) else {
        return RedirectDecision::Refuse(RedirectRefusalReason::InvalidTarget);
    };
    let allowed = rules
        .hosts
        .iter()
        .filter_map(|h| normalized_entry(h))
        .any(|h| h == target);
    if (matches!(policy, RedirectPolicy::AllowHosts(_)) || !rules.hosts.is_empty()) && !allowed {
        return RedirectDecision::Refuse(RedirectRefusalReason::HostNotAllowed);
    }
    if request.hop_count >= rules.max_redirects {
        return RedirectDecision::Refuse(RedirectRefusalReason::HopLimit);
    }
    let origin = authority(request.origin);
    let same = origin.as_ref() == Some(&target);
    if rules.same_host_only && !same {
        return RedirectDecision::Refuse(RedirectRefusalReason::DifferentOrigin);
    }
    if request.carries_body
        && (request.status == StatusCode::TEMPORARY_REDIRECT
            || request.status == StatusCode::PERMANENT_REDIRECT)
        && !rules.resend_body
    {
        return RedirectDecision::Refuse(RedirectRefusalReason::BodyReplay);
    }
    RedirectDecision::Follow(if same && rules.keep_credentials_on_same_host {
        request.headers.clone()
    } else {
        strip_redirect_headers(request.headers, &rules.sensitive_headers)
    })
}
