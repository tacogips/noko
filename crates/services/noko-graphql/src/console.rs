//! Read-only console types and host provider boundary.
use std::sync::Arc;

use crate::Scope;
use async_graphql::{Context, ErrorExtensions, Object, SimpleObject, async_trait::async_trait};
pub use noko_workflow::instance::configuration::Definition as InstanceDefinition;

#[derive(Clone, Debug, SimpleObject)]
pub struct ConsoleEnvironmentVariable {
    pub name: String,
    pub is_set: bool,
    pub masked: String,
}
#[derive(Clone, Debug, SimpleObject)]
pub struct ConsoleRequiredEnvironment {
    pub name: String,
    pub present: Option<bool>,
}
#[derive(Clone, Debug, SimpleObject)]
pub struct ConsoleInstance {
    pub id: String,
    pub workflow_id: String,
    pub source_id: Option<String>,
    pub source_kind: Option<String>,
    pub is_default: Option<bool>,
    pub enabled_at_launch: Option<bool>,
    pub status: String,
    pub status_detail: String,
    pub name: Option<String>,
    pub active: bool,
    pub generation: Option<String>,
    pub admission_open: Option<bool>,
    pub running: i32,
    pub queued: i32,
    pub environment_variables: Vec<ConsoleEnvironmentVariable>,
    pub required_environment: Vec<ConsoleRequiredEnvironment>,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "ConsoleInstanceListPayload")]
pub struct ConsoleInstances {
    pub profile: String,
    pub revision: i32,
    pub items: Vec<ConsoleInstance>,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "ConsoleInstancePayload")]
pub struct ConsoleInstanceResult {
    pub profile: String,
    pub revision: i32,
    pub item: Option<ConsoleInstance>,
}
#[derive(Clone, Debug, SimpleObject)]
pub struct OpsOverviewTransition {
    pub to_step_id: String,
    pub label: Option<String>,
    pub fanout_join_step_id: Option<String>,
}
#[derive(Clone, Debug, SimpleObject)]
pub struct OpsOverviewStep {
    pub id: String,
    pub node_id: String,
    pub role: Option<String>,
    pub transitions: Vec<OpsOverviewTransition>,
}
#[derive(Clone, Debug, SimpleObject)]
pub struct OpsOverviewNode {
    pub id: String,
    pub kind: Option<String>,
    pub role: Option<String>,
    pub addon: Option<String>,
}
#[derive(Clone, Debug, SimpleObject)]
pub struct OpsOverviewWorkflow {
    pub source_id: String,
    pub name: String,
    pub workflow_id: String,
    pub scope: String,
    pub source_kind: String,
    pub entry_step_id: String,
    pub manager_step_id: Option<String>,
    pub steps: Vec<OpsOverviewStep>,
    pub nodes: Vec<OpsOverviewNode>,
    pub steps_truncated: bool,
}
#[derive(Clone, Debug, SimpleObject)]
pub struct OpsOverviewRun {
    pub instance_id: String,
    pub session_id: String,
    pub workflow_id: String,
    pub status: String,
    pub current_step_id: Option<String>,
    pub active_step_ids: Vec<String>,
    pub updated_at: String,
}
/// A complete host-observed overview; never synthesized when unavailable.
#[derive(Clone, Debug)]
pub struct HostOverviewData {
    pub workflows: Vec<OpsOverviewWorkflow>,
    pub workflows_truncated: bool,
    pub runs: Vec<OpsOverviewRun>,
    pub runs_truncated: bool,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "OpsOverviewPayload")]
pub struct OpsOverview {
    pub profile: String,
    pub revision: i32,
    pub instances: Vec<ConsoleInstance>,
    pub workflows: Vec<OpsOverviewWorkflow>,
    pub workflows_truncated: bool,
    pub runs: Vec<OpsOverviewRun>,
    pub runs_truncated: bool,
}
#[async_trait]
pub trait ConsoleProvider: Send + Sync + 'static {
    async fn instances(&self) -> Result<ConsoleInstances, ()>;
    async fn overview(&self) -> Result<OpsOverview, ()>;
}
#[derive(Clone)]
pub struct ConsolePrincipal {
    pub authenticated: bool,
    pub scope: Scope,
}
fn gate(ctx: &Context<'_>) -> async_graphql::Result<()> {
    let principal = ctx.data::<ConsolePrincipal>().map_err(|_| denied())?;
    if !principal.authenticated || !principal.scope.allows(Scope::Read) {
        return Err(denied());
    }
    Ok(())
}
fn denied() -> async_graphql::Error {
    async_graphql::Error::new("authentication required")
        .extend_with(|_, e| e.set("code", "UNAUTHENTICATED"))
}
fn unavailable() -> async_graphql::Error {
    async_graphql::Error::new("console unavailable")
        .extend_with(|_, e| e.set("code", "CONSOLE_UNAVAILABLE"))
}
pub struct ConsoleQuery(pub Arc<dyn ConsoleProvider>);
#[Object]
impl ConsoleQuery {
    async fn console_instances(
        &self,
        ctx: &Context<'_>,
    ) -> async_graphql::Result<ConsoleInstances> {
        gate(ctx)?;
        self.0.instances().await.map_err(|()| unavailable())
    }
    async fn console_instance(
        &self,
        ctx: &Context<'_>,
        identity: String,
    ) -> async_graphql::Result<ConsoleInstanceResult> {
        gate(ctx)?;
        let snapshot = self.0.instances().await.map_err(|()| unavailable())?;
        Ok(ConsoleInstanceResult {
            profile: snapshot.profile,
            revision: snapshot.revision,
            item: snapshot.items.into_iter().find(|item| item.id == identity),
        })
    }
    async fn ops_overview(&self, ctx: &Context<'_>) -> async_graphql::Result<OpsOverview> {
        gate(ctx)?;
        self.0.overview().await.map_err(|()| unavailable())
    }
}
