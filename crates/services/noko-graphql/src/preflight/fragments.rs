//! Resolve the fragment dependency graph once without expanding repeated spreads.

use std::collections::HashMap;

use async_graphql_parser::types::{ExecutableDocument, Selection, SelectionSet};

use super::{
    GraphqlError,
    limits::{MAX_NESTING, MAX_SELECTION_WORK},
};

pub(super) type Fragment<'a> = (&'a str, &'a SelectionSet);

pub(super) fn validate(document: &ExecutableDocument) -> Result<Vec<Fragment<'_>>, GraphqlError> {
    let mut dependencies = HashMap::new();
    for (name, fragment) in &document.fragments {
        let spreads = spreads_in(&fragment.node.selection_set.node);
        if spreads
            .iter()
            .any(|name| !document.fragments.contains_key(*name))
        {
            return Err(GraphqlError::InvalidDocument);
        }
        dependencies.insert(name.as_str(), spreads);
    }
    for (_, operation) in document.operations.iter() {
        let spreads = spreads_in(&operation.node.selection_set.node);
        if spreads.iter().any(|name| !dependencies.contains_key(name)) {
            return Err(GraphqlError::InvalidDocument);
        }
    }
    let order = dependency_order(&dependencies)?;
    let fragments: Vec<_> = order
        .into_iter()
        .map(|name| (name, &document.fragments[name].node.selection_set.node))
        .collect();

    let mut work = HashMap::new();
    for &(name, selection) in &fragments {
        work.insert(name, selection_work(selection, &work)?);
    }
    for (_, operation) in document.operations.iter() {
        selection_work(&operation.node.selection_set.node, &work)?;
    }
    Ok(fragments)
}

fn spreads_in(root: &SelectionSet) -> Vec<&str> {
    let mut stack = vec![root];
    let mut names = Vec::new();
    while let Some(selection) = stack.pop() {
        for item in &selection.items {
            match &item.node {
                Selection::Field(field) => stack.push(&field.node.selection_set.node),
                Selection::InlineFragment(fragment) => {
                    stack.push(&fragment.node.selection_set.node)
                }
                Selection::FragmentSpread(spread) => {
                    names.push(spread.node.fragment_name.node.as_str())
                }
            }
        }
    }
    names
}

#[derive(Clone, Copy)]
enum Visit {
    Active,
    Done,
}

fn dependency_order<'a>(
    dependencies: &HashMap<&'a str, Vec<&'a str>>,
) -> Result<Vec<&'a str>, GraphqlError> {
    let mut order = Vec::new();
    let mut states = HashMap::new();
    for &root in dependencies.keys() {
        let mut stack = vec![(root, false)];
        while let Some((name, finishing)) = stack.pop() {
            if finishing {
                states.insert(name, Visit::Done);
                order.push(name);
                continue;
            }
            match states.get(name) {
                Some(Visit::Active) => return Err(GraphqlError::InvalidDocument),
                Some(Visit::Done) => {}
                None => {
                    states.insert(name, Visit::Active);
                    stack.push((name, true));
                    stack.extend(dependencies[name].iter().map(|&name| (name, false)));
                }
            }
        }
    }
    Ok(order)
}

#[derive(Clone, Copy, Default)]
struct SelectionWork {
    count: usize,
    depth: usize,
}

fn selection_work(
    root: &SelectionSet,
    known: &HashMap<&str, SelectionWork>,
) -> Result<SelectionWork, GraphqlError> {
    let mut stack = vec![(root, 0)];
    let mut result = SelectionWork::default();
    while let Some((selection, parent_depth)) = stack.pop() {
        let depth = parent_depth + 1;
        for item in &selection.items {
            result.count += 1;
            result.depth = result.depth.max(depth);
            match &item.node {
                Selection::Field(field) => stack.push((&field.node.selection_set.node, depth)),
                Selection::InlineFragment(fragment) => {
                    stack.push((&fragment.node.selection_set.node, depth));
                }
                Selection::FragmentSpread(spread) => {
                    let fragment = known[spread.node.fragment_name.node.as_str()];
                    result.count += fragment.count;
                    result.depth = result.depth.max(depth + fragment.depth);
                }
            }
            if result.count > MAX_SELECTION_WORK || result.depth > MAX_NESTING {
                return Err(GraphqlError::DocumentTooComplex);
            }
        }
    }
    Ok(result)
}
