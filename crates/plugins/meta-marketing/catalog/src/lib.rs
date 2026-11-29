#![forbid(unsafe_code)]

/// Reviewed operation descriptor, grouped by the binary tier that may expose it.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize)]
pub struct Operation {
    pub id: &'static str,
    pub method: &'static str,
    pub path: &'static str,
    pub version: &'static str,
}

/// Return the reviewed reader projection.
#[must_use]
pub fn reader_ops() -> &'static [Operation] {
    &[
        Operation {
            id: "meta.ads.ad-accounts.list",
            method: "GET",
            path: "me/adaccounts",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad-accounts.get",
            method: "GET",
            path: "act_{id}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.campaigns.list",
            method: "GET",
            path: "act_{id}/campaigns",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.campaigns.get",
            method: "GET",
            path: "{campaign}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad-sets.list",
            method: "GET",
            path: "act_{id}/adsets",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad-sets.get",
            method: "GET",
            path: "{adset}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ads.list",
            method: "GET",
            path: "act_{id}/ads",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ads.get",
            method: "GET",
            path: "{ad}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad-creatives.list",
            method: "GET",
            path: "act_{id}/adcreatives",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad-creatives.get",
            method: "GET",
            path: "{creative}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.insights.read",
            method: "GET",
            path: "{object}/insights",
            version: "v25.0",
        },
        Operation {
            id: "meta.graph.get",
            method: "GET",
            path: "relative",
            version: "validated",
        },
    ]
}

/// Return the reviewed writer projection.
#[must_use]
pub fn writer_ops() -> &'static [Operation] {
    &[
        Operation {
            id: "meta.ads.campaign.create",
            method: "POST",
            path: "act_{id}/campaigns",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.campaign.update",
            method: "POST",
            path: "{campaign}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.adset.create",
            method: "POST",
            path: "act_{id}/adsets",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.adset.update",
            method: "POST",
            path: "{adset}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad.create",
            method: "POST",
            path: "act_{id}/ads",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad.update",
            method: "POST",
            path: "{ad}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.adcreative.create",
            method: "POST",
            path: "act_{id}/adcreatives",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.adcreative.update",
            method: "POST",
            path: "{creative}",
            version: "v25.0",
        },
        Operation {
            id: "meta.generic.write",
            method: "POST",
            path: "relative",
            version: "validated",
        },
    ]
}

/// Return the reviewed deleter projection.
#[must_use]
pub fn deleter_ops() -> &'static [Operation] {
    &[
        Operation {
            id: "meta.ads.campaign.delete",
            method: "DELETE",
            path: "{campaign}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.adset.delete",
            method: "DELETE",
            path: "{adset}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.ad.delete",
            method: "DELETE",
            path: "{ad}",
            version: "v25.0",
        },
        Operation {
            id: "meta.ads.adcreative.delete",
            method: "DELETE",
            path: "{creative}",
            version: "v25.0",
        },
        Operation {
            id: "meta.generic.delete",
            method: "DELETE",
            path: "relative",
            version: "validated",
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn tier_projections_use_the_expected_http_method() {
        assert!(reader_ops().iter().all(|op| op.method == "GET"));
        assert!(writer_ops().iter().all(|op| op.method == "POST"));
        assert!(deleter_ops().iter().all(|op| op.method == "DELETE"));
        assert_eq!(
            (reader_ops().len(), writer_ops().len(), deleter_ops().len()),
            (12, 9, 5)
        );
    }
}
