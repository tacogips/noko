#+build darwin
package main

// Host of `noko events emit` and `noko events serve`. Decisions live in
// odin/eventsserve. This file owns private file access, the receipt log lock,
// the loopback listener and the local workflow dispatch through the existing
// catalog and flowplan interfaces. Agent steps are never admitted here, so no
// provider is started and Miko is not bypassed.
//
// Exit 0 for success and clean stop, 2 for usage before any storage or socket
// access and 1 for refusal or failure. Failures leave stdout empty.

import "core:c"
import "core:crypto"
import "core:mem"
import "core:mem/virtual"
import "core:net"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import catalog "../../catalog"
import ev "../../eventvalidation"
import eventvalidationcli "../../eventvalidationcli"
import sch "../../eventschedules"
import esf "../../eventschedulefile"
import evs "../../eventsserve"
import local "../../flowplan/local"
import fr "../../flowrun"
import hookintake "../../hookintake"
import pdfcli "../../pdfcli"
import ph "../../planhost"
import gql "../../../vendor/odin-graphql/graphql"

foreign import ees_system "system:System"
foreign ees_system {
	@(private = "file", link_name = "flock")
	ees_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private = "file")
EES_USAGE_EMIT :: "Usage: noko events emit <source_id> --event-file PATH [--file PATH] [--mock-scenario PATH]\n" +
	"  [--scope project|user|all|auto] [--output json|jsonl|text|table] [--dry-run|--read-only]\n"
@(private = "file")
EES_USAGE_SERVE :: "Usage: noko events serve [--limit N] [--dry-run|--read-only] [--mock-scenario PATH]\n" +
	"  [--scope project|user|all|auto] [--runtime-environment-channel stdin]\n"

@(private = "file")
EES_LOG_NAME :: "receipts.jsonl"
@(private = "file")
EES_MAX_LOG :: 64 * 1024 * 1024
@(private = "file")
EES_MAX_CONFIG :: 1 << 20
@(private = "file")
EES_EXCHANGE_MS :: 5000
@(private = "file")
EES_DRAIN_BYTES :: 2 * 1024 * 1024
@(private = "file")
EES_POLL_MS :: 50
// About six minutes, past the longest local run that may hold the lock.
@(private = "file")
EES_LOCK_TRIES :: 72000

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

@(private = "file")
Ees_Source :: struct {
	id, kind: string,
}

@(private = "file")
Ees_Rule :: struct {
	id, source, workflow: string,
	template:             int, // node of the rule input_template
}

// Everything is allocated from one arena that outlives the command.
@(private = "file")
Ees_Config :: struct {
	root:      string,
	directory: string, // the personal configuration directory
	root_fd:   i32,
	doc:       evs.Doc,
	sources:   [dynamic]Ees_Source,
	rules:     [dynamic]Ees_Rule,
}

@(private = "file")
Ees_Run :: struct {
	config: ^Ees_Config,
	opts:   evs.Options,
	mock:   bool,
	mode:   evs.Mode,
}

@(private = "file")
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

@(private = "file")
ees_join :: proc(parts: []string, allocator: mem.Allocator) -> string {
	text, err := strings.concatenate(parts, allocator)
	return "" if err != nil else text
}

@(private = "file")
ees_env :: proc(key: string) -> string {
	value, _ := os.lookup_env_alloc(key, context.temp_allocator)
	return value
}

// Absolute, without parent components or NUL bytes.
@(private = "file")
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

@(private = "file")
Ees_Found :: enum u8 {
	Ok,
	Absent,
	Unsafe,
}

@(private = "file")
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
@(private = "file")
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
@(private = "file")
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
	diagnostics: int,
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
	for source in decoded.sources {
		append(&config.sources, Ees_Source{strings.clone(source.id, a), EES_KIND_NAMES[source.kind]})
	}
	for rule in decoded.rules {
		append(&config.rules, Ees_Rule{
			id = strings.clone(rule.id, a),
			source = strings.clone(rule.source, a),
			workflow = strings.clone(rule.workflow, a),
		})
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
	owned := make([]u8, len(data), context.allocator)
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
	if !has_rules {
		return "invalid event configuration"
	}
	for &rule, i in config.rules {
		node, has_node := evs.element(&config.doc, rules, i)
		if !has_node {
			return "invalid event configuration"
		}
		template, has_template := evs.member(&config.doc, node, "input_template")
		if !has_template {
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

// ---------------------------------------------------------------------------
// Local dispatch
// ---------------------------------------------------------------------------

@(private = "file")
ees_identity :: proc(fd: i32) -> (device, inode: u64, ok: bool) {
	st: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK {
		return 0, 0, false
	}
	return u64(st.st_dev), u64(st.st_ino), true
}

// The requested scope against the catalog authority, as events validate does.
@(private = "file")
ees_scope_admitted :: proc(scope: evs.Scope, root: catalog.Verified_Root, directory: string) -> bool {
	wanted := ev.Scope.Auto
	switch scope {
	case .Auto:
		return ev.scope_admitted(.Auto, false, false)
	case .Project:
		wanted = .Project
	case .User:
		wanted = .User
	}
	is_personal, is_project := false, false
	personal, found := ees_open_directory(directory)
	if found == .Ok {
		device, inode, ok := ees_identity(personal)
		is_personal = ok && device == root.config_device && inode == root.config_inode
		_ = posix.close(posix.FD(personal))
	}
	local_dir := i32(posix.open(".noko", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if local_dir >= 0 {
		device, inode, ok := ees_identity(local_dir)
		is_project = ok && device == root.config_device && inode == root.config_inode
		_ = posix.close(posix.FD(local_dir))
	}
	// A host project variable that names another directory is ambiguous.
	if named := ees_env("NOKO_CATALOG_PROJECT"); is_project && named != "" {
		here := i32(posix.open(".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		other, other_found := ees_open_directory(named)
		d1, i1, ok1 := ees_identity(here)
		d2, i2, ok2 := ees_identity(other)
		is_project = other_found == .Ok && ok1 && ok2 && d1 == d2 && i1 == i2
		if here >= 0 {
			_ = posix.close(posix.FD(here))
		}
		if other >= 0 {
			_ = posix.close(posix.FD(other))
		}
	}
	return ev.scope_admitted(wanted, is_project, is_personal)
}

@(private = "file")
ees_cancelled :: proc(_: rawptr) -> bool {
	return hookintake.stop_requested()
}

// Renders the template, selects the live head, admits it under the runtime
// profile and runs it in this process. The detail of a failure is static.
@(private = "file")
ees_dispatch :: proc(
	run: ^Ees_Run,
	rule: Ees_Rule,
	events: ^evs.Doc,
	envelope: evs.Envelope,
	receipt_id: string,
	allocator: mem.Allocator,
) -> (
	evs.Outcome,
	string,
) {
	pairs, rendered := evs.render_template(&run.config.doc, rule.template, events, envelope, allocator)
	if !rendered {
		return .Failed, "invalid input template"
	}
	set := new(ph.Input_Set, allocator)
	for pair in pairs {
		if ph.input_add_binding(set, pair.name, pair.value) != .None {
			return .Failed, "invalid input template"
		}
	}
	inputs := ph.input_view(set)

	root, opened := catalog_read_root()
	if !opened {
		return .Failed, "workflow admission failed"
	}
	defer catalog_close_root(root)
	if !ees_scope_admitted(run.opts.scope, root, run.config.directory) {
		return .Failed, "scope not admitted"
	}
	owner, open_error := catalog.open(root, .Existing, context.allocator)
	if open_error != .None {
		return .Failed, "workflow admission failed"
	}
	owner_open := true
	defer if owner_open {
		_ = catalog.close(&owner)
	}
	caller := catalog.Caller{principal = "local", read = true}
	detail, detail_error := catalog.detail_inputs(&owner, caller, rule.workflow, {}, false, inputs, context.allocator)
	if detail_error == .Missing {
		return .Failed, "workflow not found"
	}
	if detail_error != .None {
		return .Failed, "workflow admission failed"
	}
	defer catalog.release_detail(&detail)
	if !detail.current || !detail.active {
		return .Failed, "workflow deactivated"
	}
	head := catalog.Snapshot{authority = detail.authority, id = rule.workflow, sequence = detail.sequence}
	selection, select_error := catalog.select_head_plan_inputs(&owner, caller, head, inputs, context.allocator)
	owner_open = false
	close_error := catalog.close(&owner)
	if select_error != .None {
		return .Failed, "workflow admission failed"
	}
	defer _ = catalog.finish(&selection)
	if close_error != .None {
		return .Failed, "workflow admission failed"
	}
	runtime_profile := ph.runtime_caps(false, inputs)
	if d := catalog.admit_selection(&selection, inputs, runtime_profile); d.code != .None {
		if run.mock && d.code == .Denied {
			return .Failed, "mock agent execution unavailable"
		}
		return .Failed, "workflow admission failed"
	}
	config := fr.Run_Config{run_id = 1, max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	// No agent step is admitted above, so the driver needs no worker callbacks.
	driver := local.Driver{wait = fr.darwin_wait, now_ms = fr.darwin_now_ms, cancelled = ees_cancelled}
	observations: local.Observations
	result, diagnostic := local.execute(&selection.plan, runtime_profile, config, driver, &observations, context.allocator)
	defer fr.run_result_release(&result)
	if diagnostic.code != .None {
		return .Failed, "workflow admission failed"
	}
	if result.code != .None {
		return .Failed, "workflow cancelled" if result.code == .Cancelled else "workflow execution failed"
	}
	// The run lives only in this process. The identifier names it in the receipt.
	return .Dispatched, ees_join({"local-", receipt_id[len(evs.RECEIPT_PREFIX):]}, allocator)
}

// ---------------------------------------------------------------------------
// Receipt log
// ---------------------------------------------------------------------------

@(private = "file")
Ees_Log :: struct {
	fd:       i32, // negative when a read only command found no log
	needs_lf: bool,
	receipts: [dynamic]evs.Receipt,
	keys:     [dynamic]evs.Key,
}

@(private = "file")
ees_log_close :: proc(log: ^Ees_Log) {
	if log.fd >= 0 {
		_ = posix.close(posix.FD(log.fd)) // releases the lock
		log.fd = -1
	}
}

// A writer holds the exclusive lock from the duplicate check to the append, so
// two processes cannot dispatch the same event.
@(private = "file")
ees_log_open :: proc(log: ^Ees_Log, root_fd: i32, writer: bool, allocator: mem.Allocator) -> bool {
	log.fd = -1
	log.receipts = make([dynamic]evs.Receipt, allocator)
	log.keys = make([dynamic]evs.Key, allocator)
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}
	if writer {
		flags += {.RDWR, .CREAT, .APPEND}
	}
	fd := i32(posix.openat(posix.FD(root_fd), EES_LOG_NAME, flags, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		return !writer && posix.errno() == .ENOENT
	}
	log.fd = fd
	operation := i32(2 | 4) if writer else i32(1 | 4) // LOCK_EX or LOCK_SH with LOCK_NB
	locked := false
	for _ in 0 ..< EES_LOCK_TRIES {
		if ees_flock(fd, operation) == 0 {
			locked = true
			break
		}
		if hookintake.stop_requested() {
			break
		}
		fr.darwin_wait(nil, 5)
	}
	st: posix.stat_t
	if !locked || posix.fstat(posix.FD(fd), &st) != .OK || !sch.file_admitted(ees_meta(st)) {
		return false
	}
	size := i64(st.st_size)
	if size < 0 || size > EES_MAX_LOG {
		return false
	}
	data, err := make([]u8, int(size), allocator)
	if err != nil {
		return false
	}
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done // positive by the loop condition
		n := posix.read(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	log.needs_lf = len(data) > 0 && data[len(data) - 1] != '\n'
	receipts := evs.parse_log(data, allocator) or_return
	log.receipts = receipts
	for r in log.receipts {
		append(&log.keys, evs.receipt_key(r))
	}
	return true
}

@(private = "file")
ees_log_append :: proc(log: ^Ees_Log, r: evs.Receipt, allocator: mem.Allocator) -> bool {
	line := make([dynamic]u8, allocator)
	if log.needs_lf {
		evs.put(&line, "\n")
	}
	evs.render_receipt(&line, r)
	evs.put(&line, "\n")
	done := 0
	for done < len(line) {
		remaining: int = len(line) - done // positive by the loop condition
		n := posix.write(posix.FD(log.fd), raw_data(line[done:]), c.size_t(remaining))
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	log.needs_lf = false
	return posix.fsync(posix.FD(log.fd)) == .OK
}

@(private = "file")
Ees_Item :: struct {
	receipt:   evs.Receipt,
	duplicate: bool,
}

// Applies every matching rule to one admitted envelope. Strings of the items
// borrow from allocator.
@(private = "file")
ees_process :: proc(
	run: ^Ees_Run,
	events: ^evs.Doc,
	envelope: evs.Envelope,
	rendered: string,
	allocator: mem.Allocator,
) -> (
	items: [dynamic]Ees_Item,
	suppressed: bool,
	ok: bool,
) {
	items = make([dynamic]Ees_Item, allocator)
	suppressed = true
	matching := false
	for rule in run.config.rules {
		matching ||= rule.source == envelope.source_id
	}
	if !matching {
		return items, suppressed, true
	}
	log: Ees_Log
	writer := run.mode == .Emit || !run.opts.read_only
	opened := ees_log_open(&log, run.config.root_fd, writer, allocator)
	defer ees_log_close(&log)
	if !opened {
		return items, suppressed, false
	}
	for rule in run.config.rules {
		if rule.source != envelope.source_id {
			continue
		}
		key := evs.Key{envelope.source_id, envelope.event_id, rule.id}
		plan := evs.match_and_deduplicate(log.keys[:], key, run.mode, run.opts.read_only)
		if plan.step == .Duplicate {
			append(&items, Ees_Item{log.receipts[plan.existing], true})
			continue
		}
		id := evs.receipt_id(key.source, key.event, key.rule)
		receipt := evs.Receipt {
			receipt_id = strings.clone(string(id[:]), allocator),
			event_id   = strings.clone(key.event, allocator),
			rule_id    = rule.id,
			source_id  = strings.clone(key.source, allocator),
			envelope   = rendered,
			outcome    = .Skipped,
			detail     = evs.READ_ONLY_REASON,
		}
		if plan.step == .Dispatch {
			suppressed = false
			receipt.outcome, receipt.detail = ees_dispatch(run, rule, events, envelope, receipt.receipt_id, allocator)
		}
		if plan.append && !ees_log_append(&log, receipt, allocator) {
			return items, suppressed, false
		}
		append(&log.receipts, receipt)
		append(&log.keys, evs.receipt_key(receipt))
		append(&items, Ees_Item{receipt, false})
	}
	return items, suppressed, true
}

@(private = "file")
ees_render_items :: proc(out: ^[dynamic]u8, items: []Ees_Item, lines: bool) {
	if !lines {
		evs.put(out, "[")
	}
	for item, i in items {
		if i != 0 && !lines {
			evs.put(out, ",")
		}
		evs.render_receipt(out, item.receipt, item.duplicate)
		if lines {
			evs.put(out, "\n")
		}
	}
	if !lines {
		evs.put(out, "]")
	}
}

@(private = "file")
ees_fallback_id :: proc(allocator: mem.Allocator) -> (id: string, seconds: i64) {
	nanos := time.to_unix_nanoseconds(time.now())
	out := make([dynamic]u8, allocator)
	evs.put(&out, evs.RECEIPT_PREFIX)
	evs.put_integer(&out, i64(posix.getpid()))
	evs.put(&out, "-")
	evs.put_integer(&out, nanos)
	return string(out[:]), nanos / 1_000_000_000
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
	fallback, now := ees_fallback_id(allocator)
	envelope := evs.envelope_for_emit(&events, opts.source, fallback, now)
	rendered := make([dynamic]u8, allocator)
	evs.render_envelope(&events, envelope, &rendered)
	if admit := evs.admit_envelope(envelope, opts.source, len(rendered)); admit != .Ok {
		return ees_fail(.Emit, evs.ADMIT_MESSAGES[admit])
	}
	run := Ees_Run{config = &config, opts = opts, mock = opts.mock_scenario != "", mode = .Emit}
	items, _, ok := ees_process(&run, &events, envelope, string(rendered[:]), allocator)
	if !ok {
		return ees_fail(.Emit, "receipt log unavailable")
	}
	out := make([dynamic]u8, allocator)
	lines := opts.output == "jsonl"
	ees_render_items(&out, items[:], lines)
	if !lines {
		evs.put(&out, "\n")
	}
	if len(out) > 0 && !ees_write(.Out, string(out[:])) {
		return ees_fail(.Emit, "writing the result failed")
	}
	return 0
}

// ---------------------------------------------------------------------------
// Serve
// ---------------------------------------------------------------------------

@(private = "file")
Ees_Schema :: struct {
	status_fields: [5]gql.Field_Def,
	source_fields: [2]gql.Field_Def,
	types:         [2]gql.Type_Def,
	queries:       [2]gql.Root,
	schema:        gql.Schema,
}

@(private = "file")
Ees_Server :: struct {
	run:       Ees_Run,
	tracker:   evs.Limit_Tracker,
	schema:    Ees_Schema,
	principal: u8, // its address is the one principal of this host
}

@(private = "file")
ees_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, _: gql.Value) -> gql.Decision {
	server := (^Ees_Server)(host)
	if server == nil || principal != rawptr(&server.principal) || kind != .Query {
		return .Deny
	}
	return .Allow if field == "eventsServeStatus" || field == "eventSources" else .Deny
}

@(private = "file")
ees_resolve :: proc(
	host, principal: rawptr,
	kind: gql.Op_Kind,
	field: string,
	_: gql.Value,
	arena: mem.Allocator,
) -> (
	gql.Value,
	gql.Resolver_Error,
) {
	server := (^Ees_Server)(host)
	if server == nil || principal != rawptr(&server.principal) || kind != .Query {
		return {}, .Failed
	}
	config := server.run.config
	if field == "eventSources" {
		items := make([]gql.Value, len(config.sources), arena)
		for source, i in config.sources {
			fields := make([]gql.Field_Value, 2, arena)
			fields[0] = {"id", gql.v_str(source.id)}
			fields[1] = {"kind", gql.v_str(source.kind)}
			items[i] = gql.v_obj(fields)
		}
		return gql.v_list(items), .None
	}
	fields := make([]gql.Field_Value, 5, arena)
	fields[0] = {"readOnly", gql.v_bool(server.run.opts.read_only)}
	remaining := gql.v_int(i64(server.tracker.remaining)) if server.tracker.enabled else gql.v_null()
	fields[1] = {"limitRemaining", remaining}
	fields[2] = {"processedCount", gql.v_int(i64(server.tracker.processed))}
	fields[3] = {"sourceCount", gql.v_int(i64(len(config.sources)))}
	fields[4] = {"ruleCount", gql.v_int(i64(len(config.rules)))}
	return gql.v_obj(fields), .None
}

@(private = "file")
ees_schema_init :: proc(s: ^Ees_Schema) {
	s.status_fields = {
		{name = "readOnly", type = gql.ty_nn("Boolean")},
		{name = "limitRemaining", type = gql.ty("Int")},
		{name = "processedCount", type = gql.ty_nn("Int")},
		{name = "sourceCount", type = gql.ty_nn("Int")},
		{name = "ruleCount", type = gql.ty_nn("Int")},
	}
	s.source_fields = {{name = "id", type = gql.ty_nn("String")}, {name = "kind", type = gql.ty_nn("String")}}
	s.types = {
		{name = "EventsServeStatus", kind = .Object, fields = s.status_fields[:]},
		{name = "EventSource", kind = .Object, fields = s.source_fields[:]},
	}
	s.queries = {
		{name = "eventsServeStatus", result = gql.ty_nn("EventsServeStatus"), resolve = ees_resolve},
		{name = "eventSources", result = gql.ty_nn_list_nn_items("EventSource"), resolve = ees_resolve},
	}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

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
	fallback, now := ees_fallback_id(allocator)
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
	rendered := make([dynamic]u8, allocator)
	evs.render_envelope(&events, envelope, &rendered)
	#partial switch evs.admit_envelope(envelope, envelope.source_id, len(rendered)) {
	case .Too_Large:
		return ees_error_reply(413, "payload_too_large", allocator)
	case .Empty_Event_Id, .Source_Mismatch:
		return ees_error_reply(400, "invalid_envelope", allocator)
	}
	if server.tracker.stopped || hookintake.stop_requested() {
		return ees_error_reply(503, "stopped", allocator)
	}
	items, suppressed, ok := ees_process(&server.run, &events, envelope, string(rendered[:]), allocator)
	if !ok {
		return ees_error_reply(500, "receipt_log_unavailable", allocator)
	}
	_ = evs.limit_step(&server.tracker)
	out := make([dynamic]u8, allocator)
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
	return {status = 200, body = string(out[:])}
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

@(private = "file")
ees_send :: proc(sock: net.TCP_Socket, reply: Ees_Reply, allocator: mem.Allocator) {
	out := make([dynamic]u8, allocator)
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
	start := time.tick_now()
	sent := 0
	for sent < len(out) {
		if !ees_wait_socket(sock, true, start) {
			return
		}
		n, err := net.send_tcp(sock, out[sent:])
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
		virtual.arena_free_all(&request)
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
	defer ees_close(&config)
	if reason := ees_load(&config, allocator); reason != "" {
		return ees_fail(.Serve, reason)
	}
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

	listener, listening := hookintake.listen(0)
	if !listening {
		return ees_fail(.Serve, "cannot bind the loopback listener")
	}
	defer hookintake.listener_close(&listener)

	server := new(Ees_Server, allocator)
	server.run = {config = &config, opts = opts, mock = opts.mock_scenario != "", mode = .Serve}
	server.tracker = evs.limit_init(opts.limit)
	ees_schema_init(&server.schema)
	if _, err := gql.mount(server.schema.schema, ees_authorize, rawptr(server), gql.default_limits()); err != .None {
		return ees_fail(.Serve, "cannot mount the query schema")
	}

	ready := make([dynamic]u8, allocator)
	defer mem.zero_explicit(raw_data(ready), len(ready))
	evs.put(&ready, `{"ready":true,"host":"127.0.0.1","port":`)
	evs.put_integer(&ready, i64(listener.port))
	evs.put(&ready, `,"url":"http://`)
	evs.put(&ready, hookintake.listener_authority(&listener))
	evs.put(&ready, `","probe_token":"`)
	evs.put(&ready, token)
	evs.put(&ready, "\"}\n")
	if !ees_write(.Err, string(ready[:])) {
		return 1
	}

	if !ees_loop(server, &listener, token, opts.has_channel) {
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
