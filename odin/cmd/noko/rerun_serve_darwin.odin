#+build darwin
package main

// Rerun and lineage modes of `noko workflow serve`:
//
//   noko workflow serve --rerun --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P --from-step S GRANT
//   noko workflow serve --lineage C --store ROOT --once
//
// One authenticated loopback GraphQL operation for one operator-selected saved
// run family. A leading --rerun or --lineage selects the mode, after the
// --catalog and --runtime dispatch. Mixed modes, repeats, a missing --once or
// --allow, invalid operands, a missing grant and extra operands exit 2 before
// stdin is read or anything binds. The launch order, one-attempt lifetime and
// release order are those of the runtime host and live in oneshot_darwin.odin.
// The GRANT is the separate launch consent of "noko workflow rerun". It is never
// inferred from the bearer, the environment or the write scope.

import "core:mem"
import "core:time"
import cs "../../controlsession"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import "../../../vendor/odin-graphql/graphql/transport"

RERUN_SERVE_USAGE :: "usage: noko workflow serve --rerun --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P --from-step S GRANT\n" +
	"       noko workflow serve --lineage C --store ROOT --once\n"
RERUN_SERVE_HELP :: `usage: noko workflow serve --rerun --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P --from-step S GRANT
       noko workflow serve --lineage C --store ROOT --once
Serve exactly one GraphQL operation on 127.0.0.1. C and P are run ids (positive
decimals), ROOT an absolute private store, R the checked revision of P and S
the step id. GRANT is the complete launch grant of "noko workflow rerun"
(--authorize-launch --claude EXE --workdir DIR --home HOME) and is separate
consent. stdin carries exactly 64 lowercase hex characters and one LF, then EOF;
the request sends it as "Authorization: Bearer <secret>". On success stdout
receives one line, http://127.0.0.1:PORT/graphql. Exactly one request is
served, the server stops after 60 seconds (hard alarm at 61), and the response
is at most 64 KiB.
Mutation: workflowRerun(parentId: "P", childId: "C", fromStep: "S", ifRevision: "R")
Query:    sessionLineage(childId: "C")
workflowRerun returns the confirmed child id. sessionLineage returns the compact
JSON of the lineage object of "noko session lineage C --store ROOT --output json".
A refused, stale, busy, unconfirmed or expired operation answers with a fixed
error and no data. After a lost reply or an unconfirmed commit, inspect with
"noko session lineage C --store ROOT" and use the existing local commands.
`

Rerun_Serve_Options :: struct {
	mode:          Rerun_Mode,
	req:           runhost.Derive_Request,
	parent_text:   string, // borrowed from argv
	child_text:    string,
	revision_text: string,
	root:          string,
	lineage_id:    u64,
}

@(private = "file")
rerun_serve_reserved :: proc(tok: string) -> bool {
	switch tok {
	case "--control", "--runtime", "--catalog", "--session-diff", "--rerun", "--lineage", "--store", "--once", "--allow",
	     "--if-revision", "--run-id", "--from-run", "--from-step", "--question-id", "--answer", "--max-steps", "--deadline-ms",
	     "--allow-model", "--help":
		return true
	}
	return false
}

// Match the borrowed tail literally. help is true only for `--rerun --help` or
// `--lineage --help`.
rerun_serve_parse :: proc(tail: []string) -> (opts: Rerun_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && (tail[0] == "--rerun" || tail[0] == "--lineage") && tail[1] == "--help" { return {}, true, true }
	if len(tail) == 5 && tail[0] == "--lineage" && tail[2] == "--store" && tail[4] == "--once" {
		id, id_ok := runhost.canonical_run_id(tail[1])
		if !id_ok || !runhost.root_spelling_ok(tail[3]) { return {}, false, false }
		return Rerun_Serve_Options{mode = .Lineage, root = tail[3], child_text = tail[1], lineage_id = id}, false, true
	}
	if len(tail) < 15 || tail[0] != "--rerun" || tail[1] != "--once" || tail[2] != "--allow" || tail[3] != "rerun" ||
	   tail[4] != "--if-revision" || tail[6] != "--store" || tail[8] != "--run-id" || tail[10] != "--from-run" || tail[12] != "--from-step" {
		return {}, false, false
	}
	revision, revision_ok := runhost.canonical_run_id(tail[5])
	if !revision_ok || revision > 0xffff_ffff { return {}, false, false }
	grant := tail[14:]
	for tok in grant {
		if rerun_serve_reserved(tok) { return {}, false, false }
	}
	req, req_ok := runhost.rerun_request(tail[11], tail[9], tail[7], tail[13], grant)
	if !req_ok { return {}, false, false }
	return Rerun_Serve_Options{mode = .Rerun, req = req, parent_text = tail[11], child_text = tail[9], revision_text = tail[5], root = tail[7]}, false, true
}

Rerun_Serve :: struct {
	server:     Rerun_Server,
	using shot: Oneshot,
}

// Identify only a request carrying the launch bearer for this authority.
rerun_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Rerun_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = rerun_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

rerun_serve_close :: proc(serve: ^Rerun_Serve) {
	// Expiry, stop or release retires the write authority first.
	_ = cs.cs_retire(&serve.server.ctl)
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
rerun_mount_proc :: proc(ctx: rawptr) -> bool {
	return rerun_server_mount_ok(cast(^Rerun_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --rerun or --lineage.
rerun_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := rerun_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, RERUN_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, RERUN_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := rerun_serve_run(opts, start)
	// Every resource is released by now. Restore the signals and report the stop.
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
rerun_serve_run :: proc(opts: Rerun_Serve_Options, start: time.Tick) -> int {
	serve: Rerun_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	inited: bool
	if opts.mode == .Rerun {
		inited = rerun_server_init(&serve.server, opts.req, opts.parent_text, opts.child_text, opts.revision_text, rerun_run_native, nil)
	} else {
		inited = lineage_server_init(&serve.server, opts.root, opts.child_text, opts.lineage_id, lineage_read_native, nil)
	}
	if !inited { return catalog_serve_fail("operands", 1) }
	serve.server.ctx = rawptr(&serve.server)
	serve.server.start = start
	defer rerun_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = rerun_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, rerun_mount_proc, rawptr(&serve.server),
		rerun_server_execute_proc, rawptr(&serve.server), rerun_serve_identify, rawptr(&serve),
		rerun_limits(), start,
	)
}
