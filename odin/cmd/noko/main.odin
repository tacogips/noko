package main

import tui "../../tui"
import catalog "../../catalog"
import "core:os"
import aicli "../../aicli"
import documentcli "../../documentcli"
import flowapi "../../flowapi"
import flowgraph "../../flowgraph"
import flowrun "../../flowrun"
import knowledgecli "../../knowledgecli"
import memorycli "../../memorycli"
import operator "../../operator"
import phcli "../../planhost/cli"
import pdfcli "../../pdfcli"
import quotacli "../../quotacli"
import runhost "../../runhost"
import topiccli "../../topiccli"
import workcli "../../workcli"
import searchcli "../../searchcli"
import workerhost "../../workerhost"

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

// A rerun or lineage selector stands alone and leads the serve tail. Any other
// placement, even as an operand, or a second mode selector is a mixed request.
rerun_mode_mixed :: proc(tail: []string) -> bool {
	selectors, others := 0, 0
	for arg in tail {
		switch arg {
		case "--rerun", "--lineage":
			selectors += 1
		case "--managed", "--catalog", "--runtime", "--launch", "--execute-workflow", "--generation", "--session-diff",
		     "--control", "--rerun-session", "--session-views":
			others += 1
		}
	}
	return selectors > 0 && (selectors > 1 || others > 0 || (tail[0] != "--rerun" && tail[0] != "--lineage"))
}

main :: proc() {
	args := os.args
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		os.exit(root_help())
	}
	// Local lexical search over caller-named committed stores.
	if len(args) >= 2 && args[1] == "search" {
		os.exit(searchcli.process_main(args[2:]))
	}
	// Offline local event ledger: exact `events` only, before the fallback.
	if len(args) >= 2 && args[1] == "events" {
		os.exit(events_main(args[2:]))
	}
	if len(args) >= 2 && args[1] == "session" {
		os.exit(runhost.session_main(args[2:]))
	}
	// Bounded offline worker placement. The private child entry is the exact tail
	// `__child` and runs only under a controller. `work` below is a different word.
	if len(args) >= 2 && args[1] == "worker" {
		os.exit(workerhost.process_main(args[2:]))
	}
	if len(args) >= 2 && args[1] == "tui" {
		os.exit(tui.process_main(args[2:]))
	}
	// Local profile commands (config, environment, doctor, version).
	if len(args) >= 2 && (args[1] == "config" || args[1] == "environment" || args[1] == "doctor" || args[1] == "version") {
		os.exit(local_main(args[1], args[2:]))
	}
	// Local work board: exact `work` only, before the fallback.
	if len(args) >= 2 && args[1] == "work" {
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
	// Local specialist delegation: exact words only, before the fallback.
	if len(args) >= 2 && (args[1] == "specialist" || args[1] == "drone") {
		os.exit(workcli.delegation_main(args[1], args[2:], nil, specialist_runner))
	}
	// The API server owns its cleanup before returning to os.exit.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "serve" {
		// Mixed rerun requests reach no host. The empty tail is the usage exit.
		if rerun_mode_mixed(args[3:]) { os.exit(rerun_serve_main(nil)) }
		// A leading --managed selects managed grants. It is matched before the
		// catalog scan, and its exact parser rejects mixed selectors with exit 2.
		if len(args) >= 4 && args[3] == "--managed" { os.exit(managed_serve_main(args[3:])) }
		// Any --catalog argument selects the catalog host; invalid forms
		// exit 2 there and never reach the legacy file server.
		for arg in args[3:] {
			if arg == "--catalog" { os.exit(catalog_serve_main(args[3:])) }
		}
		// A leading --runtime selects the one-read runtime host; its tail is
		// validated there and invalid forms exit 2 before stdin or bind.
		if len(args) >= 4 && args[3] == "--runtime" { os.exit(runtime_serve_main(args[3:])) }
		// A leading --launch selects the one-launch host, a distinct opt-in sibling.
		if len(args) >= 4 && args[3] == "--launch" { os.exit(launch_serve_main(args[3:])) }
		// The typed executeWorkflow host is its own exclusive mode.
		if len(args) >= 4 && args[3] == "--execute-workflow" { os.exit(execute_serve_main(args[3:])) }
		// A leading --generation selects the generation-controlled local host. Its
		// tail is validated there and invalid forms exit 2 before stdin or a bind.
		if len(args) >= 4 && args[3] == "--generation" { os.exit(generation_serve_main(args[3:])) }
		// A leading --session-diff selects the one-comparison host in its own branch.
		if len(args) >= 4 && args[3] == "--session-diff" { os.exit(diff_serve_main(args[3:])) }
		// A leading --control selects the one-mutation control host (R6). Its
		// tail is validated there and invalid forms exit 2 before stdin or bind.
		if len(args) >= 4 && args[3] == "--control" { os.exit(control_serve_main(args[3:])) }
		// A leading --rerun or --lineage selects the bounded rerun host. Its tail
		// is validated there and invalid forms exit 2 before stdin or bind.
		if len(args) >= 4 && (args[3] == "--rerun" || args[3] == "--lineage") { os.exit(rerun_serve_main(args[3:])) }
		// The typed rerunSession host is its own exclusive mode.
		if len(args) >= 4 && args[3] == "--rerun-session" { os.exit(session_rerun_main(args[3:])) }
		// A leading --session-views selects the read-only view host. Invalid
		// forms exit 2 there before stdin, any store or a bind.
		if len(args) >= 4 && args[3] == "--session-views" { os.exit(views_serve_main(args[3:])) }
		os.exit(flowapi.process_main(args[3:]))
	}
	// Explicit local Git finalization of one confirmed run; exact forms only.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "git-finalize" {
		os.exit(runhost.git_finalize_main(args[3:]))
	}
	// Durable verbs branch before the workflow fallback: status/cancel/
	// resume always, and run only with a leading --store. Every other
	// `workflow run` tail (including `run --help` and malformed standalone
	// tails) stays on the existing standalone runner below.
	if len(args) >= 3 && args[1] == "workflow" &&
	   (args[2] == "status" || args[2] == "cancel" || args[2] == "resume" || args[2] == "continue") {
		os.exit(runhost.process_main(args[2], args[3:]))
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
		os.exit(runhost.process_main(args[2], args[3:]))
	}
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "review-run" {
		os.exit(phcli.review_main(args[3:]))
	}
	// Standalone runs use the same planhost admission as validate.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "run" {
		os.exit(phcli.run_main(args[3:]))
	}
	// Exactly `noko workflow validate ...` reports the admitted digests.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "validate" {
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
			os.exit(0)
		}
		os.exit(catalog_dispatch(tail))
	}
	if len(args) >= 2 && args[1] == "workflow" {
		os.exit(flowgraph.process_main(args[2:]))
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
	// Versioned durable memory in a private store, independent of knowledge.
	if len(args) >= 2 && args[1] == "memory" {
		flowrun.native_ignore_sigpipe()
		os.exit(memorycli.run(args[2:], memorycli.Streams{in_fd = 0, out_fd = 1, err_fd = 2}, context.allocator))
	}
	// Local topic policy of one MainBot in a private store; exact `topic` only.
	if len(args) >= 2 && args[1] == "topic" {
		flowrun.native_ignore_sigpipe()
		os.exit(topiccli.process_main(args[2:]))
	}
	// Local document detection and conversion; parsing and admission precede any path.
	if len(args) >= 2 && args[1] == "document" {
		os.exit(documentcli.process_main(args[2:]))
	}
	// Read-only service catalog discovery. It never falls through to agent routing.
	if len(args) >= 2 && args[1] == "service" {
		os.exit(service_main(args[2:]))
	}
	// Exact `ai quota` never falls through to the AI run parser.
	if len(args) >= 3 && args[1] == "ai" && args[2] == "quota" {
		os.exit(quotacli.process_main(args[3:]))
	}
	os.exit(aicli.process_main(args))
}
