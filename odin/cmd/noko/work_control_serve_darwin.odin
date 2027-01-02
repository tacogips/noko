#+build darwin
package main

// Write mode of `noko work serve`:
//
//   noko work serve --store ROOT --topic TOPIC --write-once --profile local --target local --operation noko.work.ACTION --write --task ID --caller KEY --expected V --if-revision R --entry E --ttl SECONDS
//
// One authenticated loopback GraphQL mutation that applies one existing signed
// handover edit to one task of one topic (docs/migration/noko-graphql-work-control.md).
// The mode is selected inside work_serve_main by a --write-once token, so the
// read-only --once mode, its help bytes and every discovery output stay as they
// were. Mixed modes, repeats, unknown actions, reordered or extra operands and
// invalid values exit 2 before stdin is read, any store is touched or anything
// binds. The launch order, one-attempt lifetime and release order are those of
// the runtime host and live in oneshot_darwin.odin. The grant is single use,
// write once and fixed before stdin. It never signs and never infers a right
// from the bearer, the environment or a supplied actor.

import "core:mem"
import "core:time"
import turn "../../turnproposal"
import rs "../../runtimesession"
import pdfcli "../../pdfcli"
import wb "../../workboard"
import workcli "../../workcli"
import wcn "../../workcontrol"
import wp "../../workplan"
import "../../../vendor/odin-graphql/graphql/transport"

WORK_CONTROL_USAGE :: "usage: noko work serve --store ROOT --topic TOPIC --write-once --profile local --target local --operation noko.work.ACTION --write --task ID --caller KEY --expected V --if-revision R --entry E --ttl SECONDS\n"
WORK_CONTROL_HELP :: `usage: noko work serve --store ROOT --topic TOPIC --write-once --profile local --target local --operation noko.work.ACTION --write --task ID --caller KEY --expected V --if-revision R --entry E --ttl SECONDS
Serve exactly one confirmed signed handover edit on 127.0.0.1 over GraphQL.
ACTION is assign, deliver, reject, retry, supersede, accept or reopen. ROOT is
an absolute private work board directory and TOPIC is topic:SLUG. ID is the
task. KEY is the 64 hex digit public key of the signer. V is the expected
board version and R the expected task revision, both positive decimals. E is
the 64 hex digit history entry ID of the exact offline request and detached
signature, the SHA-256 over the canonical request and the signature. SECONDS is
1 through 60 and counts from startup. The launch is the grant. Nothing signs
for you. stdin carries exactly 64 lowercase hex characters and one LF, then
EOF. The request sends it as "Authorization: Bearer <secret>". On success
stdout receives one line, http://127.0.0.1:PORT/graphql. Exactly one request
is served, the server stops after the grant expires or 60 seconds (hard alarm
at 61), and the response is at most 64 KiB.
Mutation: mutation Work($operation:String!,$expected:String!,$revision:String!,
$request:String!,$signature:String!){workHandover(operation:$operation,
expected:$expected,revision:$revision,request:$request,signature:$signature)
{storeVersion revision generation attempt phase entry}}
The document must be exactly that text without line breaks. The five
variables are strings. operation, expected and revision must equal the launch
values. request and signature are the lowercase hex of the canonical signed
request and its detached signature, as for noko work ACTION --request
--signature. They must decode to the launch action, topic, task, caller, V and
R and to the launch entry. The result is six strings in that order and matches
the fence of the CLI JSON, with storeVersion V + 1 and revision R + 1. Queries
are never served. A refused, stale, busy, unconfirmed or expired edit answers
with a fixed RESOLVER or request error and no data. After a lost reply or an
unconfirmed result, inspect with noko work handover-show before granting
again. Legacy request, answer, takeover, lease, cancellation and export
scopes are not available.
`

Work_Control_Options :: struct {
	root:          string, // borrowed from argv
	topic:         wb.Topic_ID,
	sc:            workcli.Signed_Scope,
	operation:     string, // borrowed from argv
	expected_text: string,
	revision_text: string,
	ttl_ns:        u64,
}

// The order is fixed. The nth token must equal this literal for the flags.
@(rodata)
WORK_CONTROL_FLAGS := [?]struct {
	at:   int,
	flag: string,
} {
	{0, "--store"}, {2, "--topic"}, {4, "--write-once"}, {5, "--profile"}, {7, "--target"}, {9, "--operation"},
	{11, "--write"}, {12, "--task"}, {14, "--caller"}, {16, "--expected"}, {18, "--if-revision"}, {20, "--entry"}, {22, "--ttl"},
}

// Canonical positive decimal with room for one increment.
@(private = "file")
work_control_counter :: proc(text: string) -> (v: u64, ok: bool) {
	v, ok = workcli.parse_u64(text)
	return v, ok && v != 0 && v != max(u64)
}

// Strict lowercase hex of exactly 32 bytes.
@(private = "file")
work_control_key :: proc(text: string) -> (key: [32]u8, ok: bool) {
	if len(text) != 64 { return {}, false }
	good := workcli.hex_decode(text, key[:])
	return key, good
}

// Match the borrowed tail literally. help is true only for the standalone
// `--write-once --help`.
work_control_parse :: proc(tail: []string) -> (opts: Work_Control_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--write-once" && tail[1] == "--help" { return {}, true, true }
	if len(tail) != 24 { return {}, false, false }
	for f in WORK_CONTROL_FLAGS {
		if tail[f.at] != f.flag { return {}, false, false }
	}
	if tail[6] != "local" || tail[8] != "local" { return {}, false, false }
	topic, topic_ok := wb.topic_make(tail[3])
	if !topic_ok || !workcli.path_ok(tail[1]) { return {}, false, false }
	op, op_ok := wp.op_parse_id(tail[10])
	if !op_ok || wp.operation_action(op) == .None { return {}, false, false }
	// op_parse_id matches the prefix and the action name exactly, so the
	// qualified ID is canonical and no other spelling gets this far.
	task, task_ok := work_control_counter(tail[13])
	version, version_ok := work_control_counter(tail[17])
	revision, revision_ok := work_control_counter(tail[19])
	if !task_ok || !version_ok || !revision_ok { return {}, false, false }
	caller, caller_ok := work_control_key(tail[15])
	entry, entry_ok := work_control_key(tail[21])
	if !caller_ok || !entry_ok || entry == (wb.Digest{}) { return {}, false, false }
	ttl, ttl_ok := workcli.parse_u64(tail[23])
	if !ttl_ok || ttl < 1 || ttl > 60 { return {}, false, false }
	sc := workcli.Signed_Scope {
		op       = op,
		topic    = topic,
		task     = wb.Task_ID(task),
		caller   = caller,
		version  = version,
		revision = revision,
		entry    = entry,
	}
	return Work_Control_Options {
			root = tail[1], topic = topic, sc = sc, operation = tail[10],
			expected_text = tail[17], revision_text = tail[19], ttl_ns = ttl * 1_000_000_000,
		}, false, true
}

Work_Control_Serve :: struct {
	server:     Work_Control_Server,
	using shot: Oneshot,
}

// Identify only a request carrying the launch bearer for this authority.
work_control_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Work_Control_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = work_control_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
work_control_serve_close :: proc(serve: ^Work_Control_Serve) {
	// Expiry, stop or release retires the write authority first.
	_ = wcn.wc_retire(&serve.server.grant)
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
work_control_mount_proc :: proc(ctx: rawptr) -> bool {
	return work_control_server_mount_ok(cast(^Work_Control_Server)ctx)
}

// Entry for argv after `work serve` when it holds a --write-once token.
work_control_main :: proc(tail: []string) -> int {
	for arg in tail {
		if arg == "--turn-proposal" {return turn_control_main(tail)}
	}
	opts, help, ok := work_control_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, WORK_CONTROL_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, WORK_CONTROL_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := work_control_serve_run(opts, start)
	// Every resource is released by now. Restore the signals and report the stop.
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
work_control_serve_run :: proc(opts: Work_Control_Options, start: time.Tick) -> int {
	serve: Work_Control_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	origin := start
	if !work_control_server_init(
		&serve.server, opts.root, opts.sc, opts.operation, opts.expected_text, opts.revision_text, opts.ttl_ns,
		work_control_run_native, nil, work_control_clock_native, rawptr(&origin),
	) {
		return catalog_serve_fail("operands", 1)
	}
	defer work_control_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = work_control_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, work_control_mount_proc, rawptr(&serve.server),
		work_control_server_execute_proc, rawptr(&serve.server), work_control_serve_identify, rawptr(&serve),
		work_control_limits(), start,
	)
}

TURN_CONTROL_USAGE :: "usage: noko work serve --store ROOT --topic TOPIC --write-once --turn-proposal --profile local --target local --operation noko.turn.confirm|noko.turn.dismiss --write --task ID --caller KEY --expected V --if-revision R --entry E --ttl SECONDS --proposal P --review R\n"

TURN_CONTROL_HELP :: TURN_CONTROL_USAGE +
	"Serve one signed turn proposal decision over loopback. Read the 64 lowercase hex bearer and LF on stdin.\n" +
	"The owner signs request bytes containing eight-byte big-endian string lengths and bytes for domain noko.turn.service.v1,\n" +
	"store, topic, profile, target, operation, proposal, review and raw owner key, then big-endian u64 task, V, R and TTL.\n" +
	"Use lowercase hex for request and signature. Entry is SHA-256 of the raw request followed by the signature.\n" +
	TURN_CONTROL_DOCUMENT + "\n"

turn_control_main :: proc(tail: []string) -> int {
	if len(tail) == 3 && tail[0] == "--write-once" && tail[1] == "--turn-proposal" && tail[2] == "--help" {
		return 0 if out_line(TURN_CONTROL_HELP) else 1
	}
	options, valid := turn_control_parse(tail)
	if !valid {return usage_failure(TURN_CONTROL_USAGE)}
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() {return catalog_serve_fail("signal",1)}
	catalog_serve_arm_backstop()
	code := turn_control_run(options,start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 {return 128 + int(sig)}
	return code
}

Turn_Control_Options :: struct {
	scope: Turn_Scope,
	operation: string,
	owner: wb.Key,
	entry: wcn.Digest,
	ttl: u64,
}

turn_control_parse :: proc(args: []string) -> (Turn_Control_Options, bool) {
	if len(args) != 29 || args[5] != "--turn-proposal" || args[25] != "--proposal" || args[27] != "--review" {return {}, false}
	for f in WORK_CONTROL_FLAGS {
		at := f.at + 1 if f.at > 4 else f.at
		if args[at] != f.flag {return {}, false}
	}
	if !workcli.path_ok(args[1]) {return {}, false}
	operation := args[11]
	verb := "confirm" if operation == TURN_OPERATIONS[.Confirm] else "dismiss"
	local := [?]string{verb,args[0],args[1],args[2],args[3],args[6],args[7],args[8],args[9],args[10],args[11],
	                   args[12],args[13],args[14],args[17],args[18],args[19],args[20],args[25],args[26],args[27],args[28]}
	scope, _, valid := turn_parse(local[:])
	owner, owner_ok := work_control_key(args[16])
	entry, entry_ok := work_control_key(args[22])
	ttl, ttl_ok := turn.positive(args[24])
	if !valid || !owner_ok || !entry_ok || owner == {} || entry == {} || !ttl_ok || ttl > 60 {return {}, false}
	return {scope,operation,owner,entry,u64(ttl)},true
}

turn_control_run :: proc(options: Turn_Control_Options,start: time.Tick) -> int {
	server: Turn_Control_Server
	server.options, server.start = options,start
	wire, encoded := turn_control_wire(&server)
	if !encoded {return catalog_serve_fail("operands",1)}
	server.wire_len = len(wire)
	grant, ok := wcn.proposal_grant(turn_control_choice(options.scope.verb),wcn.Digest(wb.sha256(wire)),
	                               options.entry,options.ttl * 1_000_000_000)
	if !ok {return catalog_serve_fail("operands",1)}
	server.grant = grant
	rs.rs_init(&server.session)
	shot := Oneshot{session = &server.session,principal = &server.principal}
	defer {
		server.grant.retired = true
		oneshot_close(&shot,&server.session)
	}
	return oneshot_run(&shot,&server.session,turn_control_mount,&server,turn_control_execute,&server,
		oneshot_identify,&shot,work_control_limits(),start)
}
