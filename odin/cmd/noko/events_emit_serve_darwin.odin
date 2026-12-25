#+build darwin
package main

// Host of `noko events emit` and `noko events serve`. Decisions live in
// odin/eventsserve. This file owns private file access, the receipt log lock,
// and the loopback listener. Dispatch is in events_dispatch_darwin.odin. Agent
// steps run only under a launch grant given in argv, each workflow in its own
// child process (events_agents_darwin.odin).
//
// Exit 0 for success and clean stop, 2 for usage before any storage or socket
// access, 1 for refusal or failure and 130 for an emit that was stopped.
// Failures leave stdout empty, except that an emit stopped by busy agent slots
// or by a stop request prints the receipts it settled.

import "core:c"
import "core:crypto"
import "core:mem"
import "core:mem/virtual"
import "core:net"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import eventvalidationcli "../../eventvalidationcli"
import sch "../../eventschedules"
import esf "../../eventschedulefile"
import evs "../../eventsserve"
import hookintake "../../hookintake"
import oc "../../occurrence"
import pdfcli "../../pdfcli"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
EES_USAGE_GRANT :: "  [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]\n" +
	"    [--max-agent-sandbox read-only|workspace-write|danger-full-access]\n" +
	"    [--max-steps N] [--deadline-ms N]]\n" +
	"Event text reaches the agent. With danger-full-access, anyone who can post an event can direct\n" +
	"an agent that runs commands as you.\n"
@(private = "file")
EES_USAGE_EMIT :: "Usage: noko events emit <source_id> --event-file PATH [--file PATH] [--mock-scenario PATH]\n" +
	"  [--scope project|user|all|auto] [--output json|jsonl|text|table] [--dry-run|--read-only]\n" + EES_USAGE_GRANT
@(private = "file")
EES_USAGE_SERVE :: "Usage: noko events serve [--limit N] [--dry-run|--read-only] [--mock-scenario PATH]\n" +
	"  [--scope project|user|all|auto] [--runtime-environment-channel stdin]\n" +
	"  [--routine-store ROOT]\n" + EES_USAGE_GRANT +
	"Cron sources fire while the server runs. With --routine-store the active routines of ROOT fire too.\n"

@(private = "file")
EES_MAX_CONFIG :: 1 << 20
@(private = "file")
EES_EXCHANGE_MS :: 5000
@(private = "file")
EES_DRAIN_BYTES :: 2 * 1024 * 1024
@(private = "file")
EES_POLL_MS :: 50
@(private = "file")
EES_KIND_NAMES := [sch.Kind]string {
	.Cron            = "cron",
	.Webhook         = "webhook",
	.Webhooky        = "webhooky",
	.Discord         = "discord-gateway",
	.File_Change     = "file-change",
	.Slack           = "slack-gateway",
	.Telegram        = "telegram-gateway",
	.Matrix          = "matrix",
	.S3_Repository   = "s3-repository",
	.Sequential_List = "sequential-list",
	.Chat_Sdk        = "chat-sdk",
	.Custom          = "custom",
}

Ees_Source :: struct {
	id, kind: string,
	schedule: oc.Schedule, // cron only, as are the next two
	overlap:  sch.Overlap,
	fires:    bool, // cron and not paused
}

Ees_Rule :: struct {
	id, source, workflow: string,
	template:             int, // node of the rule input_template, unused for a routine
	routine:              bool, // the payload members are offered as inputs
	authority:            [16]u8, // routine only: the approved snapshot
	sequence:             i64,
}

// Everything is allocated from one arena that outlives the command.
Ees_Config :: struct {
	root:      string,
	directory: string, // the personal configuration directory
	root_fd:   i32,
	doc:       evs.Doc,
	sources:   [dynamic]Ees_Source,
	rules:     [dynamic]Ees_Rule,
}

Ees_Run :: struct {
	config: ^Ees_Config,
	opts:   evs.Options,
	mock:   bool,
	mode:   evs.Mode,
	agents: Ees_Agents,
	// Only tests set these: the dispatch of a rule without a catalog.
	// lifetime: stand_in_user is owned by the test and outlives the run.
	stand_in:      proc(user: rawptr, rule: Ees_Rule) -> Ees_Dispatch,
	stand_in_user: rawptr,
}

ees_write :: proc(stream: pdfcli.Stream, text: string) -> bool {
	return pdfcli.write_all(stream, text)
}

@(private = "file")
ees_fail :: proc(verb: evs.Verb, reason: string, code := 1) -> int {
	_ = ees_write(.Err, "noko: error: events ")
	_ = ees_write(.Err, evs.VERB_NAMES[verb])
	_ = ees_write(.Err, ": ")
	_ = ees_write(.Err, reason)
	_ = ees_write(.Err, "\n")
	return code
}

ees_join :: proc(parts: []string, allocator: mem.Allocator) -> string {
	text, err := strings.concatenate(parts, allocator)
	return "" if err != nil else text
}

ees_env :: proc(key: string) -> string {
	value, _ := os.lookup_env_alloc(key, context.temp_allocator)
	return value
}

// Absolute, without parent components or NUL bytes.
ees_absolute :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) > 1024 || path[0] != '/' || strings.index_byte(path, 0) >= 0 {
		return false
	}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." {
			return false
		}
	}
	return true
}

Ees_Found :: enum u8 {
	Ok,
	Absent,
	Unsafe,
}

ees_meta :: proc(st: posix.stat_t) -> sch.File_Meta {
	return sch.File_Meta {
		is_dir = posix.S_ISDIR(st.st_mode),
		is_regular = posix.S_ISREG(st.st_mode),
		owner = u32(st.st_uid),
		caller = u32(posix.geteuid()),
		mode = u32(transmute(u16)st.st_mode) & 0o7777,
		links = u64(st.st_nlink),
	}
}

// Walks without following links. Every component belongs to the caller or to
// root and is not writable by others. The caller closes the descriptor.
ees_open_directory :: proc(path: string) -> (i32, Ees_Found) {
	if !ees_absolute(path) {
		return -1, .Unsafe
	}
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if current < 0 {
		return -1, .Unsafe
	}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {
			continue
		}
		if len(part) > 255 {
			_ = posix.close(posix.FD(current))
			return -1, .Unsafe
		}
		name: [256]u8
		copy(name[:], part)
		following := i32(posix.openat(posix.FD(current), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		why := posix.errno()
		_ = posix.close(posix.FD(current))
		if following < 0 {
			return -1, .Absent if why == .ENOENT else .Unsafe
		}
		current = following
		st: posix.stat_t
		mode_ok := posix.fstat(posix.FD(current), &st) == .OK && posix.S_ISDIR(st.st_mode) &&
			(st.st_uid == posix.geteuid() || st.st_uid == 0) && transmute(u16)st.st_mode & 0o022 == 0
		if !mode_ok {
			_ = posix.close(posix.FD(current))
			return -1, .Unsafe
		}
	}
	return current, .Ok
}

// Reads one whole regular file of at most limit bytes and closes fd.
ees_read_fd :: proc(fd: i32, limit: int, private_only: bool, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	if fd < 0 {
		return nil, false
	}
	defer _ = posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISREG(st.st_mode) {
		return nil, false
	}
	if private_only && !sch.file_admitted(ees_meta(st)) {
		return nil, false
	}
	size := i64(st.st_size)
	if size < 0 || size > i64(limit) {
		return nil, false
	}
	// One spare byte detects growth.
	buf, err := make([]u8, int(size) + 1, allocator)
	if err != nil {
		return nil, false
	}
	done := 0
	for done < len(buf) {
		remaining: int = len(buf) - done // positive by the loop condition
		n := posix.read(posix.FD(fd), raw_data(buf[done:]), c.size_t(remaining))
		if n < 0 {
			return nil, false
		}
		if n == 0 {
			break
		}
		done += int(n)
	}
	if done != int(size) {
		return nil, false
	}
	return buf[:done], true
}

// A path given on the command line.
@(private = "file")
ees_read_argument :: proc(path: string, private_only: bool, allocator: mem.Allocator) -> ([]u8, bool) {
	name := strings.clone_to_cstring(path, allocator)
	fd := i32(posix.open(name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}, {}))
	return ees_read_fd(fd, evs.MAX_ENVELOPE_BYTES, private_only, allocator)
}

// The same locator and config.toml rules as noko events validate.
@(private = "file")
ees_locate :: proc(config: ^Ees_Config, allocator: mem.Allocator) -> bool {
	home := ees_env("HOME")
	xdg := ees_env("XDG_CONFIG_HOME")
	if xdg != "" {
		if !ees_absolute(xdg) {
			return false
		}
		config.directory = ees_join({xdg, "/noko"}, allocator)
	} else {
		if !ees_absolute(home) {
			return false
		}
		config.directory = ees_join({home, "/.config/noko"}, allocator)
	}
	configured := ""
	fd, found := ees_open_directory(config.directory)
	#partial switch found {
	case .Ok:
		defer _ = posix.close(posix.FD(fd))
		file := i32(posix.openat(posix.FD(fd), "config.toml", {.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}, {}))
		why := posix.errno()
		if file >= 0 {
			data := ees_read_fd(file, EES_MAX_CONFIG, true, allocator) or_return
			configured = eventvalidationcli.parse_config(string(data), allocator) or_return
		} else if why != .ENOENT {
			return false
		}
	case .Unsafe:
		return false
	}
	if configured != "" {
		config.root = configured
		return true
	}
	if !ees_absolute(home) {
		return false
	}
	config.root = ees_join({home, "/.noko/nokoapp/events"}, allocator)
	return true
}

@(private = "file")
Ees_Visit :: struct {
	config:      ^Ees_Config,
	allocator:   mem.Allocator,
	diagnostics: int, // also counts a copy that failed
	sources:     int, // decoded counts
	rules:       int,
}

@(private = "file")
ees_count_diagnostic :: proc(_: sch.Diagnostic, user: rawptr) -> bool {
	(^Ees_Visit)(user).diagnostics += 1
	return true
}

@(private = "file")
ees_collect :: proc(decoded: ^sch.Config, user: rawptr) {
	visit := (^Ees_Visit)(user)
	config := visit.config
	if !sch.each_diagnostic(decoded, config.root, ees_count_diagnostic, user) {
		visit.diagnostics += 1
	}
	if visit.diagnostics != 0 {
		return
	}
	a := visit.allocator
	visit.sources, visit.rules = len(decoded.sources), len(decoded.rules)
	// Rules are bound to their templates by position, so none may be missing.
	if reserve(&config.sources, visit.sources) != nil || reserve(&config.rules, visit.rules) != nil {
		visit.diagnostics += 1
		return
	}
	for source in decoded.sources {
		id, err := strings.clone(source.id, a)
		if err != nil {
			visit.diagnostics += 1
			return
		}
		entry := Ees_Source{id = id, kind = EES_KIND_NAMES[source.kind]}
		if source.kind == .Cron {
			parsed: bool
			entry.schedule, parsed = sch.parse(source.schedule)
			entry.overlap, entry.fires = source.overlap, !source.paused
			if !parsed {
				visit.diagnostics += 1
			}
		}
		append(&config.sources, entry)
	}
	for rule in decoded.rules {
		id, id_err := strings.clone(rule.id, a)
		source, source_err := strings.clone(rule.source, a)
		workflow, workflow_err := strings.clone(rule.workflow, a)
		if id_err != nil || source_err != nil || workflow_err != nil {
			visit.diagnostics += 1
			return
		}
		append(&config.rules, Ees_Rule{id = id, source = source, workflow = workflow})
	}
}

// Loads and validates events.json. The reason is static and empty on success.
@(private = "file")
ees_load :: proc(config: ^Ees_Config, allocator: mem.Allocator) -> string {
	config.root_fd = -1
	if !ees_locate(config, allocator) {
		return "configuration refused"
	}
	fd, found := ees_open_directory(config.root)
	if found != .Ok {
		return "cannot read event configuration"
	}
	config.root_fd = fd
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !sch.root_admitted(ees_meta(st)) {
		return "cannot read event configuration"
	}
	file := i32(posix.openat(posix.FD(fd), "events.json", {.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}, {}))
	data, read := ees_read_fd(file, EES_MAX_CONFIG, true, allocator)
	if !read {
		return "cannot read event configuration"
	}
	return ees_load_events(config, data, allocator)
}

// Decodes the bytes of events.json into config, whose root is set. All of them
// or none: a failed load is discarded with its arena. The reason is static and
// empty on success.
ees_load_events :: proc(config: ^Ees_Config, data: []u8, allocator: mem.Allocator) -> string {
	owned, owned_err := make([]u8, len(data), context.allocator)
	if owned_err != nil {
		return "invalid event configuration"
	}
	copy(owned, data)
	config.sources = make([dynamic]Ees_Source, allocator)
	config.rules = make([dynamic]Ees_Rule, allocator)
	visit := Ees_Visit{config = config, allocator = allocator}
	// Ownership of owned passes to the call.
	if esf.visit_bytes(owned, ees_collect, &visit) != .Ok || visit.diagnostics != 0 {
		return "invalid event configuration"
	}
	// The decoder flattens templates, so the objects are read again.
	doc, parsed := evs.parse(data, allocator, evs.MAX_CONFIG_DEPTH)
	if !parsed {
		return "invalid event configuration"
	}
	config.doc = doc
	rules, has_rules := evs.member_of_kind(&config.doc, 0, "rules", .Array)
	if !has_rules || len(config.sources) != visit.sources || len(config.rules) != visit.rules ||
	   config.doc.nodes[rules].count != len(config.rules) {
		return "invalid event configuration"
	}
	for &rule, i in config.rules {
		node, has_node := evs.element(&config.doc, rules, i)
		if !has_node {
			return "invalid event configuration"
		}
		// The template belongs to the rule of the same identity.
		id, has_id := evs.member_of_kind(&config.doc, node, "id", .String)
		template, has_template := evs.member(&config.doc, node, "input_template")
		if !has_template || !has_id || config.doc.nodes[id].text != rule.id {
			return "invalid event configuration"
		}
		rule.template = template
	}
	return ""
}

@(private = "file")
ees_close :: proc(config: ^Ees_Config) {
	if config.root_fd >= 0 {
		_ = posix.close(posix.FD(config.root_fd))
		config.root_fd = -1
	}
}

@(private = "file")
ees_mock_valid :: proc(path: string, allocator: mem.Allocator) -> bool {
	data := ees_read_argument(path, true, allocator) or_return
	doc := evs.parse(data, allocator) or_return
	return evs.scenario_valid(&doc)
}

@(private = "file")
ees_fallback_id :: proc(allocator: mem.Allocator) -> (id: string, seconds: i64, ok: bool) {
	nanos := time.to_unix_nanoseconds(time.now())
	out := evs.writer(allocator)
	evs.put(&out, evs.RECEIPT_PREFIX)
	evs.put_integer(&out, i64(posix.getpid()))
	evs.put(&out, "-")
	evs.put_integer(&out, nanos)
	return string(out.bytes[:]), nanos / 1_000_000_000, !out.failed
}

@(private = "file")
ees_emit :: proc(opts: evs.Options, allocator: mem.Allocator) -> int {
	config: Ees_Config
	defer ees_close(&config)
	if reason := ees_load(&config, allocator); reason != "" {
		return ees_fail(.Emit, reason)
	}
	known := false
	for source in config.sources {
		known ||= source.id == opts.source
	}
	if !known {
		return ees_fail(.Emit, "source not found")
	}
	path := opts.event_file if opts.event_file != "" else opts.file
	if path == "" {
		return ees_fail(.Emit, "--event-file is required")
	}
	if opts.mock_scenario != "" && !ees_mock_valid(opts.mock_scenario, allocator) {
		return ees_fail(.Emit, "invalid mock scenario")
	}
	data, read := ees_read_argument(path, false, allocator)
	if !read {
		return ees_fail(.Emit, "cannot read event file")
	}
	events, parsed := evs.parse(data, allocator)
	if !parsed {
		return ees_fail(.Emit, "invalid event payload")
	}
	fallback, now, named := ees_fallback_id(allocator)
	envelope := evs.envelope_for_emit(&events, opts.source, fallback, now)
	rendered := evs.writer(allocator)
	evs.render_envelope(&events, envelope, &rendered)
	if !named || rendered.failed {
		return ees_fail(.Emit, "out of memory")
	}
	if admit := evs.admit_envelope(envelope, opts.source, len(rendered.bytes)); admit != .Ok {
		return ees_fail(.Emit, evs.ADMIT_MESSAGES[admit])
	}
	run := Ees_Run{config = &config, opts = opts, mock = opts.mock_scenario != "", mode = .Emit}
	if reason, exit := ees_agents_prepare(&run.agents, opts, allocator); exit != 0 {
		return ees_fail(.Emit, reason, exit) if reason != "" else exit
	}
	if run.agents.granted {
		posix.signal(.SIGINT, ees_on_signal)
		posix.signal(.SIGTERM, ees_on_signal)
	}
	// Every path from here waits for the runs that were started.
	defer ees_agents_finish(&run.agents, false)
	items, _, done := ees_process(&run, config.rules[:], &events, envelope, string(rendered.bytes[:]), allocator)
	if done == .Log_Failed {
		return ees_fail(.Emit, "receipt log unavailable")
	}
	out := evs.writer(allocator)
	lines := opts.output == "jsonl"
	ees_render_items(&out, items[:], lines)
	if !lines {
		evs.put(&out, "\n")
	}
	if out.failed || (len(out.bytes) > 0 && !ees_write(.Out, string(out.bytes[:]))) {
		return ees_fail(.Emit, "writing the result failed")
	}
	if done == .Busy {
		ees_agents_finish(&run.agents, false)
		return ees_fail(.Emit, "all agent runs are in use; run the same command again to start the rest")
	}
	if done == .Stopped {
		ees_agents_finish(&run.agents, false)
		return ees_fail(.Emit, "stopped; run the same command again to start the rest", 130)
	}
	// A stop during the wait cancels the runs, so this is not a success.
	ees_agents_finish(&run.agents, false)
	return 130 if hookintake.stop_requested() else 0
}

// ---------------------------------------------------------------------------
// Serve
// ---------------------------------------------------------------------------

@(private = "file")
Ees_Reply :: struct {
	status: int,
	body:   string,
	allow:  string,
}

@(private = "file")
ees_error_reply :: proc(status: int, error: string, allocator: mem.Allocator, allow := "") -> Ees_Reply {
	return {status = status, body = ees_join({`{"error":"`, error, `"}`}, allocator), allow = allow}
}

@(private = "file")
ees_intake :: proc(server: ^Ees_Server, body: []u8, allocator: mem.Allocator) -> Ees_Reply {
	events, parsed := evs.parse(body, allocator)
	if !parsed {
		return ees_error_reply(400, "bad_request", allocator)
	}
	fallback, now, named := ees_fallback_id(allocator)
	if !named {
		return ees_error_reply(500, "internal", allocator)
	}
	envelope, shaped := evs.envelope_for_intake(&events, fallback, now)
	if !shaped {
		return ees_error_reply(400, "invalid_envelope", allocator)
	}
	known := false
	for source in server.run.config.sources {
		known ||= source.id == envelope.source_id
	}
	if !known {
		return ees_error_reply(400, "unknown_source", allocator)
	}
	rendered := evs.writer(allocator)
	evs.render_envelope(&events, envelope, &rendered)
	if rendered.failed {
		return ees_error_reply(500, "internal", allocator)
	}
	#partial switch evs.admit_envelope(envelope, envelope.source_id, len(rendered.bytes)) {
	case .Too_Large:
		return ees_error_reply(413, "payload_too_large", allocator)
	case .Empty_Event_Id, .Source_Mismatch:
		return ees_error_reply(400, "invalid_envelope", allocator)
	}
	if server.tracker.stopped || hookintake.stop_requested() {
		return ees_error_reply(503, "stopped", allocator)
	}
	items, suppressed, done := ees_process(&server.run, server.run.config.rules[:], &events, envelope, string(rendered.bytes[:]), allocator)
	if done == .Log_Failed {
		return ees_error_reply(500, "receipt_log_unavailable", allocator)
	}
	// Does not count against --limit; the sender repeats the event.
	if done == .Stopped {
		return ees_error_reply(503, "stopped", allocator)
	}
	out := evs.writer(allocator)
	// The sender repeats the same event, and the settled rules answer as
	// duplicates. The event does not count against --limit.
	if done == .Busy || done == .Contended {
		evs.put(&out, `{"error":"busy","receipts":`)
		ees_render_items(&out, items[:], false)
		evs.put(&out, "}")
		if out.failed {
			return ees_error_reply(500, "internal", allocator)
		}
		return {status = 503, body = string(out.bytes[:])}
	}
	_ = evs.limit_step(&server.tracker)
	evs.put(&out, `{"receipts":`)
	ees_render_items(&out, items[:], false)
	evs.put(&out, `,"remaining":`)
	if server.tracker.enabled {
		evs.put_integer(&out, i64(server.tracker.remaining))
	} else {
		evs.put(&out, "null")
	}
	evs.put(&out, `,"suppressed":`)
	evs.put(&out, "true}" if suppressed else "false}")
	// The receipts are written, so a repeated event answers as a duplicate.
	if out.failed {
		return ees_error_reply(500, "internal", allocator)
	}
	return {status = 200, body = string(out.bytes[:])}
}

@(private = "file")
ees_graphql :: proc(server: ^Ees_Server, body: []u8, allocator: mem.Allocator) -> Ees_Reply {
	limits := gql.default_limits()
	limits.body_bytes = evs.MAX_GRAPHQL_BYTES
	mounted, err := gql.mount(server.schema.schema, ees_authorize, rawptr(server), limits)
	if err != .None {
		return ees_error_reply(500, "internal", allocator)
	}
	response, exec_error := gql.execute_single_json(&mounted, rawptr(&server.principal), body, limits, allocator)
	if exec_error != .None {
		return ees_error_reply(500, "internal", allocator)
	}
	status := 200
	#partial switch response.code {
	case .Bad_Request:
		if response.outcome == .Rejected {
			status = 400
		}
	case .Resource_Limit:
		if response.limit == .Body_Bytes {
			status = 413
		}
	case .Internal:
		if response.outcome != .Partial {
			status = 500
		}
	}
	// The body belongs to the request arena.
	return {status = status, body = string(response.body)}
}

@(private = "file")
ees_socket_fd :: proc(sock: net.TCP_Socket) -> posix.FD {
	return posix.FD(c.int(sock))
}

// Waits for the socket until the deadline or a stop request.
@(private = "file")
ees_wait_socket :: proc(sock: net.TCP_Socket, want_out: bool, start: time.Tick) -> bool {
	for !hookintake.stop_requested() {
		if time.duration_milliseconds(time.tick_since(start)) >= EES_EXCHANGE_MS {
			return false
		}
		pfd := [1]posix.pollfd{{fd = ees_socket_fd(sock)}}
		if want_out {
			pfd[0].events = {.OUT}
		} else {
			pfd[0].events = {.IN}
		}
		r := posix.poll(raw_data(pfd[:]), 1, EES_POLL_MS)
		if r < 0 && posix.errno() != .EINTR {
			return false
		}
		if r > 0 {
			return true
		}
	}
	return false
}

@(private = "file")
ees_reason :: proc(status: int) -> string {
	switch status {
	case 200:
		return "OK"
	case 400:
		return "Bad Request"
	case 401:
		return "Unauthorized"
	case 403:
		return "Forbidden"
	case 404:
		return "Not Found"
	case 405:
		return "Method Not Allowed"
	case 413:
		return "Payload Too Large"
	case 415:
		return "Unsupported Media Type"
	case 503:
		return "Service Unavailable"
	}
	return "Internal Server Error"
}

// Sends nothing once a stop is requested, so the sender sees a closed
// connection and repeats the event.
@(private = "file")
ees_send :: proc(sock: net.TCP_Socket, reply: Ees_Reply, allocator: mem.Allocator) {
	out := evs.writer(allocator)
	evs.put(&out, "HTTP/1.1 ")
	evs.put_integer(&out, i64(reply.status))
	evs.put(&out, " ")
	evs.put(&out, ees_reason(reply.status))
	evs.put(&out, "\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: ")
	evs.put_integer(&out, i64(len(reply.body)))
	if reply.allow != "" {
		evs.put(&out, "\r\nAllow: ")
		evs.put(&out, reply.allow)
	}
	evs.put(&out, "\r\n\r\n")
	evs.put(&out, reply.body)
	// A truncated reply is not sent. The sender sees a closed connection.
	if out.failed {
		return
	}
	start := time.tick_now()
	sent := 0
	for sent < len(out.bytes) {
		if !ees_wait_socket(sock, true, start) {
			return
		}
		n, err := net.send_tcp(sock, out.bytes[sent:])
		if err != nil || n <= 0 {
			return
		}
		sent += n
	}
	_ = net.shutdown(sock, .Send)
}

// Discards unread bytes so that closing does not reset the reply.
@(private = "file")
ees_drain :: proc(sock: net.TCP_Socket) {
	buf: [4096]u8
	start := time.tick_now()
	total := 0
	for total < EES_DRAIN_BYTES && ees_wait_socket(sock, false, start) {
		n, err := net.recv_tcp(sock, buf[:])
		if err != nil || n <= 0 {
			return
		}
		total += n
	}
}

// One request per connection. Nothing after the declared body is processed.
@(private = "file")
ees_exchange :: proc(server: ^Ees_Server, sock: net.TCP_Socket, authority, token: string, allocator: mem.Allocator) {
	buf: [evs.MAX_HEAD_BYTES + 4]u8
	filled, end := 0, -1
	start := time.tick_now()
	for end < 0 {
		if filled == len(buf) {
			ees_send(sock, ees_error_reply(400, "bad_request", allocator), allocator)
			ees_drain(sock)
			return
		}
		if !ees_wait_socket(sock, false, start) {
			return
		}
		n, err := net.recv_tcp(sock, buf[filled:])
		if err != nil || n <= 0 {
			return
		}
		filled += n
		end = strings.index(string(buf[:filled]), "\r\n\r\n")
	}
	head, parsed := evs.parse_head(string(buf[:end]))
	if !parsed {
		ees_send(sock, ees_error_reply(400, "bad_request", allocator), allocator)
		ees_drain(sock)
		return
	}
	admission := evs.admit_request(head, authority, token)
	if admission.status != 0 {
		ees_send(sock, ees_error_reply(admission.status, admission.error, allocator, admission.allow), allocator)
		ees_drain(sock)
		return
	}
	if admission.route == .Health {
		ees_send(sock, {status = 200, body = `{"ok":true}`}, allocator)
		return
	}
	body, body_error := make([]u8, head.content_length, allocator)
	if body_error != nil {
		ees_send(sock, ees_error_reply(500, "internal", allocator), allocator)
		return
	}
	got := copy(body, buf[end + 4:filled])
	for got < len(body) {
		if !ees_wait_socket(sock, false, start) {
			return
		}
		n, err := net.recv_tcp(sock, body[got:])
		if err != nil || n <= 0 {
			ees_send(sock, ees_error_reply(400, "bad_request", allocator), allocator)
			return
		}
		got += n
	}
	reply: Ees_Reply
	if admission.route == .Emit {
		reply = ees_intake(server, body, allocator)
	} else {
		reply = ees_graphql(server, body, allocator)
	}
	ees_send(sock, reply, allocator)
}

@(private = "file")
Ees_Stdin :: struct {
	active:     bool,
	generation: u64,
	filled:     int,
	line:       []u8, // MAX_ENV_FRAME_BYTES + 1
}

// false means an invalid frame. End of input only stops the polling.
@(private = "file")
ees_read_stdin :: proc(input: ^Ees_Stdin, allocator: mem.Allocator) -> bool {
	remaining: int = len(input.line) - input.filled
	// A zero-length read would look like end of input.
	if remaining <= 0 {
		return false
	}
	n := posix.read(posix.FD(0), raw_data(input.line[input.filled:]), c.size_t(remaining))
	if n < 0 {
		return posix.errno() == .EINTR || posix.errno() == .EAGAIN
	}
	if n == 0 {
		input.active = false
		return input.filled == 0
	}
	input.filled += int(n)
	for {
		end := strings.index_byte(string(input.line[:input.filled]), '\n')
		if end < 0 {
			break
		}
		evs.apply_environment_frame(input.line[:end], &input.generation, allocator) or_return
		rest := input.filled - end - 1
		copy(input.line[:rest], input.line[end + 1:input.filled])
		input.filled = rest
	}
	return input.filled <= evs.MAX_ENV_FRAME_BYTES
}

@(private = "file")
ees_on_signal :: proc "c" (_: posix.Signal) {
	hookintake.stop_request()
}

@(private = "file")
ees_loop :: proc(server: ^Ees_Server, listener: ^hookintake.Listener, token: string, has_stdin: bool) -> bool {
	request: virtual.Arena
	if virtual.arena_init_growing(&request) != nil {
		return false
	}
	defer virtual.arena_destroy(&request)
	allocator := virtual.arena_allocator(&request)
	line := make([]u8, evs.MAX_ENV_FRAME_BYTES + 1, context.allocator)
	defer delete(line)
	input := Ees_Stdin{active = has_stdin, line = line}
	for !server.tracker.stopped && !hookintake.stop_requested() {
		ees_agents_reap(&server.run.agents)
		virtual.arena_free_all(&request)
		ees_schedules_pass(server, allocator)
		if server.tracker.stopped || hookintake.stop_requested() {
			break
		}
		// poll ignores a negative descriptor.
		standard_input := posix.FD(0) if input.active else posix.FD(-1)
		pfd := [2]posix.pollfd {
			{fd = ees_socket_fd(listener.sock), events = {.IN}},
			{fd = standard_input, events = {.IN}},
		}
		r := posix.poll(raw_data(pfd[:]), 2, EES_POLL_MS)
		if r < 0 {
			if posix.errno() != .EINTR {
				return false
			}
			continue
		}
		if r == 0 {
			continue
		}
		if input.active && pfd[1].revents != {} && !ees_read_stdin(&input, allocator) {
			return false
		}
		if pfd[0].revents == {} {
			continue
		}
		sock, source, accept_error := net.accept_tcp(listener.sock)
		if accept_error != nil {
			continue
		}
		address, is4 := source.address.(net.IP4_Address)
		if is4 && address == net.IP4_Loopback && net.set_blocking(sock, false) == nil {
			ees_exchange(server, sock, hookintake.listener_authority(listener), token, allocator)
		}
		net.close(sock)
	}
	return true
}

@(private = "file")
ees_serve :: proc(opts: evs.Options, allocator: mem.Allocator) -> int {
	config: Ees_Config
	if reason := ees_load(&config, allocator); reason != "" {
		ees_close(&config)
		return ees_fail(.Serve, reason)
	}
	return ees_serve_loaded(&config, opts, allocator)
}

// Serves a loaded configuration and closes its descriptor on every path.
ees_serve_loaded :: proc(config: ^Ees_Config, opts: evs.Options, allocator: mem.Allocator) -> int {
	defer ees_close(config)
	if opts.mock_scenario != "" && !ees_mock_valid(opts.mock_scenario, allocator) {
		return ees_fail(.Serve, "invalid mock scenario")
	}
	if opts.has_channel && opts.channel != evs.CHANNEL_STDIN {
		return ees_fail(.Serve, "invalid runtime environment channel")
	}

	// A read only listener keeps incidental state out of user directories.
	scratch: cstring
	if opts.read_only {
		base := ees_env("TMPDIR")
		if !ees_absolute(base) {
			base = "/tmp"
		}
		template := ees_join({base, "/noko-events-serve.XXXXXX\x00"}, allocator)
		if posix.mkdtemp(raw_data(template)) == nil {
			return ees_fail(.Serve, "cannot create the temporary store")
		}
		scratch = cstring(raw_data(template))
	}
	defer if scratch != nil {
		_ = posix.rmdir(scratch)
	}

	posix.signal(.SIGINT, ees_on_signal)
	posix.signal(.SIGTERM, ees_on_signal)

	raw: [32]u8
	hex: [64]u8
	defer mem.zero_explicit(&raw, size_of(raw))
	defer mem.zero_explicit(&hex, size_of(hex))
	crypto.rand_bytes(raw[:])
	digits := "0123456789abcdef"
	for b, i in raw {
		hex[2 * i] = digits[b >> 4]
		hex[2 * i + 1] = digits[b & 15]
	}
	token := string(hex[:])

	server, server_err := new(Ees_Server, allocator)
	if server_err != nil || server == nil {
		return ees_fail(.Serve, "out of memory")
	}
	server.run = {config = config, opts = opts, mock = opts.mock_scenario != "", mode = .Serve}
	// The grant is checked before anything is bound.
	if reason, exit := ees_agents_prepare(&server.run.agents, opts, allocator); exit != 0 {
		return ees_fail(.Serve, reason, exit) if reason != "" else exit
	}
	server.schedules.store_fd = -1
	defer ees_schedules_close(&server.schedules)
	if reason, exit := ees_schedules_open(server); exit != 0 {
		return ees_fail(.Serve, reason, exit) if reason != "" else exit
	}

	listener, listening := hookintake.listen(0)
	if !listening {
		return ees_fail(.Serve, "cannot bind the loopback listener")
	}
	listening_open := true
	defer if listening_open {
		hookintake.listener_close(&listener)
	}

	server.tracker = evs.limit_init(opts.limit)
	ees_schema_init(&server.schema)
	if _, err := gql.mount(server.schema.schema, ees_authorize, rawptr(server), gql.default_limits()); err != .None {
		return ees_fail(.Serve, "cannot mount the query schema")
	}

	ready := evs.writer(allocator)
	defer mem.zero_explicit(raw_data(ready.bytes), len(ready.bytes))
	evs.put(&ready, `{"ready":true,"host":"127.0.0.1","port":`)
	evs.put_integer(&ready, i64(listener.port))
	evs.put(&ready, `,"url":"http://`)
	evs.put(&ready, hookintake.listener_authority(&listener))
	evs.put(&ready, `","probe_token":"`)
	evs.put(&ready, token)
	evs.put(&ready, "\"}\n")
	if ready.failed || !ees_write(.Err, string(ready.bytes[:])) {
		return 1
	}

	loop_ok := ees_loop(server, &listener, token, opts.has_channel)
	// No new event is accepted while the runs end. Reaching --limit lets them
	// finish; a stop request or a failure cancels them.
	listening_open = false
	hookintake.listener_close(&listener)
	ees_agents_finish(&server.run.agents, hookintake.stop_requested() || !loop_ok)
	if !loop_ok {
		return ees_fail(.Serve, "invalid runtime environment frame or listener failure")
	}
	if !ees_write(.Out, "{\"stopped\":true}\n") {
		return ees_fail(.Serve, "writing the result failed")
	}
	return 0
}

// args is the whole tail after `events`. Returns the process exit status.
events_emit_serve_main :: proc(args: []string) -> int {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	if len(args) == 1 && args[0] == evs.CHILD_VERB {
		return events_agent_child_main()
	}
	opts, fault := evs.parse_args(args)
	if fault.reason != "" {
		_ = ees_write(.Err, "noko: error: events: ")
		_ = ees_write(.Err, fault.reason)
		if fault.name != "" {
			_ = ees_write(.Err, " --")
			_ = ees_write(.Err, fault.name[:min(len(fault.name), 128)])
		}
		_ = ees_write(.Err, "\n")
		return 2
	}
	if opts.help {
		usage := EES_USAGE_EMIT if opts.verb == .Emit else EES_USAGE_SERVE
		return 0 if ees_write(.Out, usage) else 1
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return ees_fail(opts.verb, "out of memory")
	}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	if opts.verb == .Emit {
		return ees_emit(opts, allocator)
	}
	return ees_serve(opts, allocator)
}
