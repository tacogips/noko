"""Reviewed formal operations selected at their owning call sites."""

# (kind, path) is the required primary part. Raven supplies its dependency
# closure, which the dispatcher checks before executing the selection.
GROUPS = {
    "test": (".",),
    "test:agentusage": (("proof", "tests/agent_usage_settlement/Settlement.lean"),),
    "test:codex-route": (("proof", "tests/codex_route/Selection.lean"),),
    "verify:discovery": (("proof", "odin/operator/proofs/Operator.lean"),),
    "verify:flowproof": (
        ("model", "tests/flowproof/selection.qnt"),
        ("model", "tests/flowproof/publication.qnt"),
        ("build", "tests/flowproof/corpus"),
        ("replay", "tests/flowproof/corpus"),
    ),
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

# These inputs require the owning native harness, including cases where a
# successful replay is itself a failure. A new exception needs a reviewed owner.
DIRECT_ROUTES = {
    "odin/aicli/tests/invalid/marker.itf.json": "test:aicli",
    "odin/cliargs/tests/invalid/argv.itf.json": "test:cliargs",
    "odin/cliargs/tests/invalid/marker.itf.json": "test:cliargs",
    "odin/containerregistry/replay/main.odin": "verify:container-registry",
    "odin/flowgraph/tests/invalid/edges.itf.json": "test:flowgraph",
    "odin/flowgraph/tests/invalid/marker.itf.json": "test:flowgraph",
    "odin/graphdoc/replay/main.odin": "verify:graphql-document",
    "odin/localconfig/replay/main.odin": "verify:localconfig",
    "odin/pdfcli/tests/invalid/marker.itf.json": "test:pdfcli",
    "odin/planhost/tests/read_dispatch.itf.json": "test:planhost",
    "odin/runstore/replay/main.odin": "test:runstore",
    "tests/deskproof/replay/handoff/testdata/enqueue.itf.json": "verify:completion-desktop",
    "tests/deskproof/replay/handoff/testdata/full.itf.json": "verify:completion-desktop",
    "tests/deskproof/replay/handoff/testdata/serial-ceiling.itf.json": "verify:completion-desktop",
    "tests/desktop_image/replay/main.odin": "verify:completion-desktop",
    "tests/desktop_image/replay/replay_test.odin": "verify:completion-desktop",
    "tests/desktop_image/replay/wire.odin": "verify:completion-desktop",
    "tests/launch_profiles/history_replay/main.odin": "verify:cli-matrix",
    "tests/launch_profiles/replay/main.odin": "verify:cli-matrix",
    "tests/regression/gate_arming_overflow.itf.json": "verify:trace-archive",
    "tests/regression/gate_no_fault_latch.itf.json": "verify:trace-archive",
    "tests/regression/gate_open_above_threshold.itf.json": "verify:trace-archive",
    "tests/regression/rate_limiter_lean_mutant.itf.json": "verify:trace-archive",
    "tests/regression/rate_limiter_odin_mutant.itf.json": "verify:trace-archive",
    "tests/regression/rate_limiter_quint_mutant.itf.json": "verify:trace-archive",
    "tests/taskproof/replay/history/scalar_rounds_maximum.itf.json": "verify:task-command-parity",
    "tests/taskproof/replay/inputs_darwin.odin": "verify:task-command-parity",
    "tests/taskproof/replay/main.odin": "verify:task-command-parity",
    "tests/taskproof/replay/preflight_darwin.odin": "verify:task-command-parity",
    "tests/watchproof/replay/main.odin": "test:runhost",
}

# Raven lists packages with library tests but cannot run odin test for them.
LIBRARY_ROUTES = {
    "odin/cmd/noko": "verify:inboxproof",
    "odin/httpgrant": "verify:http-models",
    "odin/runhost": "test:runhost",
    "tests/taskproof/replay/authority": "verify:task-command-parity",
    "tests/taskproof/replay/history": "verify:task-command-parity",
    "tests/taskproof/replay/interrupt": "verify:task-command-parity",
    "tests/usage_route/replay": "test:usage-route",
    "tests/watchproof/witness": "test:runhost",
}
LIBRARY_REASON = "imports quint-odin but is no program; raven verify runs no odin test"

# Audited replays that use private files or OS services. Do not declare
# empty inputs for these. Raven must account for every native reuse decision.
RUNTIME_REPLAYS = frozenset({
    "tests/flowproof/corpus",
    "odin/catalog/replay",
    "odin/configgraph/replay",
    "odin/configtoml/replay",
    "odin/connectors/gmail/replay",
    "odin/knowledge/replay",
    "odin/knowledgecli/replay",
    "odin/runhost/prompt_replay",
    "odin/topiccli/replay",
    "odin/topics/replay",
    "odin/workboard/replay",
    "odin/workboard/treereplay",
    "tests/board_operations/replay",
    "tests/boardlinks/replay",
    "tests/delegate_agents/replay",
    "tests/knowledge_operations/replay",
    "tests/knowledgecli/source_replay",
    "tests/meshlocal/replay",
    "tests/plugin_owner_policy/replay",
    "tests/prompt_route/replay",
    "tests/review_skip/replay",
    "tests/sessionhandover/model",
    "tests/workdeliverables/model",
    "tests/workhandover/model",
})

# Original commands, output contracts and products for the remaining direct
# operations at changed call sites. Shell and Python consumers still own the
# corresponding comparisons, controls and build modes.
DIRECT = {
    "model": (
        ("bin/raven-quint verify specs/counter.qnt --invariant safe", "holds safe", ()),
    ),
    "verify:gdocs-write": (
        ("lean --run <absolute checkout>/odin/connectors/googledocs/proofs/Upload.lean",
         "literal argv in private proofs cwd, separate streams, exit 0 and exact 360-row byte comparison", ()),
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

# These gates request their reviewed groups inside the Python driver.
PYTHON_GROUPS = {
    "verify:knowledge-operations": "tests/knowledge_operations/check.py",
    "verify:flowproof": "tests/flowproof/check.py",
}
