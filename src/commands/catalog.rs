//! Model and provider catalog commands.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, providers},
};
use noko_cliargs::{Scanner, Token};
use noko_modelcatalog::{CatalogError, FileProviderRegistry, ProviderId};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Command {
    top: TopLevel,
    action: String,
    id: Option<String>,
    output: Option<String>,
    provider: Option<String>,
    driver: Option<String>,
    kind: Option<String>,
    base_url: Option<String>,
    key: Option<String>,
    models: Vec<String>,
    label: Option<String>,
    clear_models: bool,
}
pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let action = match scan.next_token() {
        Some(Token::Positional(v)) => v,
        _ => return Err(UsageError("expected catalog action".into())),
    };
    let mut c = Command {
        top,
        action,
        id: None,
        output: None,
        provider: None,
        driver: None,
        kind: None,
        base_url: None,
        key: None,
        models: vec![],
        label: None,
        clear_models: false,
    };
    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(v) if c.id.is_none() => c.id = Some(v),
            Token::LongFlag(flag) if flag == "clear-custom-models" && !c.clear_models => {
                c.clear_models = true;
            }
            Token::LongFlag(flag) => {
                let v = scan
                    .consume_value(true)
                    .map_err(|_| UsageError(format!("missing value for --{flag}")))?;
                match flag.as_str() {
                    "id" if top == TopLevel::Provider && c.action == "add" && c.id.is_none() => {
                        c.id = Some(v)
                    }
                    "output" if c.output.is_none() => c.output = Some(v),
                    "provider" if c.provider.is_none() => c.provider = Some(v),
                    "driver" if c.driver.is_none() => c.driver = Some(v),
                    "kind" if c.kind.is_none() => c.kind = Some(v),
                    "base-url" if c.base_url.is_none() => c.base_url = Some(v),
                    "api-key-env" if c.key.is_none() => c.key = Some(v),
                    "model" | "custom-model" => c.models.push(v),
                    "label" if c.label.is_none() => c.label = Some(v),
                    _ => return Err(UsageError(format!("unexpected option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid catalog arguments".into())),
        }
    }
    let mut seen = std::collections::HashSet::new();
    c.models.retain(|model| seen.insert(model.clone()));
    let output_ok = matches!(c.output.as_deref(), None | Some("text" | "json"));
    let save_opts = c.driver.is_some()
        || c.kind.is_some()
        || c.base_url.is_some()
        || c.key.is_some()
        || !c.models.is_empty()
        || c.label.is_some()
        || c.clear_models;
    let valid = output_ok
        && match (top, c.action.as_str()) {
            (TopLevel::Model, "list") => c.id.is_none() && !save_opts,
            (TopLevel::Model, "show") => c.id.is_some() && c.provider.is_none() && !save_opts,
            (TopLevel::Provider, "list") => c.id.is_none() && c.provider.is_none() && !save_opts,
            (TopLevel::Provider, "show" | "remove") => {
                c.id.is_some() && c.provider.is_none() && !save_opts && c.output.is_none()
            }
            (TopLevel::Provider, "refresh") => {
                c.provider.is_none() && !save_opts && c.output.is_none()
            }
            (TopLevel::Provider, "save") => {
                c.id.is_some()
                    && c.driver.is_some()
                    && c.provider.is_none()
                    && c.output.is_none()
                    && !c.clear_models
            }
            (TopLevel::Provider, "add") => {
                c.id.is_some()
                    && c.driver.is_some()
                    && c.provider.is_none()
                    && c.output.is_none()
                    && c.kind.is_none()
                    && c.base_url.is_none()
                    && !c.clear_models
            }
            (TopLevel::Provider, "update") => {
                c.id.is_some()
                    && (c.key.is_some()
                        || c.label.is_some()
                        || !c.models.is_empty()
                        || c.clear_models)
                    && c.provider.is_none()
                    && c.output.is_none()
                    && c.driver.is_none()
                    && c.kind.is_none()
                    && c.base_url.is_none()
            }
            _ => false,
        };
    if !valid {
        return Err(UsageError("invalid catalog arguments".into()));
    }
    if matches!(c.action.as_str(), "save" | "add") {
        let mut instance = providers::instance(
            c.id.as_deref().unwrap_or_default(),
            c.driver.as_deref().unwrap_or_default(),
            c.kind.as_deref(),
            c.base_url.clone(),
            c.key.clone(),
            c.models.clone(),
        )
        .map_err(|e| UsageError(e.to_string()))?;
        instance.label = c.label.clone();
        instance.validate().map_err(|e| UsageError(e.to_string()))?;
    }
    Ok(Box::new(c))
}
fn print_data<T: serde::Serialize>(data: &T, json: bool) -> Result<(), CatalogError> {
    if json {
        println!("{}", serde_json::to_string(data)?);
    } else {
        let value = serde_json::to_value(data)?;
        render_text(&value, 0);
    }
    Ok(())
}
fn render_text(value: &serde_json::Value, indent: usize) {
    let padding = " ".repeat(indent);
    match value {
        serde_json::Value::Array(items) => {
            for item in items {
                render_text(item, indent);
                if item.is_object() {
                    println!();
                }
            }
        }
        serde_json::Value::Object(fields) => {
            for (name, field) in fields {
                match field {
                    serde_json::Value::Array(_) | serde_json::Value::Object(_) => {
                        println!("{padding}{name}:");
                        render_text(field, indent + 2);
                    }
                    serde_json::Value::Null => {}
                    serde_json::Value::String(text) => println!("{padding}{name}: {text}"),
                    _ => println!("{padding}{name}: {field}"),
                }
            }
        }
        serde_json::Value::String(text) => println!("{padding}{text}"),
        _ => println!("{padding}{value}"),
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let result: Result<(), CatalogError> = async {
                let adapter = providers::CatalogProviders {
                    registry: FileProviderRegistry::open(&ctx.app_root)?,
                    probe: providers::probe(&ctx.env),
                    env: ctx.env.clone(),
                };
                let registry = &adapter.registry;
                match (self.top, self.action.as_str()) {
                    (TopLevel::Model, "list" | "show") => {
                        let mut models = registry.catalog()?.models;
                        if let Some(provider) = &self.provider {
                            let driver = if let Some(b) = providers::backend(provider) {
                                b
                            } else {
                                registry
                                    .get(&ProviderId::parse(provider)?)?
                                    .ok_or(CatalogError::Validation("provider_unknown"))?
                                    .driver
                            };
                            models.retain(|m| m.backend == driver);
                        }
                        if let Some(id) = &self.id {
                            models.retain(|m| &m.id == id);
                            if models.is_empty() {
                                return Err(CatalogError::ModelUnknown);
                            }
                            print_data(&models[0], self.output.as_deref() == Some("json"))?;
                        } else {
                            if self.output.as_deref() == Some("json") {
                                let mut value = serde_json::json!({"models": models});
                                value.sort_all_objects();
                                print_data(&value, true)?;
                            } else {
                                print_data(&models, false)?;
                            }
                        }
                    }
                    (TopLevel::Provider, "list") => {
                        let providers = registry.list()?;
                        if self.output.as_deref() == Some("json") {
                            let mut value = serde_json::json!({"providers": providers});
                            value.sort_all_objects();
                            print_data(&value, true)?
                        } else {
                            print_data(&providers, false)?
                        }
                    }
                    (TopLevel::Provider, "show") => {
                        let id = ProviderId::parse(self.id.as_deref().unwrap_or_default())?;
                        let p = registry
                            .get(&id)?
                            .ok_or(CatalogError::Validation("provider_unknown"))?;
                        let models: Vec<_> = registry
                            .catalog()?
                            .models
                            .into_iter()
                            .filter(|model| model.backend == p.driver)
                            .collect();
                        print_data(&serde_json::json!({"provider": p, "models": models}), false)?;
                    }
                    (TopLevel::Provider, "save" | "add") => {
                        let mut p = providers::instance(
                            self.id.as_deref().unwrap_or_default(),
                            self.driver.as_deref().unwrap_or_default(),
                            self.kind.as_deref(),
                            self.base_url,
                            self.key,
                            self.models,
                        )?;
                        p.label = self.label;
                        registry.save(p)?;
                    }
                    (TopLevel::Provider, "update") => {
                        let id = ProviderId::parse(self.id.as_deref().unwrap_or_default())?;
                        let mut p = registry
                            .get(&id)?
                            .ok_or(CatalogError::Validation("provider_unknown"))?;
                        if let Some(key) = self.key {
                            let key = noko_modelcatalog::EnvVarName::parse(&key)?;
                            match &mut p.kind {
                                noko_modelcatalog::ProviderKind::ApiKey { api_key_env, .. }
                                | noko_modelcatalog::ProviderKind::DecisionEngine {
                                    api_key_env,
                                    ..
                                } => *api_key_env = key,
                                _ => {
                                    return Err(CatalogError::Validation(
                                        "invalid_provider_options",
                                    ));
                                }
                            }
                        }
                        if let Some(label) = self.label {
                            p.label = Some(label);
                        }
                        if self.clear_models {
                            p.custom_models.clear();
                        }
                        for id in self.models {
                            if !p.custom_models.iter().any(|model| model.id == id) {
                                p.custom_models.push(noko_modelcatalog::CustomModel {
                                    label: id.clone(),
                                    id,
                                    options: Default::default(),
                                });
                            }
                        }
                        registry.save(p)?;
                    }
                    (TopLevel::Provider, "remove") => {
                        let id = ProviderId::parse(self.id.as_deref().unwrap_or_default())?;
                        if registry.get(&id)?.is_none() {
                            return Err(CatalogError::Validation("provider_unknown"));
                        }
                        registry.remove(&id)?;
                        print_data(&registry.list()?, false)?;
                    }
                    (TopLevel::Provider, "refresh") => {
                        let instances = registry.list()?;
                        if let Some(id) = &self.id {
                            ProviderId::parse(id)?;
                            if !instances.iter().any(|p| p.id.as_str() == id) {
                                return Err(CatalogError::Validation("provider_unknown"));
                            }
                        }
                        let probe = &adapter.probe;
                        for p in instances
                            .into_iter()
                            .filter(|p| self.id.as_deref().is_none_or(|id| id == p.id.as_str()))
                        {
                            let report = probe.availability(&p, &ctx.env).await;
                            registry.record_report(report.clone())?;
                            print_data(&report, false)?;
                        }
                    }
                    _ => unreachable!(),
                }
                Ok(())
            }
            .await;
            match result {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    eprintln!("{e}");
                    if matches!(e, CatalogError::Validation(reason) if reason != "provider_unknown")
                    {
                        ExitStatus::Usage
                    } else {
                        ExitStatus::Failure
                    }
                }
            }
        })
    }
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Model => "Usage: noko model <list|show> [arguments]",
        TopLevel::Provider => {
            "Usage: noko provider <list|show|add|save|update|remove|refresh> [arguments]"
        }
        _ => unreachable!(),
    }
}
