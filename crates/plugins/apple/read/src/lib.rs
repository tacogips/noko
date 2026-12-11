#![forbid(unsafe_code)]
//! Read-only Apple service helpers.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod native_queries;
mod pagination;
pub use native_queries::{permissions_status, resolve_native_query};
pub use noko_plugin_apple_notes as notes;
pub use noko_plugin_apple_notifications as notifications;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_filestore::{CacheStore, KeyCodec};
use serde_json::{Value, json};

/// Remove managed cache entries.
pub fn prune_cache(cache: &CacheStore) -> Result<Value, AppleError> {
    cache.prune()?;
    Ok(json!({"pruned": true}))
}

/// Verify a download token and read its bounded content from the cache.
pub fn download_file(
    cache: &CacheStore,
    codec: &dyn KeyCodec,
    token: &str,
    now: i64,
    max_bytes: u64,
) -> Result<Value, AppleError> {
    let key = codec.verify(token, now)?;
    let data = cache.read(&key.filename, max_bytes)?;
    Ok(json!({"filename": key.filename, "content_base64": STANDARD.encode(data)}))
}

use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleRole, ErrorCode};
use noko_plugin_apple_gql::{OperationKind, ResolverRegistry};
use noko_plugin_apple_mail::MailReader;
use noko_plugin_apple_native::NativeCapabilities;
use noko_plugin_apple_notes::OsaRunner;
use noko_plugin_apple_notifications::{NotificationsService, NotifierTransport};
use serde_json::Map;
use std::{future::Future, path::PathBuf, sync::Arc};

/// All dependencies used by the read-only resolver layer.
pub struct AppleDeps {
    pub native: Arc<dyn NativeCapabilities>,
    pub osa: Arc<dyn OsaRunner>,
    pub notifier: Arc<dyn NotifierTransport>,
    pub config: AppleConfig,
    pub cache: CacheStore,
    pub key_codec: Arc<dyn KeyCodec>,
    pub clock: Arc<dyn Fn() -> i64 + Send + Sync>,
    pub mail_store_path: PathBuf,
}

/// Synchronous resolver for the Reader schema.
pub struct ReaderRegistry {
    pub deps: AppleDeps,
    runtime: Option<tokio::runtime::Runtime>,
}
impl ReaderRegistry {
    pub fn new(deps: AppleDeps) -> Result<Self, AppleError> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| {
                AppleError::coded(
                    ErrorCode::NativeFailure,
                    "Unable to create automation runtime",
                )
            })?;
        Ok(Self {
            deps,
            runtime: Some(runtime),
        })
    }
    pub fn block_on<F>(&self, future: F) -> F::Output
    where
        F: Future + Send,
        F::Output: Send,
    {
        let runtime = self
            .runtime
            .as_ref()
            .expect("registry runtime exists until drop");
        if tokio::runtime::Handle::try_current().is_ok() {
            std::thread::scope(
                |scope| match scope.spawn(|| runtime.block_on(future)).join() {
                    Ok(output) => output,
                    Err(panic) => std::panic::resume_unwind(panic),
                },
            )
        } else {
            runtime.block_on(future)
        }
    }
    pub fn permissions_status(&self) -> Result<Value, AppleError> {
        permissions_status(self.deps.native.as_ref())
    }
    pub fn prune_cache(&self) -> Result<Value, AppleError> {
        prune_cache(&self.deps.cache)
    }
    pub fn download_file(&self, token: &str) -> Result<Value, AppleError> {
        download_file(
            &self.deps.cache,
            self.deps.key_codec.as_ref(),
            token,
            (self.deps.clock)(),
            self.deps.config.limits.max_attachment_bytes,
        )
    }
}
impl Drop for ReaderRegistry {
    fn drop(&mut self) {
        if let Some(runtime) = self.runtime.take() {
            if tokio::runtime::Handle::try_current().is_ok() {
                std::thread::scope(|scope| {
                    if let Err(panic) = scope.spawn(move || drop(runtime)).join() {
                        std::panic::resume_unwind(panic);
                    }
                });
            } else {
                drop(runtime);
            }
        }
    }
}
impl ResolverRegistry for ReaderRegistry {
    fn contains(&self, kind: OperationKind, field: &str) -> bool {
        kind == OperationKind::Mutation
            || noko_plugin_apple_schema::AppleSchema::for_role(AppleRole::Reader)
                .entries()
                .iter()
                .any(|e| e.kind == kind && e.name == field)
    }
    fn resolve(
        &self,
        kind: OperationKind,
        field: &str,
        args: Map<String, Value>,
    ) -> Result<Value, AppleError> {
        if kind == OperationKind::Mutation {
            return Err(AppleError::coded(
                ErrorCode::WriteDisabledInReader,
                "Write operations are disabled in reader",
            ));
        }
        if let Some(result) =
            resolve_native_query(self.deps.native.as_ref(), &self.deps.config, field, &args)
        {
            return result;
        }
        let config = &self.deps.config;
        match field {
            "notesAccounts" | "notesFolders" | "notes" | "note" | "searchNotes" => {
                use noko_plugin_apple_notes::{Notes, templates};
                let arg = |key: &str| args.get(key).and_then(Value::as_str).unwrap_or("");
                if field == "notesFolders" && arg("account").is_empty() {
                    let service = Notes {
                        config,
                        runner: self.deps.osa.as_ref(),
                    };
                    let text = self.block_on(service.read(&templates::accounts()))?;
                    let accounts: Vec<Value> = serde_json::from_str(&text).map_err(|_| {
                        AppleError::coded(ErrorCode::NativeFailure, "Invalid Notes response")
                    })?;
                    let mut folders = Vec::new();
                    for account in accounts {
                        let id = account.get("id").and_then(Value::as_str).ok_or_else(|| {
                            AppleError::coded(ErrorCode::NativeFailure, "Invalid Notes account")
                        })?;
                        let text = self.block_on(service.read(&templates::folders(id)))?;
                        let mut values: Vec<Value> = serde_json::from_str(&text).map_err(|_| {
                            AppleError::coded(ErrorCode::NativeFailure, "Invalid Notes response")
                        })?;
                        folders.append(&mut values);
                    }
                    return Ok(Value::Array(folders));
                }
                let script = match field {
                    "notesAccounts" => templates::accounts(),
                    "notesFolders" => templates::folders(arg("account")),
                    "notes" => templates::hydrate_metadata(arg("folder")),
                    "note" => templates::note_get(arg("id")),
                    _ => templates::body_search(arg("query")),
                };
                let service = Notes {
                    config,
                    runner: self.deps.osa.as_ref(),
                };
                let text = self.block_on(service.read(&script))?;
                let value = serde_json::from_str(&text).map_err(|_| {
                    AppleError::coded(ErrorCode::NativeFailure, "Invalid Notes response")
                })?;
                if field == "notes" {
                    pagination::paginate(
                        value,
                        &args,
                        config.limits.max_items,
                        &format!("notes:{}", arg("folder")),
                    )
                } else {
                    Ok(value)
                }
            }
            "alarms" => {
                let service = noko_plugin_apple_clock::Clock::new(config, self.deps.osa.as_ref());
                serde_json::to_value(self.block_on(service.alarms())?)
                    .map_err(|_| AppleError::NativeFailure)
            }
            "notifications" | "notificationSettings" => {
                let service = NotificationsService::new(config, None, self.deps.notifier.as_ref());
                let response = if field == "notifications" {
                    service.list()?
                } else {
                    service.settings()?
                };
                if response.ok {
                    let value = response.result.unwrap_or(Value::Null);
                    if field == "notifications" {
                        pagination::paginate(value, &args, config.limits.max_items, "notifications")
                    } else {
                        Ok(value)
                    }
                } else {
                    Err(AppleError::coded(
                        ErrorCode::NativeFailure,
                        "Notification operation failed",
                    ))
                }
            }
            "mailAccounts" | "mailboxes" | "mailMessages" | "mailMessage" => {
                if !config.domains.mail {
                    return Err(AppleError::coded(
                        ErrorCode::DomainDisabled,
                        "Mail is disabled",
                    ));
                }
                let mail = MailReader {
                    config,
                    runner: self.deps.osa.as_ref(),
                };
                let value = match field {
                    "mailAccounts" => serde_json::to_value(self.block_on(mail.accounts())?),
                    "mailboxes" => serde_json::to_value(
                        self.block_on(mail.mailboxes(args.get("account").and_then(Value::as_str)))?,
                    ),
                    "mailMessages" => {
                        let mailbox =
                            args.get("mailbox").and_then(Value::as_str).ok_or_else(|| {
                                AppleError::coded(ErrorCode::InvalidArgument, "Missing mailbox")
                            })?;
                        let first = match args.get("first") {
                            None | Some(Value::Null) => u64::from(config.limits.max_items),
                            Some(value) => value.as_u64().ok_or_else(|| {
                                AppleError::coded(ErrorCode::InvalidArgument, "Invalid page limit")
                            })?,
                        };
                        let first = usize::try_from(first).map_err(|_| {
                            AppleError::coded(ErrorCode::InvalidArgument, "Invalid page limit")
                        })?;
                        serde_json::to_value(self.block_on(mail.messages(
                            mailbox,
                            first,
                            args.get("after").and_then(Value::as_str),
                        ))?)
                    }
                    _ => {
                        let id = args.get("id").and_then(Value::as_str).ok_or_else(|| {
                            AppleError::coded(
                                ErrorCode::InvalidArgument,
                                "Missing message identifier",
                            )
                        })?;
                        serde_json::to_value(self.block_on(mail.message(id))?)
                    }
                };
                value.map_err(|_| {
                    AppleError::coded(ErrorCode::NativeFailure, "Unable to encode result")
                })
            }
            _ => Err(AppleError::coded(
                ErrorCode::GraphqlValidationError,
                "Unknown resolver",
            )),
        }
    }
}
