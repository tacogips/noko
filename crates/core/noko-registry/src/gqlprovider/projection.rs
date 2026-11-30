//! Projection and authenticated expansion of retained definition fields.
use super::{
    policy::{DEFINITION_LIMIT, definition_fits, display_text, references_fit},
    retain::{InvalidRetain, RetainContext, placeholder, verify},
};
use noko_redact::Redactor;
use ring::digest::{SHA256, digest};
use serde::Serialize;
use serde_json::{Map, Value};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    io::{self, Write},
};

fn escaped(key: &str) -> String {
    key.replace('~', "~0").replace('/', "~1")
}

fn is_handle(object: &Map<String, Value>) -> bool {
    object.contains_key("$nokoRetain") || object.contains_key("$rielaRetain")
}

fn contains_handle(value: &Value) -> bool {
    match value {
        Value::Object(o) => is_handle(o) || o.values().any(contains_handle),
        Value::Array(a) => a.iter().any(contains_handle),
        _ => false,
    }
}

#[derive(PartialEq, Eq)]
enum Exposure {
    Structural,
    Text,
    Sensitive,
}

fn exposure(path: &str, authoring: bool) -> Exposure {
    let s: Vec<_> = path.split('/').skip(1).collect();
    let index = |s: &str| s.parse::<usize>().is_ok();
    if matches!(
        s.as_slice(),
        ["description"] | ["steps", _, "description"] | ["steps", _, "transitions", _, "label"]
    ) {
        return Exposure::Text;
    }
    if authoring
        && matches!(s.as_slice(), ["nodes", n, "addon", "config", "promptTemplate" | "model"] if index(n))
    {
        return Exposure::Text;
    }
    let structural = match s.as_slice() {
        [
            "id" | "workflowId" | "schemaVersion" | "entryStepId" | "managerStepId" | "defaults"
            | "nodes" | "steps",
        ] => true,
        [
            "defaults",
            "nodeTimeoutMs" | "maxLoopIterations" | "fanoutConcurrency",
        ] => true,
        ["nodes", n] | ["steps", n] if index(n) => true,
        [
            "nodes",
            n,
            "id" | "nodeFile" | "kind" | "nodeRef" | "execution",
        ] if index(n) => true,
        ["nodes", n, "nodeRef", "workflowId" | "nodeId"] if index(n) => true,
        ["nodes", n, "execution", "mode" | "decisionBy"] if index(n) => true,
        [
            "steps",
            n,
            "id" | "stepFile" | "nodeId" | "role" | "timeoutMs" | "stallTimeoutMs"
            | "failurePolicy" | "promptVariant" | "sessionPolicy" | "transitions",
        ] if index(n) => true,
        ["steps", n, "sessionPolicy", "mode" | "inheritFromStepId"] if index(n) => true,
        ["steps", n, "transitions", t] if index(n) && index(t) => true,
        [
            "steps",
            n,
            "transitions",
            t,
            "toStepId" | "toWorkflowId" | "resumeStepId",
        ] if index(n) && index(t) => true,
        ["steps", n, "placement"]
        | ["steps", n, "placement", "workspace" | "target" | "exports"]
        | ["steps", n, "placement", "target", "workerId" | "group"]
            if authoring && index(n) =>
        {
            true
        }
        ["steps", n, "placement", "exports", i] if authoring && index(n) && index(i) => true,
        ["nodes", n, "addon"] | ["nodes", n, "addon", "name" | "version" | "config"]
            if authoring && index(n) =>
        {
            true
        }
        _ => false,
    };
    if structural {
        Exposure::Structural
    } else {
        Exposure::Sensitive
    }
}

fn project_at(
    key: &[u8],
    ctx: &RetainContext<'_>,
    value: &Value,
    path: &str,
    authoring: bool,
    redactor: &Redactor,
) -> Result<Value, InvalidRetain> {
    match value {
        Value::Object(object) => {
            let mut out = Map::new();
            for (name, child) in object {
                let p = format!("{path}/{}", escaped(name));
                let result = match exposure(&p, authoring) {
                    Exposure::Structural => project_at(key, ctx, child, &p, authoring, redactor)?,
                    Exposure::Text => {
                        match child
                            .as_str()
                            .and_then(|text| display_text(text, redactor, authoring))
                        {
                            Some(text) => Value::String(text),
                            None => placeholder(key, ctx, &p, child)?,
                        }
                    }
                    Exposure::Sensitive => placeholder(key, ctx, &p, child)?,
                };
                out.insert(name.clone(), result);
            }
            Ok(Value::Object(out))
        }
        Value::Array(values) => values
            .iter()
            .enumerate()
            .map(|(i, v)| project_at(key, ctx, v, &format!("{path}/{i}"), authoring, redactor))
            .collect(),
        Value::String(s) => match display_text(s, redactor, true) {
            Some(_) => Ok(value.clone()),
            None => placeholder(key, ctx, path, value),
        },
        _ => Ok(value.clone()),
    }
}

/// Project a definition for a web principal; authoring exposes safe editor text.
pub fn project(
    key: &[u8],
    context: &RetainContext<'_>,
    value: &Value,
    authoring: bool,
    redactor: &Redactor,
) -> Result<Value, InvalidRetain> {
    if !definition_fits(value) || !references_fit(value) {
        return Err(InvalidRetain);
    }
    let output = project_at(key, context, value, "", authoring, redactor)?;
    if serde_json::to_vec(&output)
        .map_err(|_| InvalidRetain)?
        .len()
        > DEFINITION_LIMIT
    {
        return Err(InvalidRetain);
    }
    Ok(output)
}

// A candidate only borrows retained data. An authenticated candidate stays
// eligible for selection regardless of its eventual output size.
enum Expansion<'a> {
    Borrowed(&'a Value),
    Object(Vec<(&'a str, Expansion<'a>)>),
    Array(Vec<Expansion<'a>>),
}

impl Expansion<'_> {
    fn matches(&self, original: &Value) -> bool {
        match (self, original) {
            (Self::Borrowed(value), _) => *value == original,
            (Self::Object(fields), Value::Object(original)) => {
                fields.len() == original.len()
                    && fields.iter().all(|(name, value)| {
                        original.get(*name).is_some_and(|old| value.matches(old))
                    })
            }
            (Self::Array(items), Value::Array(original)) => {
                items.len() == original.len()
                    && items
                        .iter()
                        .zip(original)
                        .all(|(item, old)| item.matches(old))
            }
            _ => false,
        }
    }

    fn account(&self, budget: &mut OutputBudget) -> Result<(), InvalidRetain> {
        match self {
            Self::Borrowed(value) => budget.json(value),
            Self::Object(fields) => {
                budget.collection(fields.len())?;
                for (name, value) in fields {
                    budget.field(name)?;
                    value.account(budget)?;
                }
                Ok(())
            }
            Self::Array(items) => {
                budget.collection(items.len())?;
                for item in items {
                    item.account(budget)?;
                }
                Ok(())
            }
        }
    }

    fn materialize(self) -> Value {
        match self {
            Self::Borrowed(value) => value.clone(),
            Self::Object(fields) => Value::Object(
                fields
                    .into_iter()
                    .map(|(name, value)| (name.to_owned(), value.materialize()))
                    .collect(),
            ),
            Self::Array(items) => Value::Array(items.into_iter().map(Self::materialize).collect()),
        }
    }
}

struct OutputBudget {
    remaining: Option<usize>,
}

impl OutputBudget {
    fn speculative() -> Self {
        Self { remaining: None }
    }

    fn charge(&mut self, bytes: usize) -> Result<(), InvalidRetain> {
        if let Some(remaining) = &mut self.remaining {
            *remaining = remaining.checked_sub(bytes).ok_or(InvalidRetain)?;
        }
        Ok(())
    }

    fn collection(&mut self, entries: usize) -> Result<(), InvalidRetain> {
        self.charge(2)?; // Opening and closing delimiters.
        self.charge(entries.saturating_sub(1)) // Commas.
    }

    fn field(&mut self, name: &str) -> Result<(), InvalidRetain> {
        self.json(name)?;
        self.charge(1) // Colon between key and value.
    }

    fn json(&mut self, value: &(impl Serialize + ?Sized)) -> Result<(), InvalidRetain> {
        if self.remaining.is_some() {
            serde_json::to_writer(self, value).map_err(|_| InvalidRetain)?;
        }
        Ok(())
    }
}

impl Write for OutputBudget {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.charge(bytes.len())
            .map_err(|_| io::Error::other("expanded definition exceeds size limit"))?;
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn retain_index_key(value: &Value) -> Result<[u8; 32], InvalidRetain> {
    let object = value.as_object().ok_or(InvalidRetain)?;
    if object.len() != 1 {
        return Err(InvalidRetain);
    }
    let tag = object
        .get("$nokoRetain")
        .or_else(|| object.get("$rielaRetain"))
        .and_then(Value::as_str)
        .ok_or(InvalidRetain)?;
    digest(&SHA256, tag.as_bytes())
        .as_ref()
        .try_into()
        .map_err(|_| InvalidRetain)
}

fn expand_identified_items<'a>(
    key: &[u8],
    ctx: &RetainContext<'_>,
    current: &'a Value,
    values: &'a [Value],
    path: &str,
    budget: &mut OutputBudget,
) -> Result<Expansion<'a>, InvalidRetain> {
    let original = current
        .pointer(path)
        .and_then(Value::as_array)
        .ok_or(InvalidRetain)?;
    let mut original_ids = BTreeMap::new();
    for (index, item) in original.iter().enumerate() {
        if let Some(value @ Value::String(id)) = item.get("id") {
            original_ids
                .entry(id.as_str())
                .and_modify(|entry| *entry = None)
                .or_insert(Some((index, value)));
        }
    }

    // Index the original ID pointers once. The index locates a candidate;
    // verification still authenticates its exact pointer, value and context.
    let mut retained_ids = BTreeMap::new();
    if values
        .iter()
        .any(|item| item.get("id").is_some_and(contains_handle))
    {
        for (id, entry) in &original_ids {
            if let Some((index, value)) = entry {
                let handle = placeholder(key, ctx, &format!("{path}/{index}/id"), value)?;
                if retained_ids
                    .insert(retain_index_key(&handle)?, (*id, *index, *value))
                    .is_some()
                {
                    return Err(InvalidRetain);
                }
            }
        }
    }

    let mut seen = BTreeSet::new();
    let mut output = Vec::with_capacity(values.len());
    for (index, item) in values.iter().enumerate() {
        let source = match item.get("id") {
            Some(Value::String(id)) => {
                if !seen.insert(id.as_str()) {
                    return Err(InvalidRetain);
                }
                if contains_handle(item) {
                    original_ids
                        .get(id.as_str())
                        .and_then(|entry| entry.as_ref())
                        .ok_or(InvalidRetain)?
                        .0
                } else {
                    index
                }
            }
            Some(handle) if contains_handle(handle) => {
                let &(id, source, original_id) = retained_ids
                    .get(&retain_index_key(handle)?)
                    .ok_or(InvalidRetain)?;
                verify(
                    key,
                    ctx,
                    &format!("{path}/{source}/id"),
                    original_id,
                    handle,
                )?;
                if !seen.insert(id) {
                    return Err(InvalidRetain);
                }
                source
            }
            _ if contains_handle(item) => return Err(InvalidRetain),
            _ => index,
        };
        output.push(expand_at(
            key,
            ctx,
            current,
            item,
            &format!("{path}/{source}"),
            budget,
        )?);
    }
    Ok(Expansion::Array(output))
}

fn first_route_handle(value: &Value, path: String) -> Option<(String, &Value)> {
    match value {
        Value::Object(fields) if is_handle(fields) => Some((path, value)),
        Value::Object(fields) => fields.iter().find_map(|(name, child)| {
            first_route_handle(child, format!("{path}/{}", escaped(name)))
        }),
        Value::Array(items) => items
            .iter()
            .enumerate()
            .find_map(|(index, child)| first_route_handle(child, format!("{path}/{index}"))),
        _ => None,
    }
}

type RouteTagIndex = HashMap<[u8; 32], Option<usize>>;

struct RouteIndex<'a> {
    key: &'a [u8],
    context: &'a RetainContext<'a>,
    by_pointer: HashMap<String, RouteTagIndex>,
}

impl RouteIndex<'_> {
    fn add_route_fields(
        &mut self,
        value: &Value,
        source: usize,
        original_path: &str,
        relative: &str,
    ) -> Result<(), InvalidRetain> {
        #[cfg(test)]
        ROUTE_INDEX_WORK.with(|work| work.borrow_mut().visited += 1);

        let bucket = self.by_pointer.get_mut(relative);
        // A pointer containing NUL cannot have a valid retain handle.
        if let Some(bucket) = bucket
            && !relative.contains('\0')
        {
            #[cfg(test)]
            ROUTE_INDEX_WORK.with(|work| work.borrow_mut().signed += 1);

            let pointer = format!("{original_path}{relative}");
            let handle = placeholder(self.key, self.context, &pointer, value)?;
            bucket
                .entry(retain_index_key(&handle)?)
                .and_modify(|source| *source = None)
                .or_insert(Some(source));
        }
        match value {
            Value::Object(fields) => {
                for (name, child) in fields {
                    let path = format!("{relative}/{}", escaped(name));
                    self.add_route_fields(child, source, original_path, &path)?;
                }
            }
            Value::Array(items) => {
                for (index, child) in items.iter().enumerate() {
                    let path = format!("{relative}/{index}");
                    self.add_route_fields(child, source, original_path, &path)?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn source(&self, pointer: &str, handle: &Value) -> Result<usize, InvalidRetain> {
        let tag = retain_index_key(handle)?;
        self.by_pointer
            .get(pointer)
            .and_then(|bucket| bucket.get(&tag))
            .copied()
            .flatten()
            .ok_or(InvalidRetain)
    }
}

fn expand_transitions<'a>(
    key: &[u8],
    ctx: &RetainContext<'_>,
    current: &'a Value,
    values: &'a [Value],
    path: &str,
    budget: &mut OutputBudget,
) -> Result<Expansion<'a>, InvalidRetain> {
    let original = current
        .pointer(path)
        .and_then(Value::as_array)
        .ok_or(InvalidRetain)?;
    let selectors: Vec<_> = values
        .iter()
        .map(|value| first_route_handle(value, String::new()))
        .collect();
    let mut index = RouteIndex {
        key,
        context: ctx,
        by_pointer: HashMap::new(),
    };
    for (pointer, _) in selectors.iter().flatten() {
        if !index.by_pointer.contains_key(pointer) {
            index
                .by_pointer
                .insert(pointer.clone(), RouteTagIndex::new());
        }
    }
    for (source, route) in original.iter().enumerate() {
        if route.is_object() {
            index.add_route_fields(route, source, &format!("{path}/{source}"), "")?;
        }
    }

    let mut output = Vec::with_capacity(values.len());
    for (position, (route, selector)) in values.iter().zip(selectors).enumerate() {
        if let Some((relative, handle)) = selector {
            let source = index.source(&relative, handle)?;
            let candidate = format!("{path}/{source}");
            let submitted = route.as_object().ok_or(InvalidRetain)?;
            let original = original[source].as_object().ok_or(InvalidRetain)?;
            if !matches_transition_target(key, ctx, current, submitted, original, &candidate) {
                return Err(InvalidRetain);
            }
            let expanded = expand_at(
                key,
                ctx,
                current,
                route,
                &candidate,
                &mut OutputBudget::speculative(),
            )?;
            expanded.account(budget)?;
            output.push(expanded);
        } else {
            output.push(expand_at(
                key,
                ctx,
                current,
                route,
                &format!("{path}/{position}"),
                budget,
            )?);
        }
    }
    Ok(Expansion::Array(output))
}

#[cfg(test)]
#[derive(Debug, Default, PartialEq, Eq)]
struct RouteIndexWork {
    visited: usize,
    signed: usize,
    candidates: usize,
}

#[cfg(test)]
std::thread_local! {
    static ROUTE_INDEX_WORK: std::cell::RefCell<RouteIndexWork> = std::cell::RefCell::default();
}

fn matches_transition_target(
    key: &[u8],
    ctx: &RetainContext<'_>,
    current: &Value,
    submitted: &Map<String, Value>,
    original: &Map<String, Value>,
    path: &str,
) -> bool {
    #[cfg(test)]
    ROUTE_INDEX_WORK.with(|work| work.borrow_mut().candidates += 1);

    ["toStepId", "toWorkflowId", "resumeStepId"]
        .iter()
        .all(|field| {
            let proposed = submitted.get(*field);
            let existing = original.get(*field);
            match proposed {
                Some(handle) if contains_handle(handle) => {
                    let Some(existing) = existing else {
                        return false;
                    };
                    expand_at(
                        key,
                        ctx,
                        current,
                        handle,
                        &format!("{path}/{field}"),
                        &mut OutputBudget::speculative(),
                    )
                    .is_ok_and(|resolved| resolved.matches(existing))
                }
                _ => proposed == existing,
            }
        })
}

fn expand_at<'a>(
    key: &[u8],
    ctx: &RetainContext<'_>,
    current: &'a Value,
    value: &'a Value,
    path: &str,
    budget: &mut OutputBudget,
) -> Result<Expansion<'a>, InvalidRetain> {
    match value {
        Value::Object(o) if is_handle(o) => {
            let original = current.pointer(path).ok_or(InvalidRetain)?;
            budget.json(original)?;
            verify(key, ctx, path, original, value)?;
            Ok(Expansion::Borrowed(original))
        }
        Value::Object(o) => {
            budget.collection(o.len())?;
            let mut fields = Vec::with_capacity(o.len());
            for (name, value) in o {
                budget.field(name)?;
                fields.push((
                    name.as_str(),
                    expand_at(
                        key,
                        ctx,
                        current,
                        value,
                        &format!("{path}/{}", escaped(name)),
                        budget,
                    )?,
                ));
            }
            Ok(Expansion::Object(fields))
        }
        Value::Array(values)
            if matches!(path, "/nodes" | "/steps") && values.iter().any(contains_handle) =>
        {
            budget.collection(values.len())?;
            expand_identified_items(key, ctx, current, values, path, budget)
        }
        Value::Array(values) => {
            budget.collection(values.len())?;
            let segments: Vec<_> = path.split('/').collect();
            if matches!(segments.as_slice(), ["", "steps", _, "transitions"])
                && values.iter().any(contains_handle)
            {
                return expand_transitions(key, ctx, current, values, path, budget);
            }
            let items = values
                .iter()
                .enumerate()
                .map(|(index, item)| {
                    expand_at(key, ctx, current, item, &format!("{path}/{index}"), budget)
                })
                .collect::<Result<Vec<_>, _>>()?;
            Ok(Expansion::Array(items))
        }
        _ => {
            budget.json(value)?;
            Ok(Expansion::Borrowed(value))
        }
    }
}

/// Expand authenticated handles against the original snapshot before mutation.
pub fn expand(
    key: &[u8],
    context: &RetainContext<'_>,
    current: &Value,
    submitted: &Value,
) -> Result<Value, InvalidRetain> {
    expand_with_limit(key, context, current, submitted, DEFINITION_LIMIT)
}

fn expand_with_limit(
    key: &[u8],
    context: &RetainContext<'_>,
    current: &Value,
    submitted: &Value,
    limit: usize,
) -> Result<Value, InvalidRetain> {
    let mut budget = OutputBudget {
        remaining: Some(limit),
    };
    let expansion = expand_at(key, context, current, submitted, "", &mut budget)?;
    Ok(expansion.materialize())
}

/// Whether a proposed registration contains any retain handle.
pub fn has_handles(value: &Value) -> bool {
    contains_handle(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn reset_route_work() {
        ROUTE_INDEX_WORK.with(|work| *work.borrow_mut() = RouteIndexWork::default());
    }

    fn assert_route_work(visited: usize, signed: usize, candidates: usize) {
        ROUTE_INDEX_WORK.with(|work| {
            assert_eq!(
                *work.borrow(),
                RouteIndexWork {
                    visited,
                    signed,
                    candidates,
                }
            );
        });
    }

    #[test]
    fn same_destination_routes_authenticate_one_candidate_per_submission() {
        let key = b"test key";
        let context = RetainContext {
            principal_id: "ask",
            origin_id: "origin",
            revision: "revision",
        };
        for count in [16, 128] {
            let routes: Vec<_> = (0..count)
                .map(|index| json!({"toStepId":"next", "condition":format!("payload.choice == {index}")}))
                .collect();
            let current = json!({"steps": [{"id": "start", "transitions": routes}]});
            let redactor = Redactor::new();
            let mut submitted = project(key, &context, &current, true, &redactor).unwrap();
            let mut expected = current.clone();
            for definition in [&mut submitted, &mut expected] {
                definition["steps"][0]["transitions"]
                    .as_array_mut()
                    .unwrap()
                    .reverse();
            }
            reset_route_work();
            assert_eq!(
                expand(key, &context, &current, &submitted).unwrap(),
                expected
            );
            assert_route_work(3 * count, count, count);
        }
    }

    #[test]
    fn route_index_walks_sparse_nested_selectors_and_checks_remaining_handles() {
        let key = b"test key";
        let context = RetainContext {
            principal_id: "ask",
            origin_id: "origin",
            revision: "revision",
        };
        const COUNT: usize = 64;
        let routes: Vec<_> = (0..COUNT)
            .map(|index| {
                let field = format!("branch/{index}~");
                json!({
                    "toStepId": "next",
                    "meta": {(field): [false, format!("private value {index}")]},
                    "other": "common",
                    "tag": "common"
                })
            })
            .collect();
        let current = json!({"steps": [{"id": "start", "transitions": routes}]});
        let mut submitted = current.clone();
        for index in 0..COUNT {
            let route_path = format!("/steps/0/transitions/{index}");
            let selector_path = format!("{route_path}/meta/branch~1{index}~0/1");
            let mut handle = placeholder(
                key,
                &context,
                &selector_path,
                current.pointer(&selector_path).unwrap(),
            )
            .unwrap();
            if index == 0 {
                handle = json!({"$rielaRetain": handle["$nokoRetain"]});
            }
            *submitted.pointer_mut(&selector_path).unwrap() = handle;
        }
        let mut expected = current.clone();
        for definition in [&mut submitted, &mut expected] {
            definition["steps"][0]["transitions"]
                .as_array_mut()
                .unwrap()
                .reverse();
        }
        reset_route_work();
        assert_eq!(
            expand(key, &context, &current, &submitted).unwrap(),
            expected
        );
        assert_route_work(8 * COUNT, COUNT, COUNT);

        let other_path = format!("/steps/0/transitions/{}/other", COUNT - 1);
        submitted["steps"][0]["transitions"][0]["tag"] =
            placeholder(key, &context, &other_path, &json!("common")).unwrap();
        assert!(expand(key, &context, &current, &submitted).is_err());
    }

    #[test]
    fn repeated_retained_route_is_charged_before_materialization() {
        let key = b"test key";
        let context = RetainContext {
            principal_id: "ask",
            origin_id: "origin",
            revision: "revision",
        };
        let current = json!({
            "description": "short",
            "steps": [{"id": "start", "transitions": [
                {"toStepId": "next", "condition": {"a\t\"": ["é\n\u{1}\\", true]}}
            ]}]
        });
        let mut submitted = project(key, &context, &current, true, &Redactor::new()).unwrap();
        submitted["description"] = json!("edited\t\"界");
        let mut expected = current.clone();
        expected["description"] = submitted["description"].clone();
        let one = serde_json::to_vec(&expected).unwrap().len();
        assert_eq!(
            expand_with_limit(key, &context, &current, &submitted, one).unwrap(),
            expected
        );

        for value in [&mut submitted, &mut expected] {
            let routes = value["steps"][0]["transitions"].as_array_mut().unwrap();
            routes.push(routes[0].clone());
        }
        let two = serde_json::to_vec(&expected).unwrap().len();
        let mut budget = OutputBudget {
            remaining: Some(two - 1),
        };
        assert!(expand_at(key, &context, &current, &submitted, "", &mut budget).is_err());
        assert_eq!(
            expand_with_limit(key, &context, &current, &submitted, two).unwrap(),
            expected
        );
    }
}
