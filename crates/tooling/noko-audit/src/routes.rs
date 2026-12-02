//! Parsers for the pinned route declarations and host capability evidence.
use crate::AuditError;

pub(crate) fn desktop_views(source: &str) -> Result<Vec<String>, AuditError> {
    let union = source
        .split_once("export type HashRoute =")
        .ok_or_else(|| AuditError("missing HashRoute".into()))?
        .1
        .split_once("\n\n")
        .ok_or_else(|| AuditError("unterminated HashRoute".into()))?
        .0;
    let mut ids = Vec::new();
    for line in union.lines().filter(|l| !l.trim().is_empty()) {
        let (_, values) = line
            .split_once("view:")
            .ok_or_else(|| AuditError("unsupported route variant".into()))?;
        let values = values
            .split([';', '}'])
            .next()
            .ok_or_else(|| AuditError("malformed route variant".into()))?;
        for value in values.split('|') {
            let value = value
                .trim()
                .strip_prefix('\'')
                .and_then(|v| v.strip_suffix('\''))
                .ok_or_else(|| AuditError("nonliteral route view".into()))?;
            if value.is_empty() || !value.chars().all(|c| c.is_ascii_lowercase() || c == '-') {
                return Err(AuditError("invalid route view".into()));
            }
            let id = format!("desktop:{value}");
            if ids.contains(&id) {
                return Err(AuditError("duplicate route view".into()));
            }
            ids.push(id);
        }
    }
    if ids.is_empty() {
        return Err(AuditError("empty route union".into()));
    }
    Ok(ids)
}
pub(crate) fn api_routes(source: &str) -> Result<Vec<String>, AuditError> {
    let body = source
        .split_once("public enum RielaWebAPIRouteTable {")
        .ok_or_else(|| AuditError("missing API route table".into()))?
        .1;
    let mut ids = Vec::new();
    for part in body.split(".init(").skip(1) {
        let method = literal_field(part, "method")?;
        let path = literal_field(part, "path")?;
        if !matches!(method, "GET" | "POST" | "PUT" | "DELETE" | "PATCH") || !path.starts_with('/')
        {
            return Err(AuditError("invalid API route".into()));
        }
        let id = format!("webapi:{method} {path}");
        if ids.contains(&id) {
            return Err(AuditError("duplicate API route".into()));
        }
        ids.push(id);
    }
    if ids.is_empty() {
        return Err(AuditError("empty API route table".into()));
    }
    Ok(ids)
}
fn literal_field<'a>(text: &'a str, key: &str) -> Result<&'a str, AuditError> {
    let marker = format!("{key}: \"");
    let tail = text
        .split_once(&marker)
        .ok_or_else(|| AuditError(format!("nonliteral or missing route {key}")))?
        .1;
    tail.split_once('"')
        .map(|(value, _)| value)
        .ok_or_else(|| AuditError(format!("unterminated route {key}")))
}
pub(crate) fn host_capabilities(source: &str) -> Result<Vec<String>, AuditError> {
    let rules: [(&str, &[&str]); 6] = [
        ("loopback-listener", &["optional loopback", "127.0.0.1"]),
        (
            "browser-csrf-profile-auth",
            &["Origin", "CSRF", "X-Riela-Profile"],
        ),
        (
            "machine-apikey-graphql",
            &["machine clients", "API-key GraphQL authorization"],
        ),
        ("config-graphql-chain", &["Executor chain", "configuration"]),
        ("api-v1-routes", &["/api/v1", "webapi.Routes"]),
        (
            "webview-asset-handler",
            &["DesktopHandler()", "Wails asset server"],
        ),
    ];
    rules
        .iter()
        .map(|(id, markers)| {
            if markers.iter().all(|marker| source.contains(marker)) {
                Ok(format!("hostweb:{id}"))
            } else {
                Err(AuditError(format!(
                    "missing host capability evidence: {id}"
                )))
            }
        })
        .collect()
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn views_and_api_reject_malformed_rows() {
        let views = "export type HashRoute =\n | { view: 'home' | 'bots' }\n | { view: 'bot-detail'; id: string }\n\nconst x = 1";
        assert_eq!(desktop_views(views).expect("views").len(), 3);
        assert!(desktop_views(&views.replace("'bots'", "dynamic")).is_err());
        let api = "public enum RielaWebAPIRouteTable { .init(method: \"GET\", path: \"/x\", owner: x), .init(\nmethod: \"POST\", path: \"/y\", owner: x) }";
        assert_eq!(
            api_routes(api).expect("routes"),
            ["webapi:GET /x", "webapi:POST /y"]
        );
        assert!(api_routes(&api.replace("path: \"/y\"", "path: computed")).is_err());
    }
    #[test]
    fn host_requires_all_six_source_markers() {
        let source = "optional loopback 127.0.0.1 Origin CSRF X-Riela-Profile machine clients API-key GraphQL authorization Executor chain configuration /api/v1 webapi.Routes DesktopHandler() Wails asset server";
        assert_eq!(host_capabilities(source).expect("host").len(), 6);
        assert!(host_capabilities(&source.replace("Wails asset server", "other")).is_err());
    }
}
