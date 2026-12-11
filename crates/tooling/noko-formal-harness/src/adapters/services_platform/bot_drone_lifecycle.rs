use crate::adapter::{AdapterEntry, AdapterKind};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "isSideEffectFreeMonitor",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "canAttachMonitorInstance",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "reconcileMonitorOnTerminal",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "isEligibleMonitorTick",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "deleteAndRecreateMonitor",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "isValidHandoverBundle",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "forcedResumeTarget",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "isCleanTerminal",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "evaluateMonitorTick",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "canExecuteLaunch",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "stepDrone",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "resolveEscalation",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "resolveAuthorizedOutput",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "isTerminal",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "isWatchdogExhausted",
        kind: AdapterKind::Pending,
    },
    AdapterEntry {
        module: "Services.BotDroneLifecycle",
        function: "isMutatingWorkflow",
        kind: AdapterKind::Pending,
    },
];
