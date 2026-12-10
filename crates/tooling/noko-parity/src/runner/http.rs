use super::*;
pub(super) struct HttpContext<'a> {
    pub(super) guard: &'a Netguard,
    pub(super) home: &'a IsolatedHome,
    pub(super) proxy: SocketAddr,
    pub(super) tokens: &'a crate::fixture::Tokens,
    pub(super) env: &'a BTreeMap<String, String>,
}
pub(super) fn http_step(
    url: &str,
    method: &str,
    body: Option<&str>,
    headers: &BTreeMap<String, String>,
    timeout_ms: u64,
    context: &HttpContext<'_>,
) -> Result<StepEvidence, ParityError> {
    let url = context.tokens.expand(url)?;
    let rest = url
        .strip_prefix("http://")
        .ok_or_else(|| ParityError::Invalid("only loopback HTTP URLs are allowed".into()))?;
    let authority = rest.split('/').next().unwrap_or("");
    let loopback = authority.starts_with("localhost:") && authority[10..].parse::<u16>().is_ok()
        || authority
            .parse::<SocketAddr>()
            .is_ok_and(|a| a.ip().is_loopback());
    if !loopback || !method.bytes().all(|b| b.is_ascii_uppercase()) {
        return Err(ParityError::Invalid(
            "only loopback HTTP URLs and uppercase methods are allowed".into(),
        ));
    }
    let mut args = vec![
        "--silent".into(),
        "--show-error".into(),
        "--noproxy".into(),
        "*".into(),
        "--request".into(),
        method.into(),
        "--write-out".into(),
        "\n%{http_code}".into(),
    ];
    for (name, value) in headers {
        if name.is_empty()
            || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            || value.contains(['\r', '\n'])
        {
            return Err(ParityError::Invalid("invalid HTTP header".into()));
        }
        args.extend(["--header".into(), format!("{name}: {value}")]);
    }
    if let Some(body) = body {
        if !headers
            .keys()
            .any(|key| key.eq_ignore_ascii_case("content-type"))
        {
            args.extend(["--header".into(), "Content-Type: application/json".into()]);
        }
        args.extend(["--data-binary".into(), body.into()]);
    }
    args.extend(["--".into(), url]);
    let mut evidence = Running::start(
        Path::new("/usr/bin/curl"),
        &args,
        context.guard,
        context.home,
        context.proxy,
        context.tokens,
        context.env,
    )?
    .finish(Duration::from_millis(timeout_ms))?;
    if evidence.exit != Some(0) {
        return Err(ParityError::Invalid(format!(
            "loopback HTTP request failed: {}",
            evidence.stderr
        )));
    }
    let (body, status) = evidence
        .stdout
        .rsplit_once('\n')
        .ok_or_else(|| ParityError::Invalid("invalid HTTP response".into()))?;
    let status: u16 = status
        .parse()
        .map_err(|_| ParityError::Invalid("invalid HTTP status".into()))?;
    let content = serde_json::from_str::<serde_json::Value>(body).unwrap_or_else(|_| body.into());
    evidence
        .api_responses
        .push(serde_json::json!({"status":status, "body":content}));
    Ok(evidence)
}
pub(super) fn stream_step(
    url: &str,
    headers: &BTreeMap<String, String>,
    timeout_ms: u64,
    max_events: Option<usize>,
    context: &HttpContext<'_>,
) -> Result<StepEvidence, ParityError> {
    let url = context.tokens.expand(url)?;
    let authority = url
        .strip_prefix("http://")
        .and_then(|s| s.split('/').next())
        .ok_or_else(|| ParityError::Invalid("only loopback HTTP URLs are allowed".into()))?;
    if !(authority.starts_with("localhost:") && authority[10..].parse::<u16>().is_ok()
        || authority
            .parse::<SocketAddr>()
            .is_ok_and(|a| a.ip().is_loopback()))
    {
        return Err(ParityError::Invalid(
            "only loopback HTTP URLs are allowed".into(),
        ));
    }
    if timeout_ms == 0 || max_events == Some(0) {
        return Err(ParityError::Invalid(
            "stream bounds must be positive".into(),
        ));
    }
    let mut args = vec![
        "--silent".into(),
        "--show-error".into(),
        "--no-buffer".into(),
        "--noproxy".into(),
        "*".into(),
        "--max-time".into(),
        format!("{}", timeout_ms as f64 / 1000.0),
    ];
    for (name, value) in headers {
        if name.is_empty()
            || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            || value.contains(['\r', '\n'])
        {
            return Err(ParityError::Invalid("invalid HTTP header".into()));
        }
        args.extend(["--header".into(), format!("{name}: {value}")]);
    }
    args.extend(["--".into(), url]);
    let (mut e, reached) = Running::start(
        Path::new("/usr/bin/curl"),
        &args,
        context.guard,
        context.home,
        context.proxy,
        context.tokens,
        context.env,
    )?
    .finish_stream(
        Duration::from_millis(timeout_ms.saturating_add(1000)),
        max_events,
    )?;
    if !reached && ![Some(0), Some(28)].contains(&e.exit) {
        return Err(ParityError::Invalid(format!(
            "stream request failed: {}",
            e.stderr
        )));
    }
    e.events = stream::stream_events(&e.stdout);
    if let Some(limit) = max_events {
        e.events.truncate(limit);
    }
    Ok(e)
}
