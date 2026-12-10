pub mod agents_protocol;
pub mod common;
pub mod core;
pub mod foundation;
pub mod plugins_apple;
pub mod plugins_gp;
pub mod plugins_messaging;
pub mod plugins_pdf;
pub mod plugins_social;
pub mod plugins_storage;
pub mod plugins_swa;
pub mod plugins_web;
pub mod runtime;
pub mod services_admission;
pub mod services_platform;

use proptest::strategy::BoxedStrategy;
use serde_json::Value;

#[derive(Clone, Copy)]
pub(crate) struct Generator {
    module: &'static str,
    boundaries: fn(&str) -> Vec<Value>,
    strategy: fn(&str) -> Option<BoxedStrategy<Value>>,
    exhaustive_domain_size: fn(&str) -> Option<usize>,
    exhaustive_domain: fn(&str) -> Option<Vec<Value>>,
}

fn lookup(module: &str) -> Option<Generator> {
    [
        agents_protocol::GENERATORS,
        common::GENERATORS,
        core::GENERATORS,
        foundation::GENERATORS,
        plugins_pdf::GENERATORS,
        plugins_apple::GENERATORS,
        plugins_storage::GENERATORS,
        plugins_social::GENERATORS,
        plugins_messaging::GENERATORS,
        plugins_web::GENERATORS,
        plugins_gp::GENERATORS,
        plugins_swa::GENERATORS,
        runtime::GENERATORS,
        services_admission::GENERATORS,
        services_platform::GENERATORS,
    ]
    .into_iter()
    .flatten()
    .copied()
    .find(|generator| generator.module == module)
}

/// Explicit values making up a declared finite domain.
pub fn exhaustive_domain(module: &str, function: &str) -> Option<Vec<Value>> {
    lookup(module).and_then(|generator| (generator.exhaustive_domain)(function))
}

pub fn boundaries(module: &str, function: &str) -> Vec<Value> {
    lookup(module).map_or_else(Vec::new, |generator| (generator.boundaries)(function))
}
pub fn exhaustive_domain_size(module: &str, function: &str) -> Option<usize> {
    lookup(module).and_then(|generator| (generator.exhaustive_domain_size)(function))
}
pub fn strategy(module: &str, function: &str) -> Option<BoxedStrategy<Value>> {
    lookup(module).and_then(|generator| (generator.strategy)(function))
}
