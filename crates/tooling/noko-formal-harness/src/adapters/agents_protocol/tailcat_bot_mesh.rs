use crate::adapter::{AdapterEntry, AdapterKind};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "handleTaskSubmit",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "resolvePermission",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "handleHello",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "dispatchRpc",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "enqueueOutbox",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "hasKey",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "ackOutbox",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "pruneDeadLetters",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "canRetry",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "recordRetry",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "onHeartbeatAck",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "onHeartbeatMiss",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "applyTaskCancel",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "applyCancelAck",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "applyTaskResult",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "isTerminal",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "openStream",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "closeStream",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "methodStreamClass",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "selectVersion",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "supportsAllCaps",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Protocol.TailcatBotMesh",
        function: "validateFrame",
        kind: AdapterKind::Pending,
    },
];
