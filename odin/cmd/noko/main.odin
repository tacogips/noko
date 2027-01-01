package main

import tui "../../tui"
import catalog "../../catalog"
import commandrun "../../commandrun"
import containerrun "../../containerrun"
import "../../pluginrun"
import clispec "../../catalog/clispec"
import containercli "../../containercli"
import sandboxcli "../../sandbox/cli"
import "core:os"
import "core:strings"
import aicli "../../aicli"
import connectorhost "../../connectors/host"
import cachecli "../../cachecli"
import authcli "../../authcli"
import documentcli "../../documentcli"
import flowapi "../../flowapi"
import flowgraph "../../flowgraph"
import flowrun "../../flowrun"
import hookcli "../../hookcli"
import knowledgecli "../../knowledgecli"
import loopcli "../../loopcli"
import loopbaselinecli "../../loopbaselinecli"
import memorycli "../../memorycli"
import nrhost "../../noderun/host"
import memoryrecordcli "../../memoryrecordcli"
import operator "../../operator"
import phcli "../../planhost/cli"
import pluginlocal "../../pluginregistry/local"
import pdfcli "../../pdfcli"
import plugincli "../../plugincli"
import pkgcli "../../pkgcli"
import publicturns "../../publicturns"
import quotacli "../../quotacli"
import subscriptionargs "subscriptionargs"
import runhost "../../runhost"
import topiccli "../../topiccli"
import workcli "../../workcli"
import searchcli "../../searchcli"
import voice "../../voice"
import researchcli "../../researchcli"
import workerhost "../../workerhost"
import description "../../workflowdescription"
import sessionhandover "../../sessionhandover"
import sessioncli "../../sessioncli"
import meshcli "../../meshcli"
import meshagent "../../meshagent"
import sessionsnapshot "../../sessionsnapshot"
import webcli "../../webcli"
import delegate "../../delegate"
import sendcli "../../sendcli"
import storagecli "../../storagecli"
import specialistcli "../../specialistcli"
import workflowcli "../../workflowcli"
import workflowhttp "../../workflowhttp"

// Root discovery is exactly one argument equal to --help or -h. It renders
// the operator registry into a stack buffer and performs no other effect.
root_help :: proc() -> int {
	buf: [operator.ROOT_BUF_CAP]u8
	out, ok := operator.render_root(buf[:])
	flowrun.native_ignore_sigpipe()
	if ok && pdfcli.write_all(.Out, string(out)) {
		return 0
	}
	_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
	return 1
}

// The plugin verbs that acquire or launch. Every other verb keeps its owner.
plugin_exec_word :: proc(word: string) -> bool {
	return word == "download" || word == "action" || word == "exec"
}

// The reserved words of `workflow serve` (docs/migration/noko-serve-selection.md):
// twenty leading modes and two spellings admitted only inside one of them.
Serve_Token :: enum {
	None,
	Profiles,
	Console,
	Configuration,
	Managed,
	Session_Directory,
	Session_Activity,
	Loop_Views,
	Manager,
	Catalog,
	Configuration_Profiles,
	Configuration_Admin,
	Runtime,
	Launch,
	Execute_Workflow,
	Generation,
	Session_Diff,
	Control,
	Rerun,
	Lineage,
	Rerun_Session,
	Session_Views,
	Session_Snapshot,
}

// The one mapping of spellings. Exact words only.
serve_token :: proc(arg: string) -> Serve_Token {
	switch arg {
	case "--profiles": return .Profiles
	case "--console": return .Console
	case "--configuration": return .Configuration
	case "--managed": return .Managed
	case "--session-directory": return .Session_Directory
	case "--session-activity": return .Session_Activity
	case "--loop-views": return .Loop_Views
	case "--manager": return .Manager
	case "--catalog": return .Catalog
	case "--configuration-profiles": return .Configuration_Profiles
	case "--configuration-admin": return .Configuration_Admin
	case "--runtime": return .Runtime
	case "--launch": return .Launch
	case "--execute-workflow": return .Execute_Workflow
	case "--generation": return .Generation
	case "--session-diff": return .Session_Diff
	case "--control": return .Control
	case "--rerun": return .Rerun
	case "--lineage": return .Lineage
	case "--rerun-session": return .Rerun_Session
	case "--session-views": return .Session_Views
	case "--session-snapshot": return .Session_Snapshot
	}
	return .None
}

// Options whose value the owning parser may take as any text. A reserved-looking
// `--` word there is refused rather than read as data.
serve_takes_value :: proc(option: string) -> bool {
	switch option {
	case "--allow-dependency", "--workflow-name", "--workflow-id", "--run-id", "--from-run", "--from-step",
	     "--question-id", "--profile", "--instance", "--workflow", "--source-identity", "--scope", "--directory",
	     "--storage", "--workdir", "--home", "--model":
		return true
	}
	return false
}

// Where each nested spelling stands, counting the leading mode as zero.
// `--configuration --profiles`.
UNIFIED_PROFILES_AT :: 1
// `--generation G --runtime N`.
GENERATION_RUNTIME_AT :: 2
// `--generation G --runtime N --store ROOT --console PROFILE` and its length.
GENERATION_CONSOLE_AT :: 6
GENERATION_CONSOLE_ARGS :: 8
// `--managed catalog --keys DIR --instance I --generation G`.
MANAGED_CATALOG_GENERATION_AT :: 6
// `--managed runtime N --store ROOT --keys DIR --instance I --generation G`.
MANAGED_RUNTIME_GENERATION_AT :: 9

// Decide one `workflow serve` tail before any effect. Admitted means the whole
// tail goes to the entry of `lead`, or to the file server when `lead` is None.
serve_select :: proc(tail: []string) -> (lead: Serve_Token, admitted: bool) {
	if len(tail) == 0 { return .None, false }
	first := serve_token(tail[0])
	if first == .Profiles || first == .Console { return .None, false }
	unified, console, managed := false, false, false
	for i in 1 ..< len(tail) {
		arg := tail[i]
		#partial switch serve_token(arg) {
		case .None:
			if !strings.has_prefix(arg, "--") { continue }
			if serve_takes_value(tail[i - 1]) { return .None, false }
			// The administrative profile NAME is positional.
			if first == .Configuration_Admin && i == 1 && !(len(tail) == 2 && arg == "--help") { return .None, false }
		case .Profiles:
			if first != .Configuration || i != UNIFIED_PROFILES_AT { return .None, false }
			unified = true
		case .Console:
			if first != .Generation || i != GENERATION_CONSOLE_AT { return .None, false }
			console = true
		case .Runtime:
			if first != .Generation || i != GENERATION_RUNTIME_AT { return .None, false }
			console = true
		case .Generation:
			catalog_form := tail[1] == "catalog" && i == MANAGED_CATALOG_GENERATION_AT
			runtime_form := tail[1] == "runtime" && i == MANAGED_RUNTIME_GENERATION_AT
			if first != .Managed || !(catalog_form || runtime_form) { return .None, false }
			managed = true
		case:
			return .None, false
		}
	}
	// A nested spelling stands only inside its complete containing grammar.
	complete := true
	if unified { _, _, complete = config_unified_parse(tail) }
	if managed { _, complete = managed_serve_parse(tail) }
	if console {
		if len(tail) == GENERATION_CONSOLE_ARGS && tail[GENERATION_CONSOLE_AT] == "--console" {
			_, _, complete = console_serve_parse(tail)
		} else {
			_, _, complete = generation_serve_parse(tail)
		}
	}
	if !complete { return .None, false }
	if first == .None && !(len(tail) == 1 && tail[0] == "--help") {
		// File forms: their own three options and a path that is not an option.
		for arg in tail {
			if strings.has_prefix(arg, "--") && arg != "--once" && arg != "--file" && arg != "--check-agent" {
				return .None, false
			}
		}
		route, path, _, _ := flowapi.route_ex(tail)
		if route == .Usage || strings.has_prefix(path, "--") { return .None, false }
	}
	return first, true
}

// The fixed usage of a refused tail. It only picks a diagnostic and runs nothing.
serve_refusal_usage :: proc(tail: []string) -> string {
	if rerun_mode_mixed(tail) { return RERUN_SERVE_USAGE }
	if config_unified_selected(tail) { return CONFIG_UNIFIED_USAGE }
	if len(tail) == 0 { return flowapi.USAGE_LINE }
	first := serve_token(tail[0])
	#partial switch first {
	case .Managed: return MANAGED_USAGE
	case .Session_Directory: return DIRECTORY_SERVE_USAGE
	case .Session_Activity: return ACTIVITY_SERVE_USAGE
	case .Loop_Views: return LOOP_SERVE_USAGE
	case .Manager: return MANAGER_SERVE_USAGE
	}
	present: bit_set[Serve_Token]
	for arg in tail { present += {serve_token(arg)} }
	if .Catalog in present { return CATALOG_SERVE_USAGE }
	if .Configuration_Profiles in present { return CONFIG_PROFILES_USAGE }
	if .Configuration_Admin in present { return CONFIG_ADMIN_USAGE }
	#partial switch first {
	case .Configuration: return CONFIG_SERVE_USAGE
	case .Runtime: return RUNTIME_SERVE_USAGE
	case .Launch: return LAUNCH_SERVE_USAGE
	case .Execute_Workflow: return EXECUTE_SERVE_USAGE
	case .Generation:
		console := len(tail) == GENERATION_CONSOLE_ARGS && tail[GENERATION_CONSOLE_AT] == "--console"
		return CONSOLE_USAGE if console else GEN_USAGE
	case .Session_Diff: return DIFF_SERVE_USAGE
	case .Control: return CONTROL_SERVE_USAGE
	case .Rerun, .Lineage: return RERUN_SERVE_USAGE
	case .Rerun_Session: return SESSION_RERUN_USAGE
	case .Session_Views: return VIEWS_SERVE_USAGE
	case .Session_Snapshot: return SNAPSHOT_SERVE_USAGE
	}
	return flowapi.USAGE_LINE
}

// A rerun or lineage selector stands alone and leads the serve tail. Any other
// placement, even as an operand, or a second reserved word is a mixed request.
rerun_mode_mixed :: proc(tail: []string) -> bool {
	selectors, others := 0, 0
	for arg in tail {
		#partial switch serve_token(arg) {
		case .Rerun, .Lineage: selectors += 1
		case .None:
		case: others += 1
		}
	}
	if selectors == 0 { return false }
	first := serve_token(tail[0])
	return selectors > 1 || others > 0 || (first != .Rerun && first != .Lineage)
}

main :: proc() {
	completed: bool
	// The private trust helper of the public HTTP transport, then its install.
	if handled, code := publicturns.enter(); handled { os.exit(code) }
	args := os.args
	if len(args) == 2 && args[1] == commandrun.GUARD_VERB {os.exit(commandrun.guard_main())}
	when ODIN_OS == .Darwin {
		if len(args) >= 2 && args[1] == "__desktop-job" {os.exit(desktop_job_main(args[2:]))}
		if len(args) >= 2 && args[1] == SERVICE_CHILD_SUPERVISOR {os.exit(service_child_owner(args[2:]))}
	}
	// The helper of a container step is this same program too.
	if len(args) >= 2 && args[1] == containerrun.CLIENT_VERB {os.exit(containerrun.client_main(args[2:]))}
	if len(args) == 2 && args[1] == pluginrun.GUARD_VERB {os.exit(pluginrun.guard_main())}
	// Private records owner child. Only its own parser accepts a tail.
	if len(args) >= 2 && args[1] == RECORDS_OWNER_MODE {
		os.exit(records_owner_main(args[2:]))
	}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		os.exit(root_help())
	}
	// Embedded agent guides: `help [COMMAND]`, `--skill` and `COMMAND --skill` only.
	if len(args) >= 2 && (args[1] == "help" || args[len(args) - 1] == "--skill") {
		if code, handled := guide_main(args[1:]); handled { os.exit(code) }
	}
	when ODIN_OS == .Darwin {
		if len(args) >= 2 && args[1] == "connector" {
			if code, handled := connector_family_help(args[2:]); handled {os.exit(code)}
		}
	}
	// Launch commands that leave the model unnamed get the configured one here,
	// so parsers, grants and drivers see one explicit model.
	when ODIN_OS == .Darwin {
		filled, refused := model_args_apply(args)
		if refused != 0 {
			os.exit(refused)
		}
		args = filled
	}
	// Local operator records: the exact pair `service records` owns its tails.
	if records_cli_route(args) {
		os.exit(records_cli_main(args[3:]))
	}
	// The workflowSession actions claim only their exact prefix and action pairs.
	if len(args) >= 3 && sessionsnapshot.selector_of(args[1], args[2]) == .Snapshot {
		os.exit(snapshot_cli_main(args[3:]))
	}
	// Opt-in voice devices and capture through the verified helper: exact `voice`.
	if len(args) >= 2 && args[1] == "voice" {
		os.exit(voice.process_main(args[2:]))
	}
	// Offline node catalog queries: exact `node list` and `node search` only.
	if len(args) >= 3 && args[1] == "node" && (args[2] == "list" || args[2] == "search") {
		os.exit(node_catalog_main(args[2], args[3:]))
	}
	// Standalone built-in node execution: exact `node run`. Its alias `rrun` is below.
	if len(args) >= 3 && args[1] == "node" && args[2] == "run" {
		os.exit(nrhost.process_main(.Node_Run, args[3:]))
	}
	// Local plugin installation: exact `node install` only.
	// Acquisition and confined fixture execution: exact `plugin download`,
	// `plugin action` and `plugin exec`.
	when ODIN_OS == .Darwin {
		if len(args) >= 3 && args[1] == "node" && args[2] == "install" {
			os.exit(node_install_main(args[3:]))
		}
		if len(args) >= 3 && args[1] == "plugin" && plugin_exec_word(args[2]) {
			os.exit(plugin_exec_main(args[2:]))
		}
	}
	// Offline owner plugin policy: exactly `plugin config-dir` and `plugin config`.
	if len(args) >= 3 && args[1] == "plugin" && (args[2] == "config-dir" || args[2] == "config") {
		os.exit(plugincli.process_main(args[2:]))
	}
	// Local plugin registry lifecycle: only the words its decoder owns. Other
	// `plugin` words, including config and config-dir, stay with their owners.
	if len(args) >= 3 && args[1] == "plugin" &&
	   pluginlocal.handles(args[2]) {
		flowrun.native_ignore_sigpipe()
		os.exit(pluginlocal.process_main(args[2:]))
	}
	// Local web user records: exact `auth` only.
	if len(args) >= 2 && args[1] == "auth" {
		os.exit(authcli.process_main(args[2:]))
	}
	// Local lexical search over caller-named committed stores.
	if len(args) >= 2 && args[1] == "search" {
		os.exit(searchcli.process_main(args[2:]))
	}
	// Standalone built-in node execution: `rrun`, the alias of `node run`.
	if len(args) >= 2 && args[1] == "rrun" {
		os.exit(nrhost.process_main(.Rrun, args[2:]))
	}
	// Package store lifecycle and execution. These verbs need the database and
	// run hosts, which pkgcli must not import, so they branch before it.
	if len(args) >= 3 && args[1] == "package" && package_store_claims(args[2]) {
		flowrun.native_ignore_sigpipe()
		os.exit(package_store_main(args[2:]))
	}
	if len(args) >= 4 && args[1] == "workflow" && args[2] == "package" && package_store_claims(args[3]) {
		flowrun.native_ignore_sigpipe()
		os.exit(package_store_main(args[3:]))
	}
	// Local workflow packages, spelled `package` or `workflow package`. pkgcli
	// decides which verbs it claims and receives the same verb tail either way.
	if len(args) >= 3 && args[1] == "package" && pkgcli.claims(args[2]) {
		flowrun.native_ignore_sigpipe()
		if registry_grant_present(args[2:]) {os.exit(package_query_main(args[2:]))}
		os.exit(pkgcli.process_main(args[2:]))
	}
	if len(args) >= 4 && args[1] == "workflow" && args[2] == "package" && pkgcli.claims(args[3]) {
		flowrun.native_ignore_sigpipe()
		if registry_grant_present(args[3:]) {os.exit(package_query_main(args[3:]))}
		os.exit(pkgcli.process_main(args[3:]))
	}
	// Exact `hook` only, before the fallback. `intake` and a lone family help alias
	// belong to the local intake host, every other tail to the agent hook receipts.
	if len(args) >= 2 && args[1] == "hook" {
		if len(args) >= 3 && (args[2] == "intake" || (len(args) == 3 && (args[2] == "--help" || args[2] == "-h"))) {
			os.exit(hook_main(args[2:]))
		}
		os.exit(hookcli.process_main(args[2:]))
	}
	// Local research conversations: exact `research` only, before the fallback.
	if len(args) >= 2 && args[1] == "research" {
		os.exit(researchcli.process_main(args[2:], research_model, research_read_run))
	}
	// Local routine registry: exact `routine` only, before the fallback.
	if len(args) >= 2 && args[1] == "routine" {
		flowrun.native_ignore_sigpipe()
		os.exit(routine_main(args[2:]))
	}
	// Explicit persistent search index: its own command, never a search mode.
	if len(args) >= 2 && args[1] == "search-index" {
		os.exit(searchcli.process_index_main(args[2:]))
	}
	// Local provider metadata: exact `provider` only, before the fallback.
	if len(args) >= 2 && args[1] == "provider" {
		flowrun.native_ignore_sigpipe()
		os.exit(provider_main(args[2:]))
	}
	// Offline local model catalog: exact `model` only, before the fallback.
	if len(args) >= 2 && args[1] == "model" {
		flowrun.native_ignore_sigpipe()
		os.exit(model_main(args[2:]))
	}
	// Loopback web host and its probes: exact top-level `serve` only.
	if len(args) >= 2 && args[1] == "serve" {
		os.exit(webcli.process_main(args[2:]))
	}
	// Offline local event ledger: exact `events` only, before the fallback.
	if len(args) >= 2 && args[1] == "events" {
		if len(args) >= 3 && (args[2] == "list" || args[2] == "replies") { os.exit(events_history_main(args[2], args[3:])) }
		os.exit(events_main(args[2:]))
	}
	// Exact `session health` and the two GraphQL session helpers, before the
	// session and agent fallbacks.
	if len(args) >= 3 && args[1] == "session" && args[2] == "health" {
		os.exit(session_health_main(args[3:]))
	}
	if len(args) >= 3 && (args[1] == "graphql" || args[1] == "gql") && (args[2] == "session-health" || args[2] == "session-progress") {
		os.exit(graphql_session_report_main(args[2:]))
	}
	// Offline typed GraphQL documents over one explicit local grant.
	if len(args) >= 2 && (args[1] == "graphql" || args[1] == "gql") {
		os.exit(graphql_main(args[2:]))
	}
	// The default run store: session commands that name no store.
	if len(args) >= 3 && args[1] == "session" && default_session_routed(args[2:]) {
		os.exit(run_retention_exit(default_session_main(args[2:], &completed), &completed))
	}
	// The five exact history and recovery verbs, before the other session forms.
	if len(args) >= 3 && args[1] == "session" {
		if _, routed := sessioncli.action_of(args[2]); routed { os.exit(session_commands_main(args[2:])) }
	}
	if len(args) >= 2 && args[1] == "session" {
		if len(args) >= 3 && args[2] == "handover" { os.exit(sessionhandover.process_main(args[3:])) }
		os.exit(runhost.session_main(args[2:]))
	}
	// Local review loop reads: the six exact verbs and standalone family help.
	// Every other `loop` form stays with the existing dispatch below.
	if len(args) >= 3 && args[1] == "loop" && loopcli.routed(args[2:]) {
		os.exit(loop_main(args[2:]))
	}
	// Local loop baseline and gate regression: these exact verbs only.
	if len(args) >= 3 && args[1] == "loop" && (args[2] == "baseline" || args[2] == "findings" || args[2] == "regress") {
		os.exit(loopbaselinecli.process_main(args[2:]))
	}
	if len(args) >= 3 && args[1] == "loop" && (args[2] == "diff" || args[2] == "promote" || args[2] == "recover" || args[2] == "start") {
		os.exit(loop_ops_main(args[2:]))
	}
	// Read-only local storage sweep report: exact `gc` only, before the fallback.
	if len(args) >= 2 && args[1] == "gc" {
		os.exit(gc_main(args[2:]))
	}
	// Bounded offline worker placement. The private child entry is the exact tail
	// `__child` and runs only under a controller. `work` below is a different word.
	if len(args) >= 2 && args[1] == "worker" {
		os.exit(workerhost.process_main(args[2:]))
	}
	if len(args) >= 2 && args[1] == "tui" {
		if len(args) == 2 { os.exit(tui_runs_main()) }
		if args[2] == "--inspect" { os.exit(inspect_main(args[3:])) }
		if tui_desk_claims(args[2]) { os.exit(tui_desk_main(args[2:])) }
		os.exit(tui.process_main(args[2:]))
	}
	// Local profile commands (config, environment, doctor, version).
	if len(args) >= 2 && (args[1] == "config" || args[1] == "environment" || args[1] == "doctor" || args[1] == "version") {
		os.exit(local_main(args[1], args[2:]))
	}
	// Local task handover and attempts: exact `task` only, before the fallback.
	if len(args) >= 2 && args[1] == "task" {
		os.exit(task_main(args[2:]))
	}
	// Local work board: exact `work` and the historical `board` spellings of the
	// same board, before the fallback.
	if len(args) >= 2 && (args[1] == "work" || args[1] == "board") {
		if args[1] == "board" { os.exit(workcli.board_main(args[2:])) }
		// Leading `serve` selects the loopback list host. Its tail is validated
		// there and invalid forms exit 2 before stdin, any store or a bind.
		if len(args) >= 3 && args[2] == "serve" { os.exit(work_serve_main(args[3:])) }
		// A review of a delegated task names its topic policy directory.
		if len(args) >= 3 && (args[2] == "accept" || args[2] == "reject" || args[2] == "supersede" || args[2] == "reopen") {
			for arg in args[3:] {
				if arg == "--topics" { os.exit(workcli.delegation_main("work", args[2:], nil, specialist_runner)) }
			}
		}
		os.exit(workcli.process_main(args[2:]))
	}
	// Named workflow instance authoring: exact `instance` only.
	if len(args) >= 2 && args[1] == "instance" {
		os.exit(instance_main(args[2:]))
	}
	// Local specialist delegation: exact words only, before the fallback.
	if len(args) >= 2 && (args[1] == "specialist" || args[1] == "drone") {
		// Exact specialist discovery words only. Everything else stays delegation.
		if len(args) >= 3 && args[1] == "specialist" && (args[2] == "catalog" || args[2] == "catalog-refresh") {
			os.exit(specialist_catalog_main(args[2:]))
		}
		// Store-backed job leaves: submit, status, cancel, smoke, reconcile,
		// execute and serve are handled here. Other words stay delegation.
		if len(args) >= 3 && args[1] == "specialist" {
			if args[2] == "tracker" {os.exit(specialist_tracker_main(args[3:]))}
			if _, job := specialistcli.leaf_of(args[2]); job { os.exit(specialist_jobs_main(args[2:])) }
		}
		if args[1] == "drone" && delegate.drone_is_delegate(args[2:]) { os.exit(delegate_drone_main(args[2:])) }
		os.exit(workcli.delegation_main(args[1], args[2:], nil, specialist_runner))
	}
	// Local instruction inbox: exact `send` only, before the fallback.
	if len(args) >= 2 && args[1] == "send" {
		if delegate.send_is_delegate(args[2:]) { os.exit(delegate_send_main(args[2:])) }
		os.exit(sendcli.process_main(args[2:], nil, specialist_runner))
	}
	// The API server owns its cleanup before returning to os.exit.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "serve" {
		// One decision over the whole tail. A refusal reaches no host.
		tail := args[3:]
		lead, admitted := serve_select(tail)
		if !admitted {
			flowrun.native_ignore_sigpipe() // a closed stderr still exits 2
			_ = pdfcli.write_all(.Err, serve_refusal_usage(tail))
			os.exit(2)
		}
		// The selected entry's exact parser accepts the tail before any effect.
		switch lead {
		case .None: os.exit(flowapi.process_main(tail))
		case .Configuration:
			if config_unified_selected(tail) { os.exit(config_unified_serve_main(tail)) }
			os.exit(config_serve_main(tail))
		case .Managed: os.exit(managed_serve_main(tail))
		case .Session_Directory: os.exit(session_directory_serve_main(tail))
		case .Session_Activity: os.exit(activity_serve_main(tail))
		case .Loop_Views: os.exit(loop_serve_main(tail))
		case .Manager: os.exit(manager_serve_main(tail))
		case .Catalog: os.exit(catalog_serve_main(tail))
		case .Configuration_Profiles: os.exit(config_profiles_serve_main(tail))
		case .Configuration_Admin: os.exit(config_admin_serve_main(tail))
		case .Runtime: os.exit(runtime_serve_main(tail))
		case .Launch: os.exit(launch_serve_main(tail))
		case .Execute_Workflow: os.exit(execute_serve_main(tail))
		case .Generation: os.exit(generation_serve_main(tail))
		case .Session_Diff: os.exit(diff_serve_main(tail))
		case .Control: os.exit(control_serve_main(tail))
		case .Rerun, .Lineage: os.exit(rerun_serve_main(tail))
		case .Rerun_Session: os.exit(session_rerun_main(tail))
		case .Session_Views: os.exit(views_serve_main(tail))
		case .Session_Snapshot: os.exit(snapshot_serve_main(tail))
		case .Profiles, .Console: // A modifier never leads an admitted tail.
		}
		os.exit(2)
	}
	// Local durable manager messages of one committed run.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "manager" {
		os.exit(manager_main(args[3:]))
	}
	// Explicit local Git finalization of one confirmed run; exact forms only.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "git-finalize" {
		os.exit(runhost.git_finalize_main(args[3:]))
	}
	// Definition descriptions: complete inspect, usage and status routing from
	// argv alone. Durable status spellings and file inspection are declined.
	if len(args) >= 3 && args[1] == "workflow" && description.claims(args[2:]) {
		os.exit(description_main(args[2:]))
	}
	if len(args) >= 4 && args[1] == "workflow" && (args[2] == "run" || args[2] == "resume") &&
	   args[3] == "--store" && runhost.media_selected(args[4:]) {
		os.exit(run_retention_exit(media_process_main(args[2], args[3:], &completed), &completed))
	}
	// Durable verbs branch before the workflow fallback: status/cancel/
	// resume always, and run only with a leading --store.
	if len(args) >= 3 && args[1] == "workflow" &&
	   (args[2] == "status" || args[2] == "cancel" || args[2] == "resume" || args[2] == "continue" || args[2] == "reconcile") {
		os.exit(run_retention_exit(public_workflow_process_main(args[2], args[3:], &completed), &completed))
	}
	// Local child reservations: one parent call of one child under one journal.
	if len(args) >= 3 && args[1] == "workflow" &&
	   (args[2] == "run-child" || args[2] == "resume-child" || args[2] == "cancel-child") {
		os.exit(runhost.family_main(args[2], args[3:]))
	}
	// A derived run from a settled one. Only the exact `rerun` word selects it.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "rerun" {
		os.exit(runhost.rerun_main(args[3:]))
	}
	// In-place model selection for durable runs (inspect | set).
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "model" {
		os.exit(runhost.model_main(args[3:]))
	}
	if len(args) >= 4 && args[1] == "workflow" && args[2] == "run" && args[3] == "--store" {
		// Any --catalog-snapshot selects the authorized catalog adapter. Its
		// invalid forms exit 2 there and never reach a file start.
		for arg in args[4:] {
			if arg == runhost.CATALOG_OPTION { os.exit(run_retention_exit(catalog_workflow_run(args[3:], &completed), &completed)) }
		}
		os.exit(run_retention_exit(runhost.process_main(args[2], args[3:], state_route_link(), completed = &completed), &completed))
	}
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "review-run" {
		os.exit(phcli.review_main(args[3:]))
	}
	// Standalone runs whose agent steps are HTTP provider turns: exact `--http`.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "run" && workflowhttp.claims(args[3:]) {
		os.exit(run_retention_exit(workflowhttp.process_main(args[3:], &completed), &completed))
	}
	// An explicit named reply can claim this tail after the store and HTTP routes.
	// Unclaimed tails go to standalone admission in their original order.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "run" {
		if code, claimed := direct_named_alias_main(args[3:], &completed); claimed {
			os.exit(run_retention_exit(code, &completed))
		}
		os.exit(run_retention_exit(phcli.run_main(args[3:], &completed), &completed))
	}
	// Definition validation and the legacy file digest forms.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "validate" {
		if description.claims_validation(args[3:]) {os.exit(effective_validation_main(args[2:]))}
		os.exit(phcli.validate_main(args[3:]))
	}
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "catalog" {
		tail := args[3:]
		if len(tail) == 1 && tail[0] == "--help" {
			if !pdfcli.write_all(.Out, "Usage: noko workflow catalog <command>\nSet NOKO_CATALOG_CONFIG and NOKO_CATALOG_STORE to absolute private directories.\n") {
				os.exit(1)
			}
			for descriptor in catalog.cli_descriptors {
				if !pdfcli.write_all(.Out, "  ") || !pdfcli.write_all(.Out, descriptor.usage) || !pdfcli.write_all(.Out, "\n") {
					os.exit(1)
				}
			}
			if !pdfcli.write_all(.Out, clispec.ACTIVATION_CATALOG_HELP) {
				os.exit(1)
			}
			os.exit(0)
		}
		os.exit(run_retention_exit(catalog_dispatch(tail, &completed), &completed))
	}
	// Shared catalog lifecycle: activate, deactivate, consolidate and definition
	// edits by exact words only.
	if len(args) >= 3 && args[1] == "workflow" && lifecycle_selected(args[2:]) {
		os.exit(lifecycle_main(args[2:]))
	}
	if len(args) >= 3 && args[1] == "workflow" {
		if diagnostic, claimed := workflow_definition_unsupported(args[2:]); claimed {
			_ = pdfcli.write_all(.Err, diagnostic)
			os.exit(2)
		}
	}
	// Offline manifest inspection: exact `workflow manifest validate` only.
	if len(args) >= 4 && args[1] == "workflow" && args[2] == "manifest" && args[3] == "validate" {
		flowrun.native_ignore_sigpipe()
		os.exit(pkgcli.workflow_process_main(args[4:]))
	}
	// Convert Rust workflow folders into current definitions. Opens no store.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "convert" {
		os.exit(workflow_convert_main(args[3:]))
	}
	// Direct catalog list, show, update, delete, import and export.
	if len(args) >= 3 && args[1] == "workflow" && workflowcli.claims(args[2:]) {
		os.exit(workflow_cli_main(args[2:]))
	}
	// Copy one catalog definition into an owned directory. Exactly these verbs.
	if len(args) >= 3 && args[1] == "workflow" && (args[2] == "checkout" || args[2] == "create") {
		os.exit(workflow_copy_main(args[2], args[3:]))
	}
	if len(args) >= 2 && args[1] == "workflow" {
		os.exit(flowgraph.process_main(args[2:], pdfcli.write_descriptor))
	}
	if len(args) >= 2 && args[1] == "pdf" {
		os.exit(pdfcli.process_main(args[2:]))
	}
	// Local user notes. SIGPIPE is ignored so a closed stdout is a reported
	// write failure; the streams are the process descriptors.
	if len(args) >= 2 && args[1] == "knowledge" {
		flowrun.native_ignore_sigpipe()
		os.exit(knowledgecli.run(args[2:], knowledgecli.Streams{in_fd = 0, out_fd = 1, err_fd = 2}, context.allocator))
	}
	// Local workflow cache maintenance, independent of memory and knowledge.
	if len(args) >= 2 && args[1] == "cache" {
		flowrun.native_ignore_sigpipe()
		os.exit(cachecli.process_main(args[2:]))
	}
	// Versioned durable memory in a private store, independent of knowledge.
	if len(args) >= 2 && args[1] == "memory" {
		flowrun.native_ignore_sigpipe()
		// Workflow records own only the requests their grammar accepts. The
		// choice happens before stdin or any store is touched.
		switch memoryrecordcli.route(args[2:], context.temp_allocator) {
		case .Record:
			os.exit(memory_record_main(args[2:]))
		case .Reject:
			os.exit(memoryrecordcli.reject(2))
		case .Raw:
		}
		os.exit(memorycli.run(args[2:], memorycli.Streams{in_fd = 0, out_fd = 1, err_fd = 2}, context.allocator))
	}
	// Container storage diagnostics: exact `storage container`, before the storage host.
	if len(args) >= 3 && args[1] == "storage" && args[2] == "container" {
		flowrun.native_ignore_sigpipe()
		os.exit(container_storage_main(args[3:]))
	}
	if len(args) >= 4 && args[1] == "storage" && args[2] == "s3" && args[3] == "serve" {
		os.exit(storage_s3_serve_main(args[4:]))
	}
	if len(args) >= 3 && args[1] == "storage" && args[2] == "s3" {
		os.exit(storage_s3_main(args[3:]))
	}
	// One local object operation through the sibling storage worker. Exact `storage` only,
	// and it never falls through to agent routing. Help and malformed input start nothing.
	if len(args) >= 2 && args[1] == "storage" {
		os.exit(storagecli.run(args[2:], storagecli.Streams{in_fd = 0, out_fd = 1, err_fd = 2}, context.allocator))
	}
	// Local topic policy of one MainBot in a private store; exact `topic` only.
	if len(args) >= 2 && args[1] == "topic" {
		flowrun.native_ignore_sigpipe()
		os.exit(topiccli.process_main(args[2:]))
	}
	// Read-only Gmail connector for an account signed in with `google auth login`.
	if len(args) >= 2 && args[1] == "gmail" {os.exit(gmail_main(args[2:]))}
	if len(args) >= 2 && args[1] == "google" {os.exit(google_main(args[2:]))}
	// Read and change Google Docs, Sheets and Drive with the sign-in of `noko google auth`.
	if len(args) >= 2 && args[1] == "gdocs" {os.exit(gdocs_main(args[2:]))}
	if len(args) >= 2 && args[1] == "calendar" {os.exit(calendar_main(args[2:]))}
	if len(args) >= 2 && args[1] == "notion" {os.exit(notion_main(args[2:]))}
	// Public web pages and feeds: public addresses only, no credential, untrusted text.
	if len(args) >= 2 && args[1] == "web" {
		os.exit(web_main(args[2:]))
	}
	if len(args) >= 2 && args[1] == "apple" {os.exit(apple_main(args[2:]))}
	// Local document detection and conversion; parsing and admission precede any path.
	if len(args) >= 2 && args[1] == "document" {
		os.exit(documentcli.process_main(args[2:]))
	}
	// Versioned local connector host; parsing and refusals precede any store or path.
	if len(args) >= 2 && args[1] == "connector" {
		when ODIN_OS == .Darwin {
			if code, handled := connector_family_run(args[2:]); handled {os.exit(code)}
		}
		os.exit(connectorhost.process_main(args[2:]))
	}
	// Read-only service catalog discovery. It never falls through to agent routing.
	if len(args) >= 2 && args[1] == "service" {
		os.exit(service_main(args[2:]))
	}
	// The subscription leaf and its discovery supplement have exact AI routes.
	if len(args) >= 2 && args[1] == "ai" {
		tail := args[2:]
		if route := subscriptionargs.route(tail); route != .Other {
			if route == .Leaf {tail = tail[1:]}
			os.exit(subscription_main(route, tail))
		}
	}
	// Exact `ai quota` never falls through to the AI run parser.
	if len(args) >= 3 && args[1] == "ai" && args[2] == "quota" {
		os.exit(quotacli.process_main(args[3:]))
	}
	// Local mesh administration in a private store; exact `mesh` only.
	if len(args) >= 2 && args[1] == "mesh" {
		flowrun.native_ignore_sigpipe()
		if meshagent.claims(args[2:]) {os.exit(mesh_agent_main(args[3:]))}
		os.exit(meshcli.process_main(args[2:]))
	}
	// One catalog-selected workflow step: exact `call-step` only, before the fallback.
	if len(args) >= 2 && args[1] == "call-step" {
		os.exit(call_step_main(args[2:]))
	}
	// Direct workflow execution and cross-workflow calls: exact `run` and
	// `workflow-call` only. Neither falls through to agent routing.
	if len(args) >= 2 && args[1] == "run" {
		os.exit(run_retention_exit(direct_run_main(args[2:], &completed), &completed))
	}
	if len(args) >= 2 && args[1] == "workflow-call" {
		os.exit(workflow_call_main(args[2:]))
	}
	// One command in a macOS sandbox: exact `sandbox run`.
	if len(args) >= 3 && args[1] == "sandbox" && args[2] == "run" {
		os.exit(sandboxcli.process_main(args[3:]))
	}
	// Local container profiles: the exact `sandbox container` words only.
	if len(args) >= 3 && args[1] == "sandbox" && args[2] == "container" {
		flowrun.native_ignore_sigpipe()
		os.exit(containercli.process_main(args[3:]))
	}
	// Container runtime setup guidance: exact `setup container`.
	if len(args) >= 3 && args[1] == "setup" && args[2] == "container" {
		flowrun.native_ignore_sigpipe()
		os.exit(container_setup_main(args[3:]))
	}
	os.exit(aicli.process_main(args))
}
