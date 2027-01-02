package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import wrike "../../connectors/wrike"
import auth "../../connectors/auth"
import spec "../../connectors/wrike/spec"
import wire "../../connectors/wrike/wire"
import flowrun "../../flowrun"
import sp "../../specialist"
import cli "../../specialistcli"
import sc "../../specialistcatalog"
import host "../../specialisthost"

@(private)
TRACKER_POLICY_LIMIT :: 64 * 1024

@(private)
Tracker_Config :: struct {
	folder: string,
	statuses: sp.Tracker_Status_Map,
}

@(private)
Tracker_Policy :: struct {
	config: Tracker_Config,
	accounts: wrike.Tracker_Accounts,
	revision: i64,
	task, principal: string,
	commitment: wrike.Digest,
}

@(private)
tracker_status_map :: proc(o: json.Object) -> (sp.Tracker_Status_Map, bool) {
	status, ok := o["statusByLifecycle"].(json.Object)
	if !ok || len(status) != 4 {return {}, false}
	result: sp.Tracker_Status_Map
	for key, i in ([?]string{"active", "succeeded", "failed", "cancelled"}) {
		result[sp.Tracker_Lifecycle(i)] = wire.member(status, key)
		if !spec.identifier(result[sp.Tracker_Lifecycle(i)]) {return {}, false}
	}
	return result, true
}

@(private)
tracker_config :: proc(text: string, a: mem.Allocator) -> (Tracker_Config, bool) {
	raw, parsed := wire.parse(text, TRACKER_POLICY_LIMIT, a)
	object, typed := raw.(json.Object)
	section, found := object["wrike"].(json.Object)
	if !parsed || !typed || !found || len(section) != 2 {return {}, false}
	matrix_value, has_matrix := object["matrix"]
	if len(object) != (2 if has_matrix else 1) || has_matrix && !wire.null(matrix_value) {return {}, false}
	folder := wire.member(section, "folderId")
	statuses, mapped := tracker_status_map(section)
	return {folder, statuses}, spec.identifier(folder) && mapped
}

@(private)
tracker_number :: proc(o: json.Object, key: string) -> i64 {
	n, ok := o[key].(json.Integer)
	return i64(n) if ok else -1
}

@(private)
tracker_policy_load :: proc(root: posix.FD, owner: wrike.Root_Identity, path: string, a: mem.Allocator) -> (Tracker_Policy, bool) {
	stat: posix.stat_t
	bytes, read := wrike.read_input(root, path, TRACKER_POLICY_LIMIT, true, a, &stat, private_chain = true)
	if !read {return {}, false}
	raw, parsed := wire.parse(string(bytes), TRACKER_POLICY_LIMIT, a)
	// This is a closed record. Do not copy unexpected fields to diagnostics.
	defer mem.zero_explicit(raw_data(bytes), len(bytes))
	o, object := raw.(json.Object)
	root_id, pinned := o["jobRoot"].(json.Object)
	uid, dev, inode := tracker_number(o, "uid"), tracker_number(root_id, "device"), tracker_number(root_id, "inode")
	if !parsed || !object || len(o) != 14 || tracker_number(o, "version") != 1 ||
	   !pinned || len(root_id) != 2 || uid < 0 || dev <= 0 || inode <= 0 ||
	   (wrike.Root_Identity{u64(uid), u64(dev), u64(inode)}) != owner ||
	   wire.member(o, "owner") != sp.RUNNER_OWNER {return {}, false}
	p := Tracker_Policy{revision = tracker_number(o, "revision"), task = wire.member(o, "taskId"),
	                    principal = wire.member(o, "principal")}
	statuses, mapped := tracker_status_map(o)
	p.config = {wire.member(o, "folderId"), statuses}
	p.accounts = {host = wire.member(o, "host"), folder = p.config.folder,
	              reader = wire.member(o, "readerAccount"), writer = wire.member(o, "writerAccount")}
	if p.revision <= 0 || p.task == "" || !spec.text(p.task, spec.MAX_ID) ||
	   p.principal == "" || !spec.text(p.principal, spec.MAX_ID) ||
	   !mapped || !spec.identifier(p.config.folder) || !spec.host_valid(p.accounts.host) ||
	   !spec.account_name(p.accounts.reader) || !spec.account_name(p.accounts.writer) ||
	   p.accounts.reader == p.accounts.writer ||
	   !wrike.parse_hex(wire.member(o, "readerLogin"), p.accounts.reader_login[:]) ||
	   !wrike.parse_hex(wire.member(o, "writerLogin"), p.accounts.writer_login[:]) ||
	   p.accounts.reader_login == (auth.Login{}) || p.accounts.writer_login == (auth.Login{}) ||
	   p.accounts.reader_login == p.accounts.writer_login {return {}, false}
	p.commitment = tracker_policy_commitment(&stat, string(bytes))
	// Returned strings must survive the wipe of the input buffer.
	return tracker_policy_strings(p, a)
}

// Byte-identical replacement cannot inherit the enrolled authority.
@(private)
tracker_policy_commitment :: proc(stat: ^posix.stat_t, bytes: string) -> wrike.Digest {
	stamp: [192]u8
	identity := fmt.bprintf(stamp[:], "%d/%d/%d/%d/%d/%d", stat.st_dev, stat.st_ino,
		stat.st_ctim.tv_sec, stat.st_ctim.tv_nsec, stat.st_mtim.tv_sec, stat.st_mtim.tv_nsec)
	return wrike.Digest(host.request_hash(identity, bytes))
}

@(private)
tracker_policy_strings :: proc(p: Tracker_Policy, a: mem.Allocator) -> (Tracker_Policy, bool) {
	out := p
	for field in ([?]^string{&out.task, &out.principal, &out.config.folder, &out.accounts.host,
	                        &out.accounts.reader, &out.accounts.writer,
	                        &out.config.statuses[.Active], &out.config.statuses[.Succeeded],
	                        &out.config.statuses[.Failed], &out.config.statuses[.Cancelled]}) {
		kept, err := strings.clone(field^, a)
		if err != nil {return {}, false}
		field^ = kept
	}
	out.accounts.folder = out.config.folder
	return out, true
}

// lifetime: hosts, policy descriptors and the optional test peer are owned by
// the command frame until every provider call and store operation has returned.
@(private)
Tracker_CLI :: struct {
	root: posix.FD,
	root_id: wrike.Root_Identity,
	job_root, policy_path: string,
	policy: Tracker_Policy,
	profile: wrike.Tracker_Authority,
	wrike: Wrike_Host,
	offline: Wrike_Offline_Peer,
	scope: host.Tracker_Scope,
	commitment_hex: [64]u8,
	lease: host.Lease_Claim,
	store: ^host.Store,
	fixture_clock: string,
}

@(private)
tracker_policy_live :: proc(data: rawptr) -> bool {
	c := (^Tracker_CLI)(data)
	if !wrike_home_live(&c.wrike) {return false}
	dir := catalog_directory(c.job_root)
	if dir < 0 {return false}
	identity, private := wrike.owner_of(posix.FD(dir))
	closed := posix.close(posix.FD(dir))
	if !private || closed != .OK || identity != c.root_id {return false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	stat: posix.stat_t
	bytes, read := wrike.read_input(c.root, c.policy_path, TRACKER_POLICY_LIMIT, true, mem.dynamic_arena_allocator(&arena), &stat, private_chain = true)
	if !read {return false}
	defer mem.zero_explicit(raw_data(bytes), len(bytes))
	return tracker_policy_commitment(&stat, string(bytes)) == c.policy.commitment &&
	       (c.store == nil || host.tracker_lease_status(c.store, c.lease) == .Ok)
}

@(private)
tracker_env_deadline :: proc(c: ^Tracker_CLI) {
	c.wrike.env.deadline = time.tick_add(time.tick_now(), wrike.TRACKER_CALL_LIMIT)
}

@(private)
tracker_cli_open :: proc(c: ^Tracker_CLI, job_root, path, task: string, config: Maybe(Tracker_Config),
                         a: mem.Allocator, account := "", reader_account := "") -> string {
	root := catalog_directory(job_root)
	if root < 0 {return "private tracker job root required"}
	c.root = posix.FD(root)
	ready := false
	defer if !ready {posix.close(c.root); c.root = -1}
	owner, private := wrike.owner_of(c.root)
	if !private {return "private tracker job root required"}
	p, read := tracker_policy_load(c.root, owner, path, a)
	if !read || task != "" && p.task != task {return "tracker policy refused"}
	if account != "" && account != p.accounts.writer || reader_account != "" && reader_account != p.accounts.reader {
		return "tracker account differs from policy"
	}
	if expected, supplied := config.?; supplied && p.config != expected {return "tracker transport and policy differ"}
	c.root_id, c.job_root, c.policy_path, c.policy = owner, job_root, path, p
	test, fixture := wrike_offline_open(&c.offline)
	if !fixture {return "offline TLS fixture required"}
	defer if !ready {wrike_offline_close(&c.offline)}
	home := os.get_env("HOME", a)
	if !wrike_open_host(&c.wrike, home, false, &wrike_cancel, test, wrike.TRACKER_CALL_LIMIT) {
		return "Wrike tracker accounts unavailable"
	}
	defer if !ready {wrike_close_host(&c.wrike)}
	c.wrike.env.live_ctx, c.wrike.env.live = c, tracker_policy_live
	c.wrike.env.foreground_admission, c.wrike.env.interrupted = true, flowrun.darwin_signal_requested
	when #config(NOKO_WRIKE_OFFLINE, false) {
		c.fixture_clock = os.get_env("NOKO_WRIKE_TRACKER_TEST_CLOCK", a)
		if c.fixture_clock != "" {
			c.wrike.env.now_ctx, c.wrike.env.now = c, tracker_fixture_now
		}
	}
	profile, allowed := wrike.tracker_authority(&c.wrike.env, p.accounts, a)
	if !allowed {return "Wrike tracker account or folder grant refused"}
	c.profile = profile
	policy := wrike.hex(p.commitment[:], c.commitment_hex[:])
	c.scope = {p.task, p.principal, p.config.folder, p.accounts.host, p.accounts.writer, profile.tenant, policy, p.revision}
	ready = true
	return ""
}

@(private)
tracker_cli_close :: proc(c: ^Tracker_CLI) {
	wrike_close_host(&c.wrike)
	wrike_offline_close(&c.offline)
	posix.close(c.root)
}

@(private)
tracker_root :: proc(path: string, a: mem.Allocator) -> (string, bool) {
	cwd, err := os.get_working_directory(a)
	if err != nil {return "", false}
	if path != "" {return sc.resolve_path(cwd, path, a)}
	home, found := os.lookup_env("HOME", a)
	if !found || home == "" || home[0] != '/' {return "", false}
	return sc.resolve_path(home, ".noko/nokoapp/sessions", a)
}

@(private)
Tracker_Option :: enum {
	Task, Expected, Event, Policy, State, Account, Grant, Reader, Reader_Grant, Plan, Apply, Confirm,
}
@(private)
TRACKER_OPTIONS := [Tracker_Option]string{
	.Task = "--task", .Expected = "--expected-version", .Event = "--tracker-event",
	.Policy = "--tracker-policy", .State = "--state-root", .Account = "--account", .Grant = "--grant",
	.Reader = "--reader-account", .Reader_Grant = "--reader-grant",
	.Plan = "--plan", .Apply = "--apply", .Confirm = "--confirm",
}

@(private)
tracker_flags :: proc(args: []string, allowed: bit_set[Tracker_Option]) -> (out: [Tracker_Option]string, seen: bit_set[Tracker_Option], ok: bool) {
	for i := 0; i < len(args); {
		name, value := args[i], ""
		i += 1
		at := strings.index_byte(name, '=')
		with_value := at >= 0
		if with_value {name, value = name[:at], name[at+1:]}
		matched := false
		for flag, option in TRACKER_OPTIONS {
			if flag != name {continue}
			if option not_in allowed || option in seen {return {}, {}, false}
			if option == .Plan {
				if with_value {return {}, {}, false}
			} else {
				if !with_value {
					if i == len(args) {return {}, {}, false}
					value = args[i]
					i += 1
				}
				if value == "" || strings.has_prefix(value, "--") {return {}, {}, false}
			}
			seen += {option}
			out[option], matched = value, true
			break
		}
		if !matched {return {}, {}, false}
	}
	return out, seen, true
}

@(private)
TRACKER_CONTROL_LEASE :: "noko-specialist-tracker-control"
@(private)
TRACKER_LOCAL_LEASE_TTL :: 5

@(private)
tracker_lease_acquire :: proc(store: ^host.Store, name: string) -> (host.Lease_Claim, host.Status) {
	holder := fmt.tprintf("%d-%d", posix.getpid(), time.to_unix_nanoseconds(time.now()))
	if holder == "" {return {}, .Store_Failed}
	lease, status := host.acquire_lease(store, name, holder, TRACKER_LOCAL_LEASE_TTL)
	return {name, holder, lease.generation}, status
}

@(private)
tracker_lease_release :: proc(store: ^host.Store, lease: host.Lease_Claim) -> host.Status {
	return host.release_lease(store, lease.name, lease.holder, lease.generation)
}

@(private)
TRACKER_HELP :: `Usage:
  noko specialist tracker enroll --task ID --expected-version V --tracker-policy FILE [--state-root DIR]
  noko specialist tracker status --task ID --tracker-policy FILE [--state-root DIR]
  noko specialist serve [--once] --transport-config FILE --tracker-policy FILE [--state-root DIR]

The policy is private and relative to the job state root. Enrollment sends nothing.
Use tracker status to find the head event for Wrike plan and approval.
See docs/connectors/wrike-tracker.md.
`

specialist_tracker_main :: proc(args: []string) -> int {
	if len(args) == 0 || len(args) == 1 && (args[0] == "--help" || args[0] == "-h") ||
	   len(args) == 2 && (args[0] == "enroll" || args[0] == "status") && (args[1] == "--help" || args[1] == "-h") {
		return job_reply(TRACKER_HELP)
	}
	enrolling := args[0] == "enroll"
	if !enrolling && args[0] != "status" {return job_error("invalid tracker operation")}
	required := bit_set[Tracker_Option]{.Task, .Policy}
	if enrolling {required += {.Expected}}
	o, seen, parsed := tracker_flags(args[1:], required + {.State})
	if !parsed || !(required <= seen) {return job_error("invalid tracker arguments")}
	expected: i64
	if enrolling {
		ok := false
		expected, ok = cli.parse_i64(o[.Expected])
		if !ok || expected < 0 {return job_error("invalid expected version")}
	}
	a := context.temp_allocator
	root, rooted := tracker_root(o[.State], a)
	if !rooted {return job_error("unsafe tracker state path")}
	c: Tracker_CLI
	if reason := tracker_cli_open(&c, root, o[.Policy], o[.Task], nil, a); reason != "" {return job_error(reason)}
	defer tracker_cli_close(&c)
	store, status := host.open_store(root, .Write if enrolling else .Read, catalog_directory)
	if status != .Ok {return job_error(job_status_text(status))}
	defer host.close_store(&store)
	if !enrolling {
		events, listed := host.tracker_status(&store, c.scope)
		if listed != .Ok {return job_error(job_status_text(listed))}
		if !tracker_policy_live(&c) {return job_error("tracker policy changed")}
		b: wire.Buffer
		b.data.allocator = a
		wire.put(&b, `{"enrolled":true,"events":[`)
		for event, i in events {
			if i > 0 {wire.put(&b, ",")}
			wire.put(&b, event)
		}
		wire.put(&b, "]}\n")
		if b.failed {return job_error(OUT_OF_MEMORY)}
		return job_reply(string(b.data[:]))
	}
	lease, acquired := tracker_lease_acquire(&store, TRACKER_CONTROL_LEASE)
	if acquired != .Ok {return job_error(job_status_text(acquired))}
	c.store, c.lease = &store, lease
	if tracker_policy_live(&c) {
		status = host.tracker_enroll(&store, lease, c.scope, expected, &c, tracker_verify_now)
	} else {status = .Conflict}
	released := tracker_lease_release(&store, lease)
	if status != .Ok {return job_error(job_status_text(status))}
	if released != .Ok {return job_error(job_status_text(released))}
	return job_reply("{\"enrolled\":true}\n")
}

@(private)
tracker_fixture_now :: proc(data: rawptr) -> i64 {
	when #config(NOKO_WRIKE_OFFLINE, false) {
		c := (^Tracker_CLI)(data)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		bytes, ok := wrike.read_input(-1, c.fixture_clock, 32, false, mem.dynamic_arena_allocator(&arena))
		if !ok {return -1}
		text := strings.trim_space(string(bytes))
		n, parsed := cli.parse_i64(text)
		return n if parsed && n > 0 else -1
	}
	return -1
}

@(private)
tracker_fixture_cut :: proc(phase: string) {
	when #config(NOKO_WRIKE_OFFLINE, false) {
		if os.get_env("NOKO_WRIKE_TRACKER_TEST_STOP", context.temp_allocator) == phase {
			_ = posix.kill(posix.getpid(), .SIGSTOP)
		}
	}
}

@(private)
tracker_verify_now :: proc(data: rawptr) -> i64 {
	c := (^Tracker_CLI)(data)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	profile, ok := wrike.tracker_authority(&c.wrike.env, c.policy.accounts, mem.dynamic_arena_allocator(&arena))
	return wrike.unix_now(&c.wrike.env) if ok && profile == c.profile else -1
}

@(private)
tracker_marker_sync_fault :: proc() -> bool {
	when #config(NOKO_WRIKE_OFFLINE, false) {
		return os.get_env("NOKO_WRIKE_TRACKER_TEST_FAIL", context.temp_allocator) == "marker-sync"
	}
	return false
}
