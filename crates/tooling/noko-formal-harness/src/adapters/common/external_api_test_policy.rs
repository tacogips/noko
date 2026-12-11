use crate::adapter::{AdapterEntry, AdapterKind, Exemption};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsFixture",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsLiveReport",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsDispatchTrace",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsSmokeResult",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsVoiceVoxStep",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsVoiceVoxSmoke",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsRequest",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "permitsLiveDiagnostic",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
    AdapterEntry {
        module: "Common.ExternalApiTestPolicy",
        function: "requiredCredential",
        kind: AdapterKind::Exempt(Exemption::NonRuntimePolicy {
            reference: "impl-plans/active/external-api-test-policy.md",
        }),
    },
];
