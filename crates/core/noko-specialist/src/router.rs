use chrono::{DateTime, SecondsFormat, Utc};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Route {
    Work,
    Status,
    Cancel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DecisionKind {
    Status,
    Claim,
    Clarify,
    Decline,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpecialistDecision {
    pub specialist_id: String,
    pub kind: DecisionKind,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RoutingOutcome {
    Status,
    RoutingClarification,
    NewWork(String),
    NeedsClarification,
    Unclaimed,
}

#[must_use]
pub fn settle(
    route: Route,
    decisions: &[SpecialistDecision],
    eligible_ids: &[String],
    priority: &[String],
) -> RoutingOutcome {
    if matches!(route, Route::Status | Route::Cancel) {
        return RoutingOutcome::Status;
    }
    let eligible = |decision: &&SpecialistDecision| eligible_ids.contains(&decision.specialist_id);
    let has_status = decisions
        .iter()
        .filter(eligible)
        .any(|d| d.kind == DecisionKind::Status);
    let claimant = decisions
        .iter()
        .filter(eligible)
        .filter(|d| d.kind == DecisionKind::Claim)
        .map(|d| &d.specialist_id)
        .min_by(|a, b| {
            let rank = |id: &String| {
                priority
                    .iter()
                    .position(|p| p == id)
                    .unwrap_or(priority.len())
            };
            rank(a).cmp(&rank(b)).then_with(|| a.cmp(b))
        });
    match (has_status, claimant) {
        (true, Some(_)) => RoutingOutcome::RoutingClarification,
        (true, None) => RoutingOutcome::Status,
        (false, Some(owner)) => RoutingOutcome::NewWork(owner.clone()),
        (false, None)
            if decisions
                .iter()
                .filter(eligible)
                .any(|d| d.kind == DecisionKind::Clarify) =>
        {
            RoutingOutcome::NeedsClarification
        }
        (false, None) => RoutingOutcome::Unclaimed,
    }
}

#[must_use]
pub fn truncate_reason(reason: &str) -> String {
    reason.chars().take(512).collect()
}

#[must_use]
pub fn format_utc_seconds(ts: DateTime<Utc>) -> String {
    ts.to_rfc3339_opts(SecondsFormat::Secs, true)
}
