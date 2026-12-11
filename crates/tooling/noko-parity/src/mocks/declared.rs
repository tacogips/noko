//! Declarative loopback HTTP mocks owned for the lifetime of a scenario.
use super::http::{HttpMock, Route, ScriptedResponse};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, io, path::Path, time::Duration};

/// One named service and its ordered route scripts.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct MockSpec {
    pub name: String,
    pub routes: Vec<MockRoute>,
}

/// A method and path whose responses are consumed in order.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct MockRoute {
    pub method: String,
    pub path: String,
    pub responses: Vec<MockResponse>,
}

/// A synthetic HTTP response.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct MockResponse {
    pub status: u16,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub delay_ms: u64,
    pub truncate_at: Option<usize>,
    pub redirect: Option<String>,
}

/// Servers are stopped and joined when this value is dropped.
pub struct DeclaredMocks {
    servers: Vec<HttpMock>,
    urls: BTreeMap<String, String>,
}

impl DeclaredMocks {
    pub fn start(specs: &[MockSpec], trace: &Path) -> io::Result<Self> {
        let mut result = Self {
            servers: Vec::new(),
            urls: BTreeMap::new(),
        };
        for spec in specs {
            if spec.name.is_empty()
                || !spec
                    .name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                || result.urls.contains_key(&spec.name)
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "invalid or duplicate mock name",
                ));
            }
            let routes = spec
                .routes
                .iter()
                .map(|route| Route {
                    method: route.method.clone(),
                    path: route.path.clone(),
                    responses: route
                        .responses
                        .iter()
                        .map(|response| ScriptedResponse {
                            status: response.status,
                            body: response.body.as_bytes().to_vec(),
                            delay: Duration::from_millis(response.delay_ms),
                            truncate_at: response.truncate_at,
                            redirect: response.redirect.clone(),
                        })
                        .collect(),
                })
                .collect();
            let server = HttpMock::start(routes, trace)?;
            result
                .urls
                .insert(spec.name.clone(), format!("http://{}", server.address()));
            result.servers.push(server);
        }
        Ok(result)
    }

    /// Base URLs keyed by mock name, for interpolation into process inputs.
    #[must_use]
    pub fn urls(&self) -> &BTreeMap<String, String> {
        &self.urls
    }
}
