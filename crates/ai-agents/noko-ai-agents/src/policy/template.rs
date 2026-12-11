use super::PolicyError;
use serde_json::Value;
use std::collections::BTreeMap;
pub type TemplateValues = BTreeMap<String, Value>;
fn lookup<'a>(root: &'a TemplateValues, path: &str) -> Option<&'a Value> {
    let mut parts = path.split('.');
    let mut current = root.get(parts.next()?)?;
    for part in parts {
        current = current.get(part)?;
    }
    Some(current)
}
pub fn resolve_arguments(
    templates: &[String],
    trusted: &TemplateValues,
    merged: &TemplateValues,
) -> Result<Vec<String>, PolicyError> {
    let mut output = Vec::new();
    for template in templates {
        let mut refs = Vec::new();
        let mut rest = template.as_str();
        while let Some(start) = rest.find("{{") {
            let after = &rest[start + 2..];
            let Some(end) = after.find("}}") else {
                break;
            };
            refs.push(after[..end].trim());
            rest = &after[end + 2..];
        }
        let mut bindings = Vec::new();
        for path in &refs {
            let value = lookup(trusted, path)
                .filter(|v| !v.is_null())
                .ok_or_else(|| PolicyError::TemplateResolutionFailed((*path).to_owned()))?;
            bindings.push((*path, value));
        }
        for (path, value) in &bindings {
            if lookup(merged, path).is_some_and(|other| other != *value) {
                return Err(PolicyError::PolicyBlocked((*path).to_owned()));
            }
        }
        let mut rendered = String::new();
        let mut remaining = template.as_str();
        for (_, value) in &bindings {
            let start = remaining.find("{{").unwrap_or(remaining.len());
            rendered.push_str(&remaining[..start]);
            let tail = &remaining[start + 2..];
            let end = tail.find("}}").unwrap_or(tail.len());
            match value {
                Value::String(text) => rendered.push_str(text),
                _ => {
                    let mut value = (**value).clone();
                    value.sort_all_objects();
                    rendered.push_str(&value.to_string());
                }
            }
            remaining = &tail[end + 2..];
        }
        rendered.push_str(remaining);
        if rendered.contains('\0') || rendered.len() > 65_536 {
            return Err(PolicyError::InvalidInput(
                "argument contains NUL or exceeds size limit".into(),
            ));
        }
        if !refs.is_empty()
            && ((!template.contains('\n') && rendered.contains('\n'))
                || (!template.contains('\r') && rendered.contains('\r'))
                || (template.starts_with("{{") && rendered.starts_with('-')))
        {
            return Err(PolicyError::PolicyBlocked(
                "unsafe rendered argument".into(),
            ));
        }
        output.push(rendered);
    }
    Ok(output)
}
