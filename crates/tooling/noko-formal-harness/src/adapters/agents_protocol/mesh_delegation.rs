use crate::adapter::{AdapterEntry, AdapterKind};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "stepMainFence",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "checkMeshV2Ingress",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "publishBundle",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "canSpawnWithPublished",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "mergePolicy",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "effectivePolicy",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "allowsBinary",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "scheduleNextFrame",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "grantsExecutionAuthority",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "methodStreamClass",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "roleAllowedV2",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "tierRank",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "minTier",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.MeshDelegation",
        function: "maxHops",
        kind: AdapterKind::Pending,
    },
];
