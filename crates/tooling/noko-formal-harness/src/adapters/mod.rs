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

/// Entries alongside the registry group containing their adapter module.
pub fn grouped_entries() -> Vec<(&'static str, crate::adapter::AdapterEntry)> {
    let mut entries = Vec::new();
    entries.extend(
        agents_protocol::entries()
            .into_iter()
            .map(|entry| ("AgentsProtocol", entry)),
    );
    entries.extend(common::entries().into_iter().map(|entry| ("Common", entry)));
    entries.extend(core::entries().into_iter().map(|entry| ("Core", entry)));
    entries.extend(
        foundation::entries()
            .into_iter()
            .map(|entry| ("Foundation", entry)),
    );
    entries.extend(
        plugins_pdf::entries()
            .into_iter()
            .map(|entry| ("PluginsPdf", entry)),
    );
    entries.extend(
        plugins_apple::entries()
            .into_iter()
            .map(|entry| ("PluginsApple", entry)),
    );
    entries.extend(
        plugins_storage::entries()
            .into_iter()
            .map(|entry| ("PluginsStorage", entry)),
    );
    entries.extend(
        plugins_social::entries()
            .into_iter()
            .map(|entry| ("PluginsSocial", entry)),
    );
    entries.extend(
        plugins_messaging::entries()
            .into_iter()
            .map(|entry| ("PluginsMessaging", entry)),
    );
    entries.extend(
        plugins_web::entries()
            .into_iter()
            .map(|entry| ("PluginsWeb", entry)),
    );
    entries.extend(
        plugins_gp::entries()
            .into_iter()
            .map(|entry| ("PluginsGP", entry)),
    );
    entries.extend(
        plugins_swa::entries()
            .into_iter()
            .map(|entry| ("PluginsSWA", entry)),
    );
    entries.extend(
        runtime::entries()
            .into_iter()
            .map(|entry| ("Runtime", entry)),
    );
    entries.extend(
        services_admission::entries()
            .into_iter()
            .map(|entry| ("ServicesAdmission", entry)),
    );
    entries.extend(
        services_platform::entries()
            .into_iter()
            .map(|entry| ("ServicesPlatform", entry)),
    );
    entries
}

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    grouped_entries()
        .into_iter()
        .map(|(_, entry)| entry)
        .collect()
}
