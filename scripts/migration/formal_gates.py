"""Reviewed formal operations selected at their owning call sites."""

# (kind, path) is the required primary part. Raven supplies its dependency
# closure, which the dispatcher checks before executing the selection.
GROUPS = {
    "test": (".",),
    "test:agentusage": (("proof", "tests/agent_usage_settlement/Settlement.lean"),),
    "test:codex-route": (("proof", "tests/codex_route/Selection.lean"),),
    "verify:discovery": (("proof", "odin/operator/proofs/Operator.lean"),),
    "verify:google-service": (
        ("proof", "tests/google_service/Intent.lean"),
        ("model", "tests/google_service/intent.qnt"),
    ),
    "verify:media-speech": (("proof", "tests/media_speech/Authority.lean"),),
    "test:review-gate": (("proof", "odin/flowrun/proofs/ReviewGate.lean"),),
    "test:usage-route": (("proof", "tests/usage_route/Settlement.lean"),),
    "verify:catalog-lifecycle": (("proof", "odin/catalog/proofs/Lifecycle.lean"),),
    "verify:configuration-owner": (("proof", "odin/localconfig/proofs/Owner.lean"),),
    "verify:configuration-profiles": (("proof", "odin/localconfig/proofs/Profiles.lean"),),
    "verify:connector-base": (("proof", "odin/connectors/transport/proofs/Hop.lean"),),
    "verify:data-steps": (("proof", "odin/datastep/proofs/Batch.lean"),),
    "verify:dynamic-fanout": (("proof", "odin/flowrun/proofs/DynamicWave.lean"),),
    "verify:events-agents": (("proof", "odin/eventsserve/proofs/EventsAgents.lean"),),
    "verify:graphql-events": (("proof", "odin/eventquery/proofs/GraphqlEvents.lean"),),
    "verify:graphql-models": (("proof", "odin/modelquery/proofs/GraphqlModels.lean"),),
    "verify:graphql-session-mutations": (("proof", "odin/sessionmutations/proofs/SessionMutations.lean"),),
    "verify:graphql-session-snapshot": (("proof", "odin/sessionsnapshot/proofs/GraphqlSessionSnapshot.lean"),),
    "verify:graphql-session-views": (("proof", "odin/sessionview/proofs/GraphqlSessionViews.lean"),),
    "verify:http-turns": (("proof", "tests/http_turns/Turn.lean"),),
    "verify:local-cursor": (("proof", "tests/local_cursor/Route.lean"),),
    "verify:local-plugin-lifecycle": (
        ("proof", "odin/pluginregistry/proofs/Pluginregistry.lean"),
        ("proof", "odin/pluginregistry/proofs/Lifecycle.lean"),
    ),
    "verify:knowledge-operations": (("proof", "odin/knowledge/proofs/Operations.lean"),),
    "verify:localconfig": (("proof", "odin/localconfig/proofs/Localconfig.lean"),),
    "verify:model-discovery": (("proof", "odin/modelconfig/proofs/ModelConfig.lean"),),
    "verify:model-list": (("proof", "odin/modelcatalog/proofs/ModelCatalog.lean"),),
    "verify:node-catalog": (("proof", "odin/nodecatalog/proofs/Nodecatalog.lean"),),
    "verify:notion-write": (("proof", "odin/connectors/notion/proofs/Publish.lean"),),
    "verify:plugin-exec-acquire": (("proof", "odin/pluginexec/proofs/Pluginexec.lean"),),
    "verify:protocol-routes": (("proof", "tests/protocol_routes/Route.lean"),),
    "verify:providers": (("proof", "odin/providers/proofs/Providers.lean"),),
    "verify:root-result": (("proof", "tests/root_result/Release.lean"),),
    "verify:routines": (("proof", "odin/routine/proofs/Routine.lean"),),
    "verify:run-defaults": (("proof", "odin/runhome/proofs/RunNumber.lean"),),
    "verify:schedules": (("proof", "odin/schedulefire/proofs/Schedules.lean"),),
    "verify:service-manifest": (("proof", "odin/servicemanifest/proofs/ServiceManifest.lean"),),
    "verify:service-records": (("proof", "odin/records/proofs/ServiceRecords.lean"),),
    "verify:session-activity": (("proof", "odin/sessionview/proofs/SessionActivity.lean"),),
    "verify:legacy-sessioncli": (
        ("proof", "tests/session_commands/SessionCommands.lean"),
        ("proof", "tests/session_maintenance/Maintenance.lean"),
    ),
    "verify:session-events": (("proof", "odin/runhost/proofs/SessionEvents.lean"),),
    "verify:session-reports": (("proof", "odin/sessionreport/proofs/SessionReports.lean"),),
    "verify:single-node-execution": (("proof", "odin/noderun/proofs/NodeRun.lean"),),
    "verify:specialist-serve": (("proof", "odin/specialist/proofs/Specialist.lean"),),
    "verify:standalone-profiles": (("proof", "tests/standalone_profiles/Select.lean"),),
    "verify:state-steps": (("proof", "tests/state_steps/Transactions.lean"),),
    "verify:step-combinations": (("proof", "odin/stepgrant/proofs/StepGrant.lean"),),
    "verify:task-handover-packets": (("proof", "odin/taskhandover/proofs/TaskHandover.lean"),),
    "verify:workflow-calls": (("proof", "odin/workflowcall/proofs/CallGraph.lean"),),
    "verify:workflow-usage": (("proof", "tests/workflow_usage/Settlement.lean"),),
}

MODELS = {
    "tests/google_service/intent.qnt": {
        "main": "intent", "init": "init", "step": "step", "invariant": "safety",
        "samples": 1000, "steps": 24, "seed": 1,
    },
}

# Original commands, output contracts and products for the remaining direct
# operations at changed call sites. Shell and Python consumers still own the
# corresponding comparisons, controls and build modes.
DIRECT = {
    "model": (
        ("bin/raven-quint verify specs/counter.qnt --invariant safe", "holds safe", ()),
    ),
    "verify:gmail-write": (
        ("lean --run odin/connectors/gmailwrite/proofs/Upload.lean",
         "exit 0 and exact native comparison, 352 rows per selected Odin mode", ("lean.txt",)),
    ),
    "verify:prompt-receipt": (
        ('"$lean" "$work/vectors/Vectors.lean"',
         "exit 0 and exact V-row comparison, 280 rows", ("lean.log", "lean.txt")),
    ),
    "verify:prompt-turns": (
        ('"$lean" "$work/vectors/Vectors.lean"',
         "exit 0 and exact V-row comparison, 3466 rows", ("lean.log", "lean.txt")),
    ),
    "verify:topic-repository-policy": (
        ("raven lean prove tests/topic_policy/Policy.lean", "exit 0 and no sorryAx in transcript", ("lean.log",)),
    ),
}

# This call is inside the existing Python gate, immediately after its source scan.
PYTHON_GROUPS = {"verify:knowledge-operations": "tests/knowledge_operations/check.py"}
