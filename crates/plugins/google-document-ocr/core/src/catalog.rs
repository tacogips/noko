use serde_json::{Map, Value};
use std::collections::BTreeMap;

use crate::discovery::DiscoveryVersion;

/// Execution authority required for a discovery method.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OcrCapability {
    Reader,
    Writer,
    Deleter,
}

/// Validated path and query parameters.
pub type ValidatedParameters = (BTreeMap<String, String>, Vec<(String, String)>);

/// The executable properties of one discovery method.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MethodSpec {
    pub id: String,
    pub http_method: String,
    pub path: String,
    pub capability: OcrCapability,
    parameters: Map<String, Value>,
}

impl MethodSpec {
    /// Whether this method supports page-token pagination.
    #[must_use]
    pub fn is_pageable(&self) -> bool {
        self.id.ends_with(".listDocuments")
            || self
                .parameters
                .get("pageToken")
                .and_then(|p| p.get("location"))
                .and_then(Value::as_str)
                == Some("query")
    }

    /// Validate supplied discovery parameters and separate path parameters from query pairs.
    pub fn validate_parameters(
        &self,
        params: &[(String, String)],
    ) -> Result<ValidatedParameters, String> {
        let mut paths = BTreeMap::new();
        let mut query = Vec::new();
        let mut counts = BTreeMap::<&str, usize>::new();
        for (key, value) in params {
            if matches!(
                key.as_str(),
                "access_token" | "oauth_token" | "key" | "callback"
            ) || (key == "alt" && value != "json")
            {
                return Err(format!("unsupported parameter: {key}"));
            }
            let definition = self
                .parameters
                .get(key)
                .ok_or_else(|| format!("unknown parameter: {key}"))?;
            let count = counts.entry(key).or_default();
            *count += 1;
            if *count > 1 && definition.get("repeated").and_then(Value::as_bool) != Some(true) {
                return Err(format!("duplicate parameter: {key}"));
            }
            if value.is_empty() {
                return Err(format!("empty parameter: {key}"));
            }
            if let Some(pattern) = definition.get("pattern").and_then(Value::as_str) {
                let regex = regex::Regex::new(&format!("^(?:{pattern})$"))
                    .map_err(|_| "invalid discovery pattern")?;
                if !regex.is_match(value) {
                    return Err(format!("invalid parameter: {key}"));
                }
            }
            if let Some(values) = definition.get("enum").and_then(Value::as_array)
                && !values.iter().any(|entry| entry.as_str() == Some(value))
            {
                return Err(format!("invalid parameter: {key}"));
            }
            match definition.get("location").and_then(Value::as_str) {
                Some("path") => {
                    if value.split('/').any(|segment| {
                        segment.is_empty()
                            || segment == "."
                            || segment == ".."
                            || segment.chars().any(char::is_control)
                    }) {
                        return Err(format!("invalid path parameter: {key}"));
                    }
                    paths.insert(key.clone(), value.clone());
                }
                Some("query") => query.push((key.clone(), value.clone())),
                _ => return Err("invalid discovery parameter location".into()),
            }
        }
        for (key, definition) in &self.parameters {
            if definition.get("required").and_then(Value::as_bool) == Some(true)
                && !counts.contains_key(key.as_str())
            {
                return Err(format!("missing parameter: {key}"));
            }
        }
        Ok((paths, query))
    }
}

/// Classify delete operations before reads, including POST batch deletion.
#[must_use]
pub fn classify(http_method: &str, method_id: &str) -> OcrCapability {
    if http_method.eq_ignore_ascii_case("DELETE") || method_id.ends_with(".batchDeleteDocuments") {
        OcrCapability::Deleter
    } else if http_method.eq_ignore_ascii_case("GET") || method_id.ends_with(".listDocuments") {
        OcrCapability::Reader
    } else {
        OcrCapability::Writer
    }
}

fn collect(
    value: &Value,
    global: &Map<String, Value>,
    result: &mut Vec<MethodSpec>,
) -> Result<(), String> {
    if let Some(methods) = value.get("methods").and_then(Value::as_object) {
        for method in methods.values() {
            let field = |name: &str| {
                method
                    .get(name)
                    .and_then(Value::as_str)
                    .ok_or_else(|| format!("discovery method missing {name}"))
            };
            let id = field("id")?.to_owned();
            let http_method = field("httpMethod")?.to_owned();
            let path = field("path")?.to_owned();
            let capability = classify(&http_method, &id);
            let mut parameters = global.clone();
            if let Some(local) = method.get("parameters").and_then(Value::as_object) {
                parameters.extend(local.clone());
            }
            result.push(MethodSpec {
                id,
                http_method,
                path,
                capability,
                parameters,
            });
        }
    }
    if let Some(resources) = value.get("resources").and_then(Value::as_object) {
        for resource in resources.values() {
            collect(resource, global, result)?;
        }
    }
    Ok(())
}

fn catalog_slice(version: DiscoveryVersion) -> Result<&'static [MethodSpec], String> {
    static V1: std::sync::OnceLock<Result<Vec<MethodSpec>, String>> = std::sync::OnceLock::new();
    static V1BETA3: std::sync::OnceLock<Result<Vec<MethodSpec>, String>> =
        std::sync::OnceLock::new();
    let raw = version.raw();
    if !version.verify(raw.as_bytes()) {
        return Err("discovery integrity check failed".into());
    }
    let cell = match version {
        DiscoveryVersion::V1 => &V1,
        DiscoveryVersion::V1beta3 => &V1BETA3,
    };
    cell.get_or_init(|| {
        let value: Value = serde_json::from_str(raw).map_err(|e| e.to_string())?;
        let mut methods = Vec::new();
        let global = value
            .get("parameters")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        collect(&value, &global, &mut methods)?;
        Ok(methods)
    })
    .as_ref()
    .map(Vec::as_slice)
    .map_err(Clone::clone)
}

/// Parse the verified discovery catalog without modifying its original bytes.
pub fn catalog(version: DiscoveryVersion) -> Result<Vec<MethodSpec>, String> {
    Ok(catalog_slice(version)?.to_vec())
}

/// Look up an exact discovery method ID.
pub fn find_method(version: DiscoveryVersion, id: &str) -> Result<Option<MethodSpec>, String> {
    let qualified = if id.starts_with("documentai.") {
        id.to_owned()
    } else {
        format!("documentai.{id}")
    };
    Ok(catalog_slice(version)?
        .iter()
        .find(|method| method.id == qualified)
        .cloned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discovery_parameters_are_checked_and_routed() {
        let m = find_method(DiscoveryVersion::V1, "projects.locations.processors.list")
            .unwrap()
            .unwrap();
        let valid = vec![
            ("parent".into(), "projects/p/locations/us".into()),
            ("pageSize".into(), "10".into()),
        ];
        let (paths, query) = m.validate_parameters(&valid).unwrap();
        assert_eq!(
            paths.get("parent").map(String::as_str),
            Some("projects/p/locations/us")
        );
        assert_eq!(query, vec![("pageSize".into(), "10".into())]);
        assert!(m.validate_parameters(&[]).is_err());
        for extra in [
            ("unknown", "x"),
            ("access_token", "x"),
            ("alt", "media"),
            ("pageSize", "11"),
        ] {
            let mut values = valid.clone();
            values.push((extra.0.into(), extra.1.into()));
            assert!(m.validate_parameters(&values).is_err());
        }
        assert!(
            m.validate_parameters(&[("parent".into(), "projects/p/locations/../x".into())])
                .is_err()
        );
    }

    #[test]
    fn catalog_methods_and_classification() {
        assert_eq!(catalog(DiscoveryVersion::V1).unwrap().len(), 42);
        assert_eq!(
            find_method(DiscoveryVersion::V1, "projects.locations.processors.list").unwrap(),
            find_method(
                DiscoveryVersion::V1,
                "documentai.projects.locations.processors.list"
            )
            .unwrap()
        );
        assert!(
            find_method(DiscoveryVersion::V1, "projects.locations.processors.list")
                .unwrap()
                .is_some()
        );
        assert_eq!(catalog(DiscoveryVersion::V1beta3).unwrap().len(), 48);
        assert_eq!(
            classify("DELETE", "x.listDocuments"),
            OcrCapability::Deleter
        );
        assert_eq!(
            classify("POST", "x.batchDeleteDocuments"),
            OcrCapability::Deleter
        );
        assert_eq!(classify("POST", "x.listDocuments"), OcrCapability::Reader);
        assert_eq!(classify("GET", "x.get"), OcrCapability::Reader);
        assert_eq!(classify("POST", "x.process"), OcrCapability::Writer);
    }
}
