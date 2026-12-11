//! A fully granted plugin token cannot use any HTTP route meant for the host.

use super::*;

#[tokio::test]
async fn plugin_token_is_forbidden_on_every_host_route() {
    let fixture = Fixture::start().await;
    // The ceiling includes every grant the manifest declares.
    let plugin = fixture.issue_plugin(true, Duration::from_secs(30));
    let token = plugin.token().expose_secret();
    for (method, path) in [
        ("GET", "/healthz"),
        ("GET", "/overview"),
        ("GET", "/"),
        ("GET", "/assets/app.js"),
        ("GET", "/api/v1/auth/status"),
        ("GET", "/api/v1/instances"),
        ("POST", "/api/v1/auth/logout"),
        ("POST", "/api/v1/workflow-editor"),
        ("POST", "/api/v1/plugin/enable"),
        ("POST", "/api/v1/plugin/disable"),
        ("POST", "/api/v1/plugin/uninstall"),
        ("POST", "/api/v1/plugin/owner"),
    ] {
        let (status, response) = fixture.request(method, path, Some(token), None, "").await;
        assert_eq!(status, 403, "{method} {path}: {response}");
    }
    for document in [
        r#"{"query":"mutation { enablePlugin(id:\"fixture\") { accepted } }"}"#,
        r#"{"query":"mutation { deleteMutableWorkflow(input:{target:{workflowId:\"fixture\"}}){accepted} }"}"#,
        r#"{"query":"subscription { plugin(id:\"fixture\") { id } }"}"#,
    ] {
        let (status, _) = fixture.post("/graphql", Some(token), None, document).await;
        assert_eq!(status, 403, "{document}");
    }
    assert!(fixture.graph.seen.lock().unwrap().is_none());
    assert_eq!(fixture.additional.calls.load(Ordering::Relaxed), 0);
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), 0);
    assert_eq!(fixture.plugins.calls.load(Ordering::Relaxed), 0);
    fixture.finish().await;
}
