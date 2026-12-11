use crate::Scope;

/// Schema root category for executable operations supported by the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum RootKind {
    Query,
    Mutation,
}

/// Domain groups used when mounting a per-host schema.
///
/// Execution and session control are separate because the CLI/library profile
/// provides session control without direct workflow execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Domain {
    WorkflowRegistry,
    WorkflowExecution,
    SessionControl,
    WorkflowDefinition,
    Routine,
    TaskHandover,
    Console,
    Configuration,
    BotsCatalogPairingRemotes,
    Ask,
    Plugins,
}

/// A planned executable field and its required scope.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RootField {
    pub kind: RootKind,
    pub name: &'static str,
    pub domain: Domain,
    pub scope: Scope,
}

impl RootField {
    const fn query(name: &'static str, domain: Domain, scope: Scope) -> Self {
        Self {
            kind: RootKind::Query,
            name,
            domain,
            scope,
        }
    }

    const fn mutation(name: &'static str, domain: Domain, scope: Scope) -> Self {
        Self {
            kind: RootKind::Mutation,
            name,
            domain,
            scope,
        }
    }
}

/// Return the full schema contract, excluding standard introspection metadata.
#[must_use]
pub fn root_fields() -> &'static [RootField] {
    ROOT_FIELDS
}

/// Look up a root by its schema name and operation kind.
#[must_use]
pub fn root_field(kind: RootKind, name: &str) -> Option<&'static RootField> {
    root_fields()
        .iter()
        .find(|field| field.kind == kind && field.name == name)
}

/// Enumerate the exact configuration mutation names.
pub fn config_mutation_fields() -> impl Iterator<Item = &'static str> {
    root_fields()
        .iter()
        .filter(|field| field.kind == RootKind::Mutation && field.domain == Domain::Configuration)
        .map(|field| field.name)
}

use Domain::*;
use Scope::*;

const ROOT_FIELDS: &[RootField] = &[
    RootField::query("workflows", WorkflowRegistry, Read),
    RootField::query("workflow", WorkflowRegistry, Read),
    RootField::mutation("registerMutableWorkflow", WorkflowRegistry, Operate),
    RootField::mutation("updateMutableWorkflow", WorkflowRegistry, Operate),
    RootField::mutation("deleteMutableWorkflow", WorkflowRegistry, Operate),
    RootField::mutation("activateWorkflow", WorkflowRegistry, Operate),
    RootField::mutation("deactivateWorkflow", WorkflowRegistry, Operate),
    RootField::mutation("consolidateWorkflows", WorkflowRegistry, Operate),
    RootField::query("loopEvidence", SessionControl, Read),
    RootField::query("loopSessions", SessionControl, Read),
    RootField::query("loopWorkflowStats", SessionControl, Read),
    RootField::query("loopEvidenceDiff", SessionControl, Read),
    RootField::query("workflowSessions", SessionControl, Read),
    RootField::query("workflowSession", SessionControl, Read),
    RootField::query("sessionProgress", SessionControl, Read),
    RootField::query("sessionHealth", SessionControl, Read),
    RootField::query("workflowInstances", SessionControl, Read),
    RootField::query("workflowInstance", SessionControl, Read),
    RootField::mutation("createWorkflowInstance", SessionControl, Operate),
    RootField::mutation("updateWorkflowInstance", SessionControl, Operate),
    RootField::mutation("deleteWorkflowInstance", SessionControl, Operate),
    RootField::query("workflowExecution", WorkflowExecution, Read),
    RootField::mutation("executeWorkflow", WorkflowExecution, Operate),
    RootField::mutation("rerunSession", SessionControl, Operate),
    RootField::mutation("resumeSession", SessionControl, Operate),
    RootField::mutation("stopSession", SessionControl, Operate),
    RootField::mutation("continueSession", SessionControl, Operate),
    RootField::query("workflowDefinitionHistory", WorkflowDefinition, Read),
    RootField::query("workflowDefinition", WorkflowDefinition, Read),
    RootField::query("workflowDefinitionDiff", WorkflowDefinition, Read),
    RootField::mutation("updateWorkflowDefinition", WorkflowDefinition, Operate),
    RootField::mutation(
        "updateWorkflowDefinitionPrompt",
        WorkflowDefinition,
        Operate,
    ),
    RootField::mutation("restoreWorkflowDefinition", WorkflowDefinition, Operate),
    RootField::mutation("undoWorkflowDefinition", WorkflowDefinition, Operate),
    RootField::mutation("redoWorkflowDefinition", WorkflowDefinition, Operate),
    RootField::mutation("importWorkflowDefinition", WorkflowDefinition, Operate),
    RootField::mutation("exportWorkflowDefinition", WorkflowDefinition, Operate),
    RootField::query("routines", Routine, Read),
    RootField::query("routine", Routine, Read),
    RootField::mutation("createRoutine", Routine, Operate),
    RootField::mutation("completeRoutine", Routine, Operate),
    RootField::mutation("setRoutineStatus", Routine, Operate),
    RootField::mutation("setRoutineOverlapPolicy", Routine, Operate),
    RootField::mutation("deleteRoutine", Routine, Operate),
    RootField::query("taskHandover", TaskHandover, Read),
    RootField::query("tasksAwaitingHandover", TaskHandover, Read),
    RootField::mutation("requestTaskHandover", TaskHandover, Operate),
    RootField::mutation("answerTask", TaskHandover, Operate),
    RootField::mutation("takeoverTask", TaskHandover, Operate),
    RootField::mutation("heartbeatAttempt", TaskHandover, Operate),
    RootField::mutation("reportAttempt", TaskHandover, Operate),
    RootField::query("consoleInstances", Console, Read),
    RootField::query("consoleInstance", Console, Read),
    RootField::query("opsOverview", Console, Read),
    RootField::query("configuration", Configuration, Read),
    RootField::mutation("updateAssistantConfiguration", Configuration, Admin),
    RootField::mutation("updateAppearanceConfiguration", Configuration, Admin),
    RootField::mutation("updateHTTPServerConfiguration", Configuration, Admin),
    RootField::mutation("createProfileConfiguration", Configuration, Admin),
    RootField::mutation("removeProfileConfiguration", Configuration, Admin),
    RootField::mutation("switchProfileConfiguration", Configuration, Admin),
    RootField::mutation("addWorkflowDirectoryConfiguration", Configuration, Admin),
    RootField::mutation("updateWorkflowStorageConfiguration", Configuration, Admin),
    RootField::mutation("updateWorkflowInstanceConfiguration", Configuration, Admin),
    RootField::mutation("registerEventSourceConfiguration", Configuration, Admin),
    RootField::query("modelCatalog", BotsCatalogPairingRemotes, Read),
    RootField::query("providers", BotsCatalogPairingRemotes, Read),
    RootField::query("provider", BotsCatalogPairingRemotes, Read),
    RootField::mutation("refreshProviders", BotsCatalogPairingRemotes, Operate),
    RootField::mutation("saveProviderInstance", BotsCatalogPairingRemotes, Admin),
    RootField::mutation("removeProviderInstance", BotsCatalogPairingRemotes, Admin),
    RootField::query("plugins", Plugins, Read),
    RootField::query("plugin", Plugins, Read),
    RootField::mutation("enablePlugin", Plugins, Admin),
    RootField::mutation("disablePlugin", Plugins, Admin),
    RootField::mutation("runPluginAction", Plugins, Operate),
];
