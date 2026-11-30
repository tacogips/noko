//! Composable read-only service status route.
use crate::{AdditionalRequest, AdditionalRoutes, Route, console::ConsoleHost};
use async_graphql::async_trait::async_trait;
use axum::{body::Body, response::Response};
use http::{HeaderValue, StatusCode, header};
use noko_graphql::console::ConsoleProvider;
use std::sync::Arc;

pub struct OverviewRoutes {
    host: ConsoleHost,
    successor: Option<Arc<dyn AdditionalRoutes>>,
}
impl OverviewRoutes {
    #[must_use]
    pub fn new(host: ConsoleHost, successor: Option<Arc<dyn AdditionalRoutes>>) -> Self {
        Self { host, successor }
    }
}
#[async_trait]
impl AdditionalRoutes for OverviewRoutes {
    async fn handle(&self, request: AdditionalRequest<'_>) -> Option<Response> {
        if request.admission.route != Route::Overview {
            return match &self.successor {
                Some(next) => next.handle(request).await,
                None => None,
            };
        }
        let (status, body) = match self.host.instances().await {
            Ok(snapshot) => (StatusCode::OK, serde_json::json!({"serviceName":"noko", "instances": snapshot.items.len(), "activeInstances": snapshot.items.iter().filter(|item| item.active).count()}).to_string()),
            Err(()) => (StatusCode::SERVICE_UNAVAILABLE, serde_json::json!({"serviceName":"noko", "error":"unavailable"}).to_string()),
        };
        let mut response = Response::new(Body::from(body));
        *response.status_mut() = status;
        response.headers_mut().insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );
        response
            .headers_mut()
            .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
        Some(response)
    }
}
