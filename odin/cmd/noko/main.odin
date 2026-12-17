package main

// Thin executable for `noko`. `noko pdf ...` is handled by package pdfcli;
// every other invocation, `ai run` and `--version` included, is delegated to
// package aicli unchanged. The only addition is the discovery suffix that
// follows a successful top-level, `ai` or `ai run` help text, so that
// `noko --help` finds the pdf commands while aicli's own help stays unchanged.

import "core:os"
import aicli "../../aicli"
import cliargs "../../cliargs"
import flowapi "../../flowapi"
import flowgraph "../../flowgraph"
import phcli "../../planhost/cli"
import pdfcli "../../pdfcli"
import runhost "../../runhost"

DISCOVERY :: "\nmore commands:\n  noko pdf --help    read-only local PDF inspection (info, pages, text)\n"

main :: proc() {
	args := os.args
	// The API server owns its cleanup before returning to os.exit.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "serve" {
		os.exit(flowapi.process_main(args[3:]))
	}
	// Durable verbs branch before the workflow fallback: status/cancel/
	// resume always, and run only with a leading --store. Every other
	// `workflow run` tail (including `run --help` and malformed standalone
	// tails) stays on the existing standalone runner below.
	if len(args) >= 3 && args[1] == "workflow" &&
	   (args[2] == "status" || args[2] == "cancel" || args[2] == "resume") {
		os.exit(runhost.process_main(args[2], args[3:]))
	}
	if len(args) >= 4 && args[1] == "workflow" && args[2] == "run" && args[3] == "--store" {
		os.exit(runhost.process_main(args[2], args[3:]))
	}
	// Standalone runs use the same planhost admission as validate.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "run" {
		os.exit(phcli.run_main(args[3:]))
	}
	// Exactly `noko workflow validate ...` reports the admitted digests.
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "validate" {
		os.exit(phcli.validate_main(args[3:]))
	}
	if len(args) >= 2 && args[1] == "workflow" {
		os.exit(flowgraph.process_main(args[2:]))
	}
	if len(args) >= 2 && args[1] == "pdf" {
		os.exit(pdfcli.process_main(args[2:]))
	}
	code := aicli.process_main(args)
	if code == 0 {
		items: [aicli.RUN_ITEMS]cliargs.Item
		tail: []string
		if len(args) > 0 {
			tail = args[1:] // never slice an empty argv
		}
		if aicli.decide(tail, items[:]).kind == .Help {
			if !pdfcli.write_all(.Out, DISCOVERY) {
				_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
				code = 1
			}
		}
	}
	os.exit(code)
}
