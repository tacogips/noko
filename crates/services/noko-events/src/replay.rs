//! Receipt replay with a strictly side-effect-free read-only path.
use crate::{
    DispatchOutcome, EventDispatcher, EventError, EventReceipt, EventRule, receipts::ReceiptLog,
};

/// Replay a stored envelope against its original rule, or inspect it without side effects.
pub async fn replay(
    log: &ReceiptLog,
    receipt_id: &str,
    read_only: bool,
    dispatcher: &dyn EventDispatcher,
    rules: &[EventRule],
) -> Result<EventReceipt, EventError> {
    let receipt = log
        .read_all()?
        .into_iter()
        .find(|r| r.receipt_id == receipt_id)
        .ok_or_else(|| EventError::Invalid("receipt not found".into()))?;
    if read_only {
        return Ok(receipt);
    }
    let rule = rules
        .iter()
        .find(|rule| rule.id == receipt.rule_id && rule.source == receipt.envelope.source_id)
        .ok_or_else(|| EventError::Invalid("original rule not found".into()))?;
    let outcome = dispatcher
        .dispatch(&receipt.envelope, rule)
        .await
        .unwrap_or_else(|error| DispatchOutcome::Failed {
            reason: error.to_string(),
        });
    let result = EventReceipt {
        receipt_id: dispatcher.receipt_id(&receipt.envelope, rule),
        outcome,
        ..receipt
    };
    log.append(&result)?;
    Ok(result)
}
