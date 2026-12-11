//! Mutation metadata. Unknown endpoints are explicitly unsupported.
use noko_plugin_ganalytics_core::service::ApiService;
mod ga_admin;
mod ga_data;
mod gtm;

/// Supported query argument types.
#[derive(Clone, Copy, Debug)]
pub enum QueryKind {
    String,
    Boolean,
    Strings,
}

/// A typed query parameter accepted by a mutation.
#[derive(Clone, Copy, Debug)]
pub struct QueryParam {
    pub name: &'static str,
    pub kind: QueryKind,
    pub required: bool,
}

/// The fixed routing and argument contract for one writer mutation.
#[derive(Clone, Copy, Debug)]
pub struct MutationSpec {
    pub field: &'static str,
    pub service: ApiService,
    pub http_method: &'static str,
    pub path_template: &'static str,
    pub body_arg: Option<&'static str>,
    pub update_mask_arg: Option<&'static str>,
    pub query_params: &'static [QueryParam],
    pub required_args: &'static [&'static str],
    pub supported: bool,
}

/// All metadata entries in the writer tier.
pub static MUTATIONS: std::sync::LazyLock<Vec<MutationSpec>> =
    std::sync::LazyLock::new(|| [ga_admin::SPECS, ga_data::SPECS, gtm::SPECS].concat());
