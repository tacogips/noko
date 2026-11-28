use crate::{
    builders::{OperationRequest, bind_variables, build_argv, build_document},
    catalog::{Catalog, OperationKind},
    runner::EnvMap,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Diagnostics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub http_status: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider_error_code: Option<u32>,
}
impl Diagnostics {
    #[must_use]
    pub fn new(http_status: Option<u16>, provider_error_code: Option<u32>) -> Self {
        Self {
            http_status: http_status.filter(|x| (100..=599).contains(x)),
            provider_error_code: provider_error_code.filter(|x| *x <= 99_999),
        }
    }
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.http_status.is_none() && self.provider_error_code.is_none()
    }
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EnvelopeError {
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub path: Vec<String>,
    #[serde(
        rename = "extensions",
        skip_serializing_if = "Diagnostics::is_empty",
        default
    )]
    pub diagnostics: Diagnostics,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Envelope {
    pub data: Option<Value>,
    pub errors: Vec<EnvelopeError>,
    pub request_id: Option<String>,
    pub exit_code: i32,
    pub raw_output: String,
}
impl Envelope {
    #[must_use]
    pub fn failure(message: impl ToString, exit_code: i32) -> Self {
        Self {
            data: None,
            errors: vec![EnvelopeError {
                message: message.to_string(),
                code: None,
                path: Vec::new(),
                diagnostics: Diagnostics::default(),
            }],
            request_id: None,
            exit_code,
            raw_output: String::new(),
        }
    }
}
fn parse_error(value: &Value) -> Option<EnvelopeError> {
    let obj = value.as_object()?;
    let message = obj.get("message")?.as_str()?.to_owned();
    let ext = obj.get("extensions").and_then(Value::as_object);
    let code = obj
        .get("code")
        .and_then(Value::as_str)
        .or_else(|| ext.and_then(|x| x.get("code")).and_then(Value::as_str))
        .map(str::to_owned);
    let path = obj
        .get("path")
        .and_then(Value::as_array)
        .map_or_else(Vec::new, |a| {
            a.iter()
                .map(|x| x.as_str().map_or_else(|| x.to_string(), str::to_owned))
                .collect()
        });
    let http = ext
        .and_then(|x| x.get("http_status"))
        .and_then(Value::as_u64)
        .and_then(|x| u16::try_from(x).ok());
    let provider = ext
        .and_then(|x| x.get("provider_error_code"))
        .and_then(Value::as_u64)
        .and_then(|x| u32::try_from(x).ok());
    Some(EnvelopeError {
        message,
        code,
        path,
        diagnostics: Diagnostics::new(http, provider),
    })
}
#[must_use]
pub fn parse_cli_output(stdout: &str, exit_code: i32) -> Envelope {
    let mut result = Envelope {
        data: None,
        errors: Vec::new(),
        request_id: None,
        exit_code,
        raw_output: stdout.into(),
    };
    let parsed = serde_json::from_str::<Value>(stdout).ok();
    let obj = parsed.as_ref().and_then(Value::as_object);
    if let Some(o) = obj {
        result.data = o.get("data").filter(|x| !x.is_null()).cloned();
        result.request_id = o
            .get("extensions")
            .and_then(|v| v.get("requestId"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        let ok = o.get("ok");
        let errors = o.get("errors");
        let error = o.get("error");
        let valid = if let Some(ok) = ok {
            if errors.is_some_and(|v| !v.is_null()) {
                false
            } else if let Some(b) = ok.as_bool() {
                match error {
                    Some(v) if !v.is_null() => {
                        if let Some(e) = parse_error(v) {
                            result.errors.push(e);
                            true
                        } else {
                            false
                        }
                    }
                    _ if !b => {
                        result.errors.push(EnvelopeError {
                            message: "unknown error".into(),
                            code: None,
                            path: Vec::new(),
                            diagnostics: Diagnostics::default(),
                        });
                        true
                    }
                    _ => true,
                }
            } else {
                false
            }
        } else if error.is_none()
            && (o.contains_key("data") || errors.is_some_and(|v| !v.is_null()))
        {
            match errors {
                None | Some(Value::Null) => true,
                Some(Value::Array(a)) => {
                    let es: Option<Vec<_>> = a.iter().map(parse_error).collect();
                    if let Some(es) = es {
                        result.errors = es;
                        true
                    } else {
                        false
                    }
                }
                _ => false,
            }
        } else {
            false
        };
        if valid {
            return result;
        }
    }
    result.errors = vec![EnvelopeError {
        message: stdout.into(),
        code: None,
        path: Vec::new(),
        diagnostics: Diagnostics::default(),
    }];
    result
}
pub enum ExecutionInput {
    GraphQl {
        document: String,
        variables: BTreeMap<String, Value>,
    },
    Command {
        argv: Vec<String>,
    },
}
pub trait ToolSdk: Send + Sync {
    fn provider(&self) -> &str;
    fn tier(&self) -> &str;
    fn authorized_catalog(&self) -> &Catalog;
    fn execute<'a>(
        &'a self,
        cancel: CancellationToken,
        input: ExecutionInput,
        env: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Envelope> + Send + 'a>>;
}
pub async fn invoke(
    sdk: &dyn ToolSdk,
    cancel: CancellationToken,
    request: OperationRequest,
    env: &EnvMap,
) -> Envelope {
    let catalog = sdk.authorized_catalog();
    let built: Result<ExecutionInput, crate::error::KitError> = (|| {
        let variables = bind_variables(catalog, &request)?;
        if catalog
            .operations
            .iter()
            .any(|o| o.name == request.operation && o.kind == OperationKind::Command)
        {
            Ok(ExecutionInput::Command {
                argv: build_argv(catalog, &request)?,
            })
        } else {
            Ok(ExecutionInput::GraphQl {
                document: build_document(catalog, &request)?,
                variables,
            })
        }
    })();
    match built {
        Ok(input) => sdk.execute(cancel, input, env).await,
        Err(err) => Envelope::failure(err, 2),
    }
}
