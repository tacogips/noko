use super::*;

/// Main-side transport adapter that stages a bundle before delegating.
pub struct MeshMainSession {
    connection: MeshConnection,
    bundles: crate::bundle::RemoteBundles,
    builder: Arc<dyn DelegateRequestBuilder>,
    epoch: u64,
}
impl MeshMainSession {
    pub fn new(
        connection: MeshConnection,
        epoch: u64,
        builder: Arc<dyn DelegateRequestBuilder>,
    ) -> Self {
        Self {
            connection,
            bundles: crate::bundle::RemoteBundles::new(epoch),
            builder,
            epoch,
        }
    }
}
impl crate::delegate_main::MainSession for MeshMainSession {
    fn query_attempt<'a>(
        &'a self,
        task: &'a str,
        attempt: u64,
    ) -> BoxFuture<'a, io::Result<crate::rpc::QueryAttemptResult>> {
        Box::pin(async move {
            let params = crate::rpc::QueryAttemptParams {
                task_id: task.to_owned(),
                attempt_id: attempt,
                epoch: self.epoch,
            };
            let result = self
                .connection
                .request(
                    WireMethod::DroneQueryAttempt,
                    serde_json::to_value(params).map_err(io::Error::other)?,
                )
                .await?;
            serde_json::from_value(result).map_err(io::Error::other)
        })
    }
    fn delegate<'a>(
        &'a self,
        task: &'a str,
        plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        workspace: &'a crate::delegate_main::WorkspaceArtifacts,
    ) -> BoxFuture<'a, io::Result<crate::rpc::DelegateAck>> {
        Box::pin(async move {
            let (bundle, params) = self.builder.build(task, plan, workspace, self.epoch)?;
            if params.task_id != task
                || params.epoch != self.epoch
                || params.attempt_id != u64::from(plan.attempt)
                || params.topic_id != plan.topic.to_string()
                || params.workflow_sha256 != bundle.digest()?
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "delegation binding mismatch",
                ));
            }
            let binding = crate::bundle::BundleBinding {
                topic: params.topic_id.clone(),
                task: task.to_owned(),
                attempt: params.attempt_id,
            };
            self.bundles
                .push_bundle(&self.connection, &binding, &bundle)
                .await?;
            if let Some(path) = &workspace.bundle_path {
                crate::workspace_transport::send(
                    &self.connection,
                    task,
                    params.attempt_id,
                    path,
                    crate::framing::ArtifactPurpose::Workspace,
                )
                .await?;
            }
            if let Some(path) = &workspace.patch_path {
                crate::workspace_transport::send(
                    &self.connection,
                    task,
                    params.attempt_id,
                    path,
                    crate::framing::ArtifactPurpose::Patch,
                )
                .await?;
            }
            let response = self
                .connection
                .request(
                    WireMethod::DroneDelegate,
                    serde_json::to_value(params).map_err(io::Error::other)?,
                )
                .await?;
            serde_json::from_value(response).map_err(io::Error::other)
        })
    }
}
