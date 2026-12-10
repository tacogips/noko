//! Authenticated HTTP access to the host's TUI control operations.
use std::{path::PathBuf, sync::Arc};

use async_graphql::async_trait::async_trait;
use axum::{
    body::Body,
    http::{StatusCode, header},
    response::Response,
};
use noko_server::{AdditionalRequest, AdditionalRoutes, PrincipalSources, RequestMethod, Route};
use serde_json::{Value, json};

pub(super) struct TuiRoutes {
    principals: Arc<dyn PrincipalSources>,
    app_root: PathBuf,
    project_root: PathBuf,
    monitor_store: Arc<noko_store_sqlite::SqliteStore>,
    successor: Arc<dyn AdditionalRoutes>,
    handoff: Arc<super::control::HandoffService>,
    runtime: Option<(
        noko_plugin::invocation::PluginInvocationRegistry,
        PathBuf,
        tokio_util::sync::CancellationToken,
    )>,
    monitor_notifier: Option<Arc<super::lifecycle::monitor_resume::ResumeNotifier>>,
}

impl TuiRoutes {
    pub(super) fn new(
        principals: Arc<dyn PrincipalSources>,
        app_root: PathBuf,
        project_root: PathBuf,
        monitor_store: Arc<noko_store_sqlite::SqliteStore>,
        successor: Arc<dyn AdditionalRoutes>,
        handoff: Arc<super::control::HandoffService>,
    ) -> Self {
        Self {
            principals,
            app_root,
            project_root,
            monitor_store,
            successor,
            handoff,
            runtime: None,
            monitor_notifier: None,
        }
    }

    pub(super) fn with_runtime(
        mut self,
        registry: noko_plugin::invocation::PluginInvocationRegistry,
        executable: PathBuf,
        cancel: tokio_util::sync::CancellationToken,
        notifier: Arc<super::lifecycle::monitor_resume::ResumeNotifier>,
    ) -> Self {
        self.runtime = Some((registry, executable, cancel));
        self.monitor_notifier = Some(notifier);
        self
    }
}

fn response(status: StatusCode, body: Value) -> Response {
    let mut response = Response::new(Body::from(body.to_string()));
    *response.status_mut() = status;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        "application/json".parse().expect("static header"),
    );
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        "no-store".parse().expect("static header"),
    );
    response
}

#[async_trait]
impl AdditionalRoutes for TuiRoutes {
    async fn handle(&self, request: AdditionalRequest<'_>) -> Option<Response> {
        if request.admission.route != Route::Api
            || request.admission.components != ["api", "v1", "tui", "control"]
        {
            return self.successor.handle(request).await;
        }
        if request.admission.method != RequestMethod::Post {
            return Some(response(
                StatusCode::METHOD_NOT_ALLOWED,
                json!({"error":"method not allowed"}),
            ));
        }
        let Some(bearer) = request.admission.bearer else {
            return Some(response(
                StatusCode::UNAUTHORIZED,
                json!({"error":"unauthorized"}),
            ));
        };
        let Some(principal) = self.principals.client_token(bearer).await else {
            return Some(response(
                StatusCode::UNAUTHORIZED,
                json!({"error":"unauthorized"}),
            ));
        };
        if !principal.scope.allows(noko_graphql::Scope::Admin) || principal.id.trim().is_empty() {
            return Some(response(
                StatusCode::FORBIDDEN,
                json!({"error":"scope insufficient"}),
            ));
        }
        let Ok(body) = serde_json::from_slice::<Value>(&request.body) else {
            return Some(response(
                StatusCode::BAD_REQUEST,
                json!({"error":"invalid request"}),
            ));
        };
        let op = body.get("op").and_then(Value::as_str).unwrap_or("");
        let args = body.get("args").unwrap_or(&Value::Null);
        if op == "tui.manual_control" {
            return Some(response(
                StatusCode::OK,
                super::tui_monitor::manual_control_blocking(
                    self.monitor_store.clone(),
                    self.monitor_notifier.clone(),
                    args.clone(),
                )
                .await,
            ));
        }
        if op == "tui.monitor" {
            let result = match super::tui_monitor::snapshot(&self.monitor_store) {
                Ok(value) => json!({"ok": true, "result": value}),
                Err(_) => json!({"ok": false, "error": "unable to read monitor snapshot"}),
            };
            return Some(response(StatusCode::OK, result));
        }
        let result = if let Some((registry, executable, cancel)) = &self.runtime {
            let request_cancel = cancel.child_token();
            let dispatch = self.handoff.dispatch_with_plugin_runtime(
                op,
                args,
                &self.app_root,
                &self.project_root,
                registry.clone(),
                executable.clone(),
                request_cancel.clone(),
            );
            tokio::pin!(dispatch);
            tokio::select! {
                result = &mut dispatch => result,
                () = request.cancelled.cancelled() => {
                    request_cancel.cancel();
                    dispatch.await
                },
            }
        } else {
            self.handoff
                .dispatch(op, args, &self.app_root, &self.project_root)
                .await
        };
        let Some(result) = result else {
            return Some(response(
                StatusCode::BAD_REQUEST,
                json!({"ok":false,"error":"unknown operation"}),
            ));
        };
        Some(response(StatusCode::OK, result))
    }
}

#[cfg(test)]
pub(in crate::composition::serve) mod tests {
    use super::*;
    use axum::http::HeaderMap;
    use noko_server::{AdmittedRequest, AuthenticatedPrincipal, PluginAuthentication};
    use tokio_util::sync::CancellationToken;

    struct Principals;
    #[async_trait]
    impl PrincipalSources for Principals {
        async fn plugin_token(&self, _: &str) -> PluginAuthentication {
            PluginAuthentication::Unrecognized
        }
        async fn client_token(&self, token: &str) -> Option<AuthenticatedPrincipal> {
            let scope = match token {
                "synthetic-token" => noko_graphql::Scope::Admin,
                "operate-token" => noko_graphql::Scope::Operate,
                "read-token" => noko_graphql::Scope::Read,
                _ => return None,
            };
            Some(AuthenticatedPrincipal {
                id: "test-client".into(),
                scope,
                authoring: false,
            })
        }
        async fn browser_session(&self, _: &HeaderMap) -> Option<AuthenticatedPrincipal> {
            None
        }
    }
    struct Next;
    #[async_trait]
    impl AdditionalRoutes for Next {
        async fn handle(&self, _: AdditionalRequest<'_>) -> Option<Response> {
            None
        }
    }
    pub(in crate::composition::serve) async fn manual_request(
        store: Arc<noko_store_sqlite::SqliteStore>,
        args: Value,
    ) -> Value {
        let root = tempfile::tempdir().unwrap();
        let routes = TuiRoutes::new(
            Arc::new(Principals),
            root.path().to_owned(),
            root.path().to_owned(),
            store,
            Arc::new(Next),
            Arc::new(super::super::control::HandoffService::new(
                Default::default(),
                noko_redact::Redactor::new(),
            )),
        );
        let headers = HeaderMap::new();
        let request = AdditionalRequest {
            admission: AdmittedRequest {
                method: RequestMethod::Post,
                route: Route::Api,
                components: vec!["api".into(), "v1".into(), "tui".into(), "control".into()],
                body_limit: 1024,
                browser: false,
                bearer: Some("synthetic-token"),
            },
            headers: &headers,
            body: serde_json::to_vec(&json!({"op": "tui.manual_control", "args": args}))
                .unwrap()
                .into(),
            peer: "127.0.0.1:1234".parse().unwrap(),
            cancelled: CancellationToken::new(),
        };
        let response = routes.handle(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let body = axum::body::to_bytes(response.into_body(), 65536)
            .await
            .unwrap();
        serde_json::from_slice(&body).unwrap()
    }

    // Pins the privilege escalation where read and operate credentials could invoke host controls.
    #[tokio::test]
    async fn host_control_requires_admin_for_all_operations() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().canonicalize().unwrap().join("sessions");
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
        let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir).unwrap(),
        ));
        let routes = TuiRoutes::new(
            Arc::new(Principals),
            root.path().to_owned(),
            root.path().to_owned(),
            store,
            Arc::new(Next),
            Arc::new(super::super::control::HandoffService::new(
                Default::default(),
                noko_redact::Redactor::new(),
            )),
        );
        let headers = HeaderMap::new();
        for op in [
            "tui.plugin",
            "tui.set_sandbox_ceiling",
            "tui.settings_change",
            "tui.drones",
        ] {
            for (token, expected) in [
                ("read-token", StatusCode::FORBIDDEN),
                ("operate-token", StatusCode::FORBIDDEN),
                ("synthetic-token", StatusCode::OK),
            ] {
                let request = AdditionalRequest {
                    admission: AdmittedRequest {
                        method: RequestMethod::Post,
                        route: Route::Api,
                        components: vec!["api".into(), "v1".into(), "tui".into(), "control".into()],
                        body_limit: 1024,
                        browser: false,
                        bearer: Some(token),
                    },
                    headers: &headers,
                    body: serde_json::to_vec(&json!({"op": op, "args": {}}))
                        .unwrap()
                        .into(),
                    peer: "127.0.0.1:1234".parse().unwrap(),
                    cancelled: CancellationToken::new(),
                };
                assert_eq!(
                    routes.handle(request).await.unwrap().status(),
                    expected,
                    "{op}: {token}"
                );
            }
        }
    }

    #[tokio::test]
    async fn production_http_handler_snapshot_renders_in_app() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().canonicalize().unwrap();
        std::fs::create_dir_all(path.join("profiles/http-profile")).unwrap();
        crate::composition::instances::profile::activate(&path, "http-profile").unwrap();
        let dir = path.join("sessions");
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
        let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir).unwrap(),
        ));
        let routes = TuiRoutes::new(
            Arc::new(Principals),
            path.clone(),
            path,
            store,
            Arc::new(Next),
            Arc::new(super::super::control::HandoffService::new(
                Default::default(),
                noko_redact::Redactor::new(),
            )),
        );
        let headers = HeaderMap::new();
        let mut values = Vec::new();
        for op in [
            "tui.drones",
            "tui.tasks",
            "tui.workflows",
            "tui.monitor",
            "tui.plugins",
            "tui.settings",
        ] {
            let request = AdditionalRequest {
                admission: AdmittedRequest {
                    method: RequestMethod::Post,
                    route: Route::Api,
                    components: vec!["api".into(), "v1".into(), "tui".into(), "control".into()],
                    body_limit: 1024,
                    browser: false,
                    bearer: Some("synthetic-token"),
                },
                headers: &headers,
                body: serde_json::to_vec(&json!({"op": op, "args": null}))
                    .unwrap()
                    .into(),
                peer: "127.0.0.1:1234".parse().unwrap(),
                cancelled: CancellationToken::new(),
            };
            let response = routes.handle(request).await.unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            let bytes = axum::body::to_bytes(response.into_body(), 65536)
                .await
                .unwrap();
            let body: Value = serde_json::from_slice(&bytes).unwrap();
            values.push(if body["ok"] == true {
                Ok(body["result"].clone())
            } else {
                Err(body["error"].to_string())
            });
        }
        let event = noko_tui::bridge::snapshot_from_results(values.try_into().unwrap());
        let (ui, host) = noko_tui::bridge::channel();
        host.events.send_replace(event);
        let mut app = noko_tui::app::App::new(ui);
        app.handle_event(crossterm::event::Event::Key(
            crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Char('8'),
                crossterm::event::KeyModifiers::NONE,
            ),
        ));
        let mut terminal =
            ratatui::Terminal::new(ratatui::backend::TestBackend::new(120, 24)).unwrap();
        app.draw(&mut terminal).unwrap();
        let screen: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|cell| cell.symbol())
            .collect();
        assert!(screen.contains("Current profile: http-profile"));
    }

    #[tokio::test]
    async fn plugin_requests_match_production_dispatch() {
        use noko_app_core::tui_bridge::PluginRequest;

        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let root = home.join(".noko/app");
        std::fs::create_dir_all(&root).unwrap();
        let dir = home.join("sessions");
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
        let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir).unwrap(),
        ));
        let routes = TuiRoutes::new(
            Arc::new(Principals),
            root.clone(),
            root.clone(),
            store,
            Arc::new(Next),
            Arc::new(super::super::control::HandoffService::new(
                Default::default(),
                noko_redact::Redactor::new(),
            )),
        );
        let requests = [
            PluginRequest::Install {
                id: "unknown-catalog-entry".into(),
            },
            PluginRequest::Link {
                path: home.join("missing-link").display().to_string(),
            },
            PluginRequest::Enable {
                id: "missing-enable".into(),
            },
            PluginRequest::RunPinned {
                id: "missing-run@1.0.0".into(),
                action: "read".into(),
            },
        ];
        let headers = HeaderMap::new();
        for plugin_request in requests {
            let args = serde_json::to_value(plugin_request).unwrap();
            let expected = super::super::control::tui_dispatch("tui.plugin", &args, &root, &root)
                .await
                .unwrap();
            super::super::control::transport_tests::begin(&root);
            let request = AdditionalRequest {
                admission: AdmittedRequest {
                    method: RequestMethod::Post,
                    route: Route::Api,
                    components: vec!["api".into(), "v1".into(), "tui".into(), "control".into()],
                    body_limit: 1024,
                    browser: false,
                    bearer: Some("synthetic-token"),
                },
                headers: &headers,
                body: serde_json::to_vec(&json!({"op": "tui.plugin", "args": &args}))
                    .unwrap()
                    .into(),
                peer: "127.0.0.1:1234".parse().unwrap(),
                cancelled: CancellationToken::new(),
            };
            let response = routes.handle(request).await.unwrap();
            assert_eq!(
                super::super::control::transport_tests::take(&root),
                vec![("tui.plugin".to_owned(), args)]
            );
            assert_eq!(response.status(), StatusCode::OK);
            let body = axum::body::to_bytes(response.into_body(), 65536)
                .await
                .unwrap();
            assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), expected);
        }
    }

    #[tokio::test]
    async fn control_requires_a_valid_machine_credential() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().canonicalize().unwrap().join("sessions");
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
        let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir).unwrap(),
        ));
        let routes = TuiRoutes::new(
            Arc::new(Principals),
            root.path().to_owned(),
            root.path().to_owned(),
            store,
            Arc::new(Next),
            Arc::new(super::super::control::HandoffService::new(
                Default::default(),
                noko_redact::Redactor::new(),
            )),
        );
        let headers = HeaderMap::new();
        for (token, expected) in [
            (None, StatusCode::UNAUTHORIZED),
            (Some("wrong"), StatusCode::UNAUTHORIZED),
            (Some("synthetic-token"), StatusCode::BAD_REQUEST),
        ] {
            let request = AdditionalRequest {
                admission: AdmittedRequest {
                    method: RequestMethod::Post,
                    route: Route::Api,
                    components: vec!["api".into(), "v1".into(), "tui".into(), "control".into()],
                    body_limit: 1024,
                    browser: false,
                    bearer: token,
                },
                headers: &headers,
                body: axum::body::Bytes::from_static(br#"{"op":"unknown","args":{}}"#),
                peer: "127.0.0.1:1234".parse().unwrap(),
                cancelled: CancellationToken::new(),
            };
            assert_eq!(routes.handle(request).await.unwrap().status(), expected);
        }
    }
}
