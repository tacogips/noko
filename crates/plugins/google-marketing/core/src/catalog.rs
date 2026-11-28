//! Marketing command availability descriptors.
use serde::Serialize;

/// The current implementation state of a command.
#[derive(Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Availability {
    Implemented,
    Planned,
    Excluded,
}
/// Describes one supported, planned, or excluded command.
#[derive(Serialize)]
pub struct Descriptor {
    pub id: &'static str,
    pub tier: &'static str,
    pub availability: Availability,
}

/// Command catalog, including planned and intentionally excluded services.
#[must_use]
pub fn catalog() -> Vec<Descriptor> {
    use Availability::{Excluded as E, Implemented as I, Planned as P};
    let rows = [
        ("google-ads.accessible-customers", "reader", I),
        ("google-ads.search", "reader", I),
        ("google-ads.keyword-ideas", "reader", I),
        ("google-ads.agency-search", "reader", I),
        ("adsense.accounts", "reader", I),
        ("adsense.ad-clients", "reader", I),
        ("adsense.sites", "reader", I),
        ("adsense.payments", "reader", I),
        ("adsense.policy-issues", "reader", I),
        ("adsense.report", "reader", I),
        ("adsense.ad-units", "reader", P),
        ("admob.accounts", "reader", I),
        ("admob.apps", "reader", I),
        ("admob.adunits", "reader", I),
        ("admob.mediation-groups", "reader", I),
        ("admob.ad-sources", "reader", I),
        ("admob.network-report", "reader", I),
        ("admob.mediation-report", "reader", I),
        ("analytics-data.metadata", "reader", I),
        ("analytics-data.run-report", "reader", I),
        ("analytics-data.check-compatibility", "reader", I),
        ("search-console.sites", "reader", I),
        ("search-console.search-analytics", "reader", I),
        ("search-console.inspect", "reader", I),
        ("google-ads.campaigns.create", "writer", I),
        ("admob.adunits.create-native.plan", "writer", I),
        ("google-ads.remove", "deleter", I),
        ("google-ads.manager-links.link", "admin", I),
        ("google-ads.customers.create-client", "admin", I),
        ("trends.api", "none", E),
    ];
    rows.into_iter()
        .map(|(id, tier, availability)| Descriptor {
            id,
            tier,
            availability,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn catalog_has_unique_ids_and_all_states() {
        let entries = catalog();
        let ids: std::collections::BTreeSet<_> = entries.iter().map(|d| d.id).collect();
        assert_eq!(ids.len(), entries.len());
        assert!(
            entries
                .iter()
                .any(|d| d.availability == Availability::Implemented)
        );
        assert!(
            entries
                .iter()
                .any(|d| d.availability == Availability::Planned)
        );
        assert!(
            entries
                .iter()
                .any(|d| d.id == "trends.api" && d.availability == Availability::Excluded)
        );
    }
}
