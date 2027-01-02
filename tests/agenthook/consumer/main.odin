package main

// An independent consumer of the public decision and host APIs. It performs no
// filesystem effect: the empty root is refused before any open.

import "core:fmt"
import "core:os"
import agenthook "../../../odin/agenthook"
import hookcli "../../../odin/hookcli"
import pdfcli "../../../odin/pdfcli"

require :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

main :: proc() {
	args, usage := hookcli.parse_args([]string{"cursor", "--dry-run"})
	require(usage == .None, "arguments")
	env := agenthook.Env{workflow = "w", execution = "e", node = "n", node_execution = "x"}
	decision := agenthook.decide(args.vendor, args.source, false, nil, env)
	outcome := agenthook.settle(decision, .Refused)
	require(outcome.status == .Ok && outcome.preview, "preview")
	require(agenthook.event_name(outcome.receipt.event) == "SessionStart", "event")

	w: pdfcli.Writer
	require(pdfcli.writer_init(&w, hookcli.MAX_RESULT_BYTES, context.allocator), "writer")
	defer pdfcli.writer_destroy(&w)
	hookcli.render_result(&w, args, outcome)
	require(pdfcli.writer_ok(&w), "render")
	require(string(w.buf[:]) == `{"command":"cursor","records":["vendor=cursor","event=SessionStart","agentSessionId=dry-run"],"scope":"hook","status":"ok","target":"dry-run"}` + "\n", "result bytes")

	line := "{}\n"
	require(hookcli.append_capture("", transmute([]u8)line) == .Refused, "empty root")
}
