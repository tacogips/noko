use super::*;

impl SqliteExecutionProvider {
    pub(super) fn reconcile_replaced_source(
        &self,
        id: &SessionId,
        owner: &str,
        snapshot: &SessionSnapshot,
        trusted: &TrustedWorkflow,
    ) -> Result<(), ExecutionRejection> {
        use noko_registry::mutable::PinOperation;
        use noko_store_sqlite::definition_apply::DefinitionApplySettlement;

        let record = self
            .store
            .definition_apply(id, owner)
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
        if record.intent.owner != owner || record.intent.session_id != *id {
            return Err(unavailable());
        }
        let intent = &record.intent;
        if snapshot.workflow_id != trusted.definition.authored().id {
            return Err(unavailable());
        }
        let operation = PinOperation {
            operation_id: intent.operation_id.clone(),
            owner: intent.owner.clone(),
            session_id: intent.session_id.as_str().into(),
            execution_id: intent.execution_id.as_str().into(),
            step_id: intent.step_id.as_str().into(),
            origin_id: intent.origin_id.clone(),
            base_revision: intent.base_revision.clone(),
            base_registry_digest: intent.registry_digest.clone(),
            request_sha256: intent.request_sha256.clone(),
            new_revision: intent.new_revision.clone(),
        };
        let receipt = self.factory.pin_receipt(&operation)?;
        let settlement = match (record.fence.as_deref(), receipt) {
            (Some(transaction_id), Some(receipt)) => {
                let pin = trusted.definition.source_pin().ok_or_else(unavailable)?;
                if receipt.operation != operation
                    || receipt.workflow_id != snapshot.workflow_id.as_str()
                    || receipt.transaction_id != transaction_id
                    || receipt.after.is_empty()
                    || pin.origin_id != intent.origin_id
                    || pin.definition_revision != intent.new_revision
                {
                    return Err(unavailable());
                }
                let result = DefinitionApplySettlement::Committed {
                    new_revision: intent.new_revision.clone(),
                };
                self.store
                    .settle_fenced_definition_apply(intent, transaction_id, &result)
                    .map_err(|_| unavailable())?;
                result
            }
            (Some(transaction_id), None) => {
                let result = DefinitionApplySettlement::Rejected {
                    reason: "publication_aborted".into(),
                };
                self.store
                    .settle_fenced_definition_apply(intent, transaction_id, &result)
                    .map_err(|_| unavailable())?;
                result
            }
            (None, None) => {
                let result = DefinitionApplySettlement::Rejected {
                    reason: "definition_conflict".into(),
                };
                self.store
                    .reject_unfenced_definition_apply(intent, "definition_conflict")
                    .map_err(|_| unavailable())?;
                result
            }
            (None, Some(_)) => return Err(unavailable()),
        };
        if matches!(settlement, DefinitionApplySettlement::Committed { .. }) {
            return Err(reject(
                "SOURCE_REPLACED_BY_SESSION_APPLY",
                "source_replaced_by_session_apply",
            ));
        }
        Err(unavailable())
    }
}
