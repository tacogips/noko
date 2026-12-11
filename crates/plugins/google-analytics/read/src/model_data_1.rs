//! Output model shapes transcribed from the upstream reader.
pub(crate) const MODELS: &[(&str, &[(&str, &str)])] = &[
    (
        "GAMetricCompatibility",
        &[
            ("compatibility", "String"),
            ("metricMetadata", "GAMetricMetadata"),
        ],
    ),
    (
        "GACompatibilityReport",
        &[
            ("dimensionCompatibilities", "[GADimensionCompatibility]"),
            ("metricCompatibilities", "[GAMetricCompatibility]"),
        ],
    ),
    ("GAAudienceDimension", &[("dimensionName", "String")]),
    (
        "GAAudienceExport",
        &[
            ("name", "String!"),
            ("audience", "String"),
            ("audienceDisplayName", "String"),
            ("dimensions", "[GAAudienceDimension]"),
            ("state", "String"),
            ("beginCreatingTime", "String"),
            ("creationQuotaTokensCharged", "Int"),
            ("rowCount", "Int"),
            ("errorMessage", "String"),
            ("percentageCompleted", "Float"),
        ],
    ),
    (
        "GAAudienceExportQueryResult",
        &[
            ("audienceExport", "GAAudienceExport"),
            ("audienceRows", "JSON"),
            ("rowCount", "Int"),
        ],
    ),
    (
        "GAQuotaStatus",
        &[("consumed", "Int"), ("remaining", "Int")],
    ),
    (
        "GAPropertyQuota",
        &[
            ("tokensPerDay", "GAQuotaStatus"),
            ("tokensPerHour", "GAQuotaStatus"),
            ("concurrentRequests", "GAQuotaStatus"),
            ("serverErrorsPerProjectPerHour", "GAQuotaStatus"),
            ("potentiallyThresholdedRequestsPerHour", "GAQuotaStatus"),
            ("tokensPerProjectPerHour", "GAQuotaStatus"),
        ],
    ),
    (
        "GAPropertyQuotasSnapshot",
        &[
            ("name", "String"),
            ("corePropertyQuota", "GAPropertyQuota"),
            ("realtimePropertyQuota", "GAPropertyQuota"),
            ("funnelPropertyQuota", "GAPropertyQuota"),
        ],
    ),
    (
        "GASamplingMetadata",
        &[
            ("samplesReadCount", "String"),
            ("samplingSpaceSize", "String"),
        ],
    ),
    (
        "GAFunnelResponseMetadata",
        &[("samplingMetadatas", "[GASamplingMetadata]")],
    ),
    (
        "GAFunnelSubReport",
        &[
            ("dimensionHeaders", "[GADimensionHeader]"),
            ("metricHeaders", "[GAMetricHeader]"),
            ("rows", "JSON"),
            ("metadata", "GAFunnelResponseMetadata"),
        ],
    ),
    (
        "GAFunnelReport",
        &[
            ("kind", "String"),
            ("funnelTable", "GAFunnelSubReport"),
            ("funnelVisualization", "GAFunnelSubReport"),
            ("propertyQuota", "GAPropertyQuota"),
        ],
    ),
    (
        "GADimensionSpec",
        &[("name", "String"), ("dimensionExpression", "JSON")],
    ),
    (
        "GAMetricSpec",
        &[
            ("name", "String"),
            ("expression", "String"),
            ("invisible", "Boolean"),
        ],
    ),
    (
        "GADateRangeSpec",
        &[
            ("startDate", "String"),
            ("endDate", "String"),
            ("name", "String"),
        ],
    ),
    (
        "GAReportDefinition",
        &[
            ("dimensions", "[GADimensionSpec]"),
            ("metrics", "[GAMetricSpec]"),
            ("dateRanges", "[GADateRangeSpec]"),
            ("dimensionFilter", "JSON"),
            ("metricFilter", "JSON"),
            ("orderBys", "JSON"),
            ("cohortSpec", "JSON"),
            ("offset", "String"),
            ("limit", "String"),
            ("metricAggregations", "[String]"),
            ("currencyCode", "String"),
            ("keepEmptyRows", "Boolean"),
            ("samplingLevel", "String"),
        ],
    ),
    (
        "GAReportTaskMetadata",
        &[
            ("state", "String"),
            ("beginCreatingTime", "String"),
            ("creationQuotaTokensCharged", "Int"),
            ("taskRowCount", "Int"),
            ("totalRowCount", "Int"),
            ("errorMessage", "String"),
        ],
    ),
    (
        "GAReportTask",
        &[
            ("name", "String!"),
            ("reportDefinition", "GAReportDefinition"),
            ("reportMetadata", "GAReportTaskMetadata"),
        ],
    ),
    (
        "GAReportTaskQueryResult",
        &[
            ("dimensionHeaders", "[GADimensionHeader]"),
            ("metricHeaders", "[GAMetricHeader]"),
            ("rows", "JSON"),
            ("totals", "JSON"),
            ("maximums", "JSON"),
            ("minimums", "JSON"),
            ("rowCount", "Int"),
            ("metadata", "JSON"),
        ],
    ),
    (
        "GAWebhookNotification",
        &[("uri", "String"), ("channelToken", "String")],
    ),
    (
        "GAAudienceList",
        &[
            ("name", "String!"),
            ("audience", "String"),
            ("audienceDisplayName", "String"),
            ("dimensions", "[GAAudienceDimension]"),
            ("state", "String"),
            ("beginCreatingTime", "String"),
            ("creationQuotaTokensCharged", "Int"),
            ("rowCount", "Int"),
            ("errorMessage", "String"),
            ("percentageCompleted", "Float"),
            ("recurringAudienceList", "String"),
            ("webhookNotification", "GAWebhookNotification"),
        ],
    ),
    (
        "GAAudienceListQueryResult",
        &[
            ("audienceList", "GAAudienceList"),
            ("audienceRows", "JSON"),
            ("rowCount", "Int"),
        ],
    ),
    (
        "GARecurringAudienceList",
        &[
            ("name", "String!"),
            ("audience", "String"),
            ("audienceDisplayName", "String"),
            ("dimensions", "[GAAudienceDimension]"),
            ("activeDaysRemaining", "Int"),
            ("audienceLists", "[String]"),
            ("webhookNotification", "GAWebhookNotification"),
        ],
    ),
    (
        "GAAudienceEventTrigger",
        &[("eventName", "String"), ("logCondition", "String")],
    ),
    (
        "GAAudience",
        &[
            ("name", "String!"),
            ("displayName", "String"),
            ("description", "String"),
            ("membershipDurationDays", "Int"),
            ("adsPersonalizationEnabled", "Boolean"),
            ("eventTrigger", "GAAudienceEventTrigger"),
            ("exclusionDurationMode", "String"),
            ("filterClauses", "JSON"),
            ("createTime", "String"),
        ],
    ),
    (
        "GAAccessBinding",
        &[
            ("name", "String!"),
            ("user", "String"),
            ("roles", "[String]"),
        ],
    ),
    (
        "GAAdSenseLink",
        &[("name", "String!"), ("adClientCode", "String")],
    ),
    (
        "GABigQueryLink",
        &[
            ("name", "String!"),
            ("project", "String"),
            ("createTime", "String"),
            ("dailyExportEnabled", "Boolean"),
            ("streamingExportEnabled", "Boolean"),
            ("freshDailyExportEnabled", "Boolean"),
            ("includeAdvertisingId", "Boolean"),
            ("datasetLocation", "String"),
            ("exportStreams", "[String]"),
            ("excludedEvents", "[String]"),
        ],
    ),
    (
        "GADisplayVideo360AdvertiserLink",
        &[
            ("name", "String!"),
            ("advertiserId", "String"),
            ("advertiserDisplayName", "String"),
            ("adsPersonalizationEnabled", "Boolean"),
            ("campaignDataSharingEnabled", "Boolean"),
            ("costDataSharingEnabled", "Boolean"),
        ],
    ),
    (
        "GALinkProposalStatusDetails",
        &[
            ("linkProposalInitiatingProduct", "String"),
            ("linkProposalState", "String"),
            ("requestorEmail", "String"),
        ],
    ),
    (
        "GADisplayVideo360AdvertiserLinkProposal",
        &[
            ("name", "String!"),
            ("advertiserId", "String"),
            ("advertiserDisplayName", "String"),
            ("linkProposalStatusDetails", "GALinkProposalStatusDetails"),
            ("validationEmail", "String"),
            ("adsPersonalizationEnabled", "Boolean"),
            ("campaignDataSharingEnabled", "Boolean"),
            ("costDataSharingEnabled", "Boolean"),
        ],
    ),
    (
        "GASearchAds360Link",
        &[
            ("name", "String!"),
            ("advertiserId", "String"),
            ("advertiserDisplayName", "String"),
            ("adsPersonalizationEnabled", "Boolean"),
            ("campaignDataSharingEnabled", "Boolean"),
            ("costDataSharingEnabled", "Boolean"),
            ("siteStatsSharingEnabled", "Boolean"),
        ],
    ),
    (
        "GARollupPropertySourceLink",
        &[("name", "String!"), ("sourceProperty", "String")],
    ),
    (
        "GACalculatedMetric",
        &[
            ("name", "String!"),
            ("calculatedMetricId", "String"),
            ("displayName", "String"),
            ("description", "String"),
            ("formula", "String"),
            ("metricUnit", "String"),
            ("restrictedMetricType", "[String]"),
            ("invalidMetricReference", "Boolean"),
        ],
    ),
    (
        "GAGroupingRule",
        &[("displayName", "String"), ("expression", "JSON")],
    ),
];
