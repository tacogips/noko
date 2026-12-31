#+build darwin
package flows_screen

import "core:fmt"
import "core:mem"
import "core:sys/posix"

import access "../../agentaccess"
import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
import approot "../../approot"
import catalog "../../catalog"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import ms "../../modelswitch"
import ph "../../planhost"
import runhome "../../runhome"
import rh "../../runhost"
import st "../../runstore"
import sg "../../stepgrant"
import reg "../../workflowregister"
import dl "../../desktoplaunch"
import jobs "../../desktopjobs"
import wh "../../workerhost"

CATALOG_GRANT_MAX :: 27
@(private)
CATALOG_ARG_MAX :: 9 + 2*(ph.MAX_INPUT_BINDINGS+ph.MAX_INPUT_DEPENDENCIES) + CATALOG_GRANT_MAX
// The shell supplies the Desk and shared configured-agent adapters at startup.
// Function pointers are immutable once a shell or Source is open.
Catalog_Desktop_Adapters :: struct {
	choose_file: proc(v: ^appshell.View, executable: bool, a: mem.Allocator) -> (string, bool),
	open_run: proc(v: ^appshell.View, run: appmodel.Run_Reference) -> bool,
	// Reads metadata under this local profile. Index and revision identities
	// must be stable for the exact choice. Empty/failure disables agent launch.
	agents: proc(home: string, stamp: appmodel.Desktop_Stamp, a: mem.Allocator) -> ([]Catalog_Agent, bool),
}

Catalog_Agent :: struct {
	identity, driver, vendor, profile, model, effort: string,
	legacy_claude: bool,
	binding: [32]u8,
}

@(private)
catalog_adapters: Catalog_Desktop_Adapters

// Called once by composition, before creating the hub or the first screen.
catalog_desktop_bind :: proc(adapters: Catalog_Desktop_Adapters) {
	catalog_adapters = adapters
}

@(private)
Access_Row :: struct {
	id: appmodel.Desktop_Text,
	level: access.Level,
	source: access.Source,
}

@(private)
Launch_Args :: struct {
	args: [CATALOG_ARG_MAX]string,
	joined: [ph.MAX_INPUT_BINDINGS][CATALOG_ID_MAX+1+CATALOG_VALUE_MAX]u8,
	token: [192]u8,
	number: [32]u8,
	n: int,
	root: [approot.MAX_PATH]u8,
}

@(private)
catalog_launch_args :: proc(dst: ^Launch_Args, c: ^appmodel.Desktop_Catalog, root: string, number: u64, inputs: ph.Inputs, grant: []string) -> bool {
	id := appmodel.desktop_string(&c.id)
	if !catalog.valid_id(id) || c.authority == {} || c.sequence <= 0 || number == 0 ||
	   len(grant) > CATALOG_GRANT_MAX || ph.check_inputs(inputs) != .None {return false}
	hex: [32]u8
	token := fmt.bprintf(dst.token[:], "%s/%s/%d", reg.hex_text(hex[:], c.authority[:]), id, c.sequence)
	if parsed, ok := rh.catalog_token_parse(token); !ok || parsed.sequence != c.sequence || parsed.id != id || parsed.authority != c.authority {return false}
	base := [?]string{"workflow", "run", "--store", root, "--run-id",
		fmt.bprintf(dst.number[:], "%d", number), "--catalog-snapshot", token}
	dst.n = copy(dst.args[:], base[:])
	for p, i in inputs.bindings {
		buf := &dst.joined[i]
		if len(p.name) > CATALOG_ID_MAX || len(p.value) > CATALOG_VALUE_MAX {return false}
		at := copy(buf[:], p.name)
		buf[at] = '='
		at += 1 + copy(buf[at+1:], p.value)
		dst.args[dst.n] = "--param"
		dst.args[dst.n+1] = string(buf[:at])
		dst.n += 2
	}
	for dep in inputs.dependencies {
		dst.args[dst.n], dst.args[dst.n+1] = "--allow-dependency", dep
		dst.n += 2
	}
	dst.n += copy(dst.args[dst.n:], grant)
	return true
}

@(private)
catalog_plan_review :: proc(req: rh.Request, selected: rh.Catalog_Selected, a: mem.Allocator) -> (Catalog_Desktop_View, bool) {
	req := req
	agent := req.has_grant || req.profile_mode
	in_ := ph.input_view(&req.inputs)
	caps := ph.runtime_caps(agent, in_)
	plan, d := ph.open_inputs(selected.source, in_, caps, a)
	if d.code != .None {return {}, false}
	defer fp.release(&plan)
	sum, ok := fp.summary(&plan)
	if !ok || sum.id != req.snapshot.id || sum.revision != selected.revision ||
	   sum.instance != selected.instance || sum.nodes > ph.MAX_NODES {return {}, false}
	for i in 0..<sum.steps {
		step, found := fp.step(&plan, fp.Step_Index(i))
		if !found || step.advisory_size != 0 {return {}, false}
	}
	host, err := local.open_owner(&plan, caps, a)
	if err != .None {return {}, false}
	defer local.release_owner(&host)
	physical := local.owner_plan(&host)
	if physical == nil || !rh.catalog_launch_request_valid(req) || fr.plan_versioned(physical) ||
	   sg.admit_run(rh.plan_needs(physical), rh.request_given(&req, false)) != .Granted {return {}, false}
	return {steps = sum.steps, parameters = sum.parameters, max_width = sum.max_width}, true
}

// The view fills the argument vector below from configured choices. The
// source decodes and rechecks them without involving the presentation thread.
@(private)
Grant_Draft :: struct {
	tokens: [CATALOG_GRANT_MAX]string,
	bindings: [3][32]u8,
	n, members: int,
}

@(private)
decode_grant :: proc(bytes: []u8) -> (Grant_Draft, bool) {
	if len(bytes) == 0 {return {}, true}
	members := int(bytes[0])
	if members < 1 || members > 3 || len(bytes) <= 1 + 32*members {return {}, false}
	out := Grant_Draft{members = members}
	for i in 0..<members {
		copy(out.bindings[i][:], bytes[1+i*32:][:32])
		if out.bindings[i] == {} {return {}, false}
	}
	text := string(bytes[1+32*members:])
	for text != "" {
		item, rest, cut := cut_field(text, 0)
		if !cut || len(item) == 0 || len(item) > 1024 || out.n == len(out.tokens) {return {}, false}
		out.tokens[out.n] = item
		out.n += 1
		text = rest
	}
	return out, out.n > 0 && out.tokens[0] == "--authorize-launch"
}

@(private)
grant_choices_current :: proc(home: string, stamp: appmodel.Desktop_Stamp, req: rh.Request, g: ^Grant_Draft, a: mem.Allocator) -> bool {
	if g.members == 0 {return !req.has_grant && !req.profile_mode}
	if catalog_adapters.agents == nil {return false}
	rows, ok := catalog_adapters.agents(home, stamp, a)
	if !ok {return false}
	if req.has_grant {
		if g.members != 1 {return false}
		n := 0
		for row in rows {
			if row.binding == g.bindings[0] && row.legacy_claude && row.model == req.grant.model {n += 1}
		}
		return n == 1
	}
	if !req.profile_mode || g.members != req.profile_count {return false}
	for i in 0..<g.members {
		spec, exists := ms.profile_spec(req.profiles[i].id)
		if !exists {return false}
		n := 0
		for row in rows {
			if row.binding == g.bindings[i] && !row.legacy_claude &&
			   row.profile == spec.id && row.model == req.profiles[i].model {n += 1}
		}
		if n != 1 {return false}
	}
	return true
}

@(private)
catalog_launch_prepare :: proc(s: ^Source_State, key: appmodel.Desktop_Key, c: ^Catalog,
	target: catalog.Snapshot, grant: []u8, args: ^Launch_Args, number: u64, a: mem.Allocator) -> (appmodel.Desktop_Choice, Catalog_Desktop_View, bool) {
	d := &s.desktop
	inputs := ph.input_view(&d.inputs.set)
	loaded, e := catalog_detail_inputs(c, target, inputs, a)
	defer {
		mem.zero_slice(loaded.bytes)
		catalog.release_detail(&loaded)
	}
	if e != .None || !loaded.active || !loaded.current || c.owner.quarantined {return {}, {}, false}
	// select_durable is the authority for unsupported shapes and a matching
	// revision plus resolved instance. The child acquires the actual pin.
	loc := catalog_location(c)
	id, valid := appmodel.desktop_text(target.id)
	if !valid {return {}, {}, false}
	choice := appmodel.Desktop_Choice{mode = .Catalog_Run, catalog = {
		root = loc.store, config = loc.config, authority = target.authority, id = id, sequence = target.sequence,
		digests = {loaded.revision, loaded.instance},
	}}
	root, ok := runhome.root(s.native.home, number, args.root[:])
	if !ok {return {}, {}, false}
	// The parser borrows this path only inside prepare. The final argv is
	// rebuilt with the real reservation into caller-owned storage.
	g, decoded := decode_grant(grant)
	if !decoded || !catalog_launch_args(args, &choice.catalog, root, number, inputs, g.tokens[:g.n]) {return {}, {}, false}
	req, parsed := rh.parse_request("run", args.args[2:args.n])
	if parsed != .Ok || !grant_choices_current(s.native.home, key.stamp, req, &g, a) {return {}, {}, false}
	selected := rh.Catalog_Selected{coord = req.snapshot, source = loaded.bytes, revision = loaded.revision, instance = loaded.instance}
	review, fits := catalog_plan_review(req, selected, a)
	if !fits || appmodel.desktop_observe(s.env.desktop) != key.stamp {return {}, {}, false}
	preflight, checked := rh.catalog_launch_preflight(req, selected, a)
	commit, granted := dl.catalog_grant(s.native.home, key.stamp, req, a)
	if !checked || !granted || preflight.count > len(review.access) {return {}, {}, false}
	for &row, i in preflight.rows[:preflight.count] {
		node_id, bounded := appmodel.desktop_text(string(row.id[:row.size]))
		if !bounded {return {}, {}, false}
		review.access[i] = {node_id, row.level, row.source}
	}
	review.access_n, review.max_issues, review.deadline_ms = preflight.count, preflight.max_steps, preflight.deadline_ms
	choice.grant, review.executables = commit.digest, commit.executables
	choice.preview = rh.desktop_catalog_preview(req, &preflight)
	review.target = id
	review.sequence = target.sequence
	review.pair = choice.catalog.digests
	review.agent = g.n != 0
	return choice, review, true
}

// Stamped admission has been consumed. Process receives only this exact tail,
// with the roots borrowed through launch and the real reserved number.
@(private)
catalog_launch_send :: proc(s: ^Source_State, action: appmodel.Action, c: ^Catalog, choice: appmodel.Desktop_Choice,
	request: appmodel.Desktop_Generation_Request, grant: []u8, stop: ^appservice.Signal, a: mem.Allocator) -> (appmodel.Desktop_Outcome, u64) {
	runtime := s.env.desktop
	if (!runtime.managed && runtime.launch == nil) || appservice.signal_stopped(stop) {return {state = .Refused}, 0}
	config, store := c.config, c.store
	// Closing the owner permits the same root to be locked by the child. Keep
	// duplicates across the handoff, even when cleanup refuses the launch.
	config_copy := posix.FD(posix.fcntl(posix.FD(config), .DUPFD_CLOEXEC, 0))
	if config_copy < 0 {return {state = .Refused}, 0}
	store_copy := posix.FD(posix.fcntl(posix.FD(store), .DUPFD_CLOEXEC, 0))
	if store_copy < 0 {
		if posix.close(config_copy) != .OK {return {state = .Failed}, 0}
		return {state = .Refused}, 0
	}
	out, number := catalog_launch_borrowed(s, action, c, choice, request, grant, stop, config_copy, store_copy, a)
	config_closed := posix.close(config_copy) == .OK
	store_closed := posix.close(store_copy) == .OK
	if !config_closed || !store_closed {out.state = .Indeterminate}
	return out, number
}

@(private)
catalog_launch_borrowed :: proc(s: ^Source_State, action: appmodel.Action, c: ^Catalog, choice: appmodel.Desktop_Choice,
	request: appmodel.Desktop_Generation_Request, grant: []u8, stop: ^appservice.Signal,
	config_copy, store_copy: posix.FD, a: mem.Allocator) -> (appmodel.Desktop_Outcome, u64) {
	choice := choice
	runtime := s.env.desktop
	if catalog_close(&s.native, c) != "" {return {state = .Failed}, 0}
	if appmodel.desktop_observe(runtime) != action.desktop.stamp || appservice.signal_stopped(stop) {return {state = .Stale}, 0}
	if runtime.managed {
		if !runtime.managed_before_reserve(runtime.jobs, request, stop) {return {state = .Refused}, 0}
		if appmodel.desktop_observe(runtime) != action.desktop.stamp || appservice.signal_stopped(stop) {return {state = .Stale}, 0}
	}
	number, failure := runhome.reserve(s.native.home)
	if failure.reason != .None {return {state = .Failed}, 0}
	g, decoded := decode_grant(grant)
	args, ae := new(Launch_Args, a)
	if ae != nil {return {state = .Failed}, 0}
	defer {
		mem.zero_explicit(args, size_of(args^))
		free(args, a)
	}
	root, root_ok := runhome.root(s.native.home, number, args.root[:])
	if !decoded || !root_ok || !catalog_launch_args(args, &choice.catalog, root, number, ph.input_view(&s.desktop.inputs.set), g.tokens[:g.n]) {return {state = .Refused}, 0}
	operation, digested := jobs.desktop_operation(args.args[:args.n])
	if !digested {return {state = .Refused}, 0}
	choice.operation = operation
	fd := wh.open_root(root)
	if fd < 0 {return {state = .Refused}, 0}
	pin, pinned := fd_pin(fd)
	closed := posix.close(posix.FD(fd)) == .OK
	if !pinned || !closed {return {state = .Refused}, 0}
	s.desktop.run_root = pin
	admission := appmodel.Desktop_Admission{ticket = action.ticket, key = action.desktop, choice = choice, args = args.args[:args.n],
		catalog_config_fd = i32(config_copy), catalog_store_fd = i32(store_copy), default_root = pin}
	if runtime.managed {return runtime.managed_launch(runtime.jobs, admission, request, stop), number}
	return runtime.launch(runtime.jobs, admission, stop), number
}

// Confirm the journal against the exact durable binding. This works for
// input-bound runs without persisting or reconstructing any parameter values.
catalog_run_observe :: proc(home: string, number: u64, choice: ^appmodel.Desktop_Catalog, a: mem.Allocator, expected_root: appmodel.Desktop_Pin = {}) -> appmodel.Desktop_State {
	runs, status, _ := approot.open_explained(home, .Runs, false)
	if status != .Ready {return .None}
	num: [runhome.MAX_NAME+1]u8
	digits: [runhome.MAX_NAME]u8
	copy(num[:], runhome.number_text(number, &digits))
	fd := posix.openat(posix.FD(runs), cstring(raw_data(num[:])), {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
	if fd < 0 {
		_ = posix.close(posix.FD(runs))
		return .None
	}
	pin, pinned := fd_pin(i32(fd))
	state := appmodel.Desktop_State.None
	if pinned && (expected_root == {} || pin == expected_root) {
		state = catalog_open_journal(home, number, i32(fd), pin, choice, a)
	}
	closed := posix.close(fd) == .OK
	reopened := posix.openat(posix.FD(runs), cstring(raw_data(num[:])), {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
	runs_closed := posix.close(posix.FD(runs)) == .OK
	if reopened < 0 {return .None}
	after, found := fd_pin(i32(reopened))
	reopened_closed := posix.close(reopened) == .OK
	if !pinned || !closed || !runs_closed || !found || !reopened_closed || pin != after {return .None}
	return state
}

@(private)
catalog_open_journal :: proc(home: string, number: u64, fd: i32, root_pin: appmodel.Desktop_Pin, choice: ^appmodel.Desktop_Catalog, a: mem.Allocator) -> appmodel.Desktop_State {
	binding: [rh.BINDING_BYTES]u8
	snapshot: [rh.CATALOG_SNAPSHOT_MAX]u8
	instance: [32]u8
	if run_material(fd, number, "instance", instance[:], a) != len(instance) || instance != choice.digests.instance {return .None}
	bn := run_material(fd, number, "binding", binding[:], a)
	sn := run_material(fd, number, "snapshot", snapshot[:], a)
	if bn != len(binding) || sn <= 0 {return .None}
	key, decoded := rh.catalog_snapshot_decode(snapshot[:sn])
	expected, _, _, valid := rh.decode_binding_catalog(binding[:])
	if !decoded || key.authority != choice.authority || key.id != appmodel.desktop_string(&choice.id) || key.sequence != choice.sequence ||
	   !valid || expected.identity.run_id != number || expected.identity.definition != choice.digests.revision ||
	   !rh.catalog_binding_policy_ok(binding[:], snapshot[:sn], choice.digests.revision, choice.digests.instance) {return .None}
	name: [32]u8
	file := fmt.bprintf(name[:], "h-%016x/source", number)
	document, read := catalog.read_change_source(fd, file, nil, a)
	check := read == .None && run_file_private(&document) && reg.sha256(document.bytes) == choice.digests.revision
	catalog.release_change_source(&document)
	if !check {return .None}
	header, summary, status := st.committed(fd, number)
	if status.reason != .None || header != expected || summary.identity != expected.identity {return .None}
	terminal_ok := false
	if summary.terminal.cause != .None {
		path_buf: [approot.MAX_PATH]u8
		if root, found := runhome.root(home, number, path_buf[:]); found {
			receipt, observed := rh.desktop_catalog_receipt(root, number, {
				device = root_pin.device, inode = root_pin.inode, key = key,
				plan = {revision = choice.digests.revision, instance = choice.digests.instance},
			})
			terminal_ok = observed && receipt.revision == summary.revision && receipt.cause == summary.terminal.cause
		}
	}
	// A confirmed read must still name the same binding and snapshot after the
	// journal walk, even if publication or replacement raced the first read.
	after: [rh.BINDING_BYTES]u8
	token: [rh.CATALOG_SNAPSHOT_MAX]u8
	if run_material(fd, number, "instance", instance[:], a) != len(instance) || instance != choice.digests.instance ||
	   run_material(fd, number, "binding", after[:], a) != len(binding) ||
	   run_material(fd, number, "snapshot", token[:], a) != sn || binding != after || snapshot != token {return .None}
	if !terminal_ok {return .Committed}
	#partial switch summary.terminal.cause {
	case .Succeeded: return .Completed
	case .Cancelled: return .Cancelled
	}
	return .Failed
}

@(private)
run_material :: proc(fd: i32, number: u64, name: string, dst: []u8, a: mem.Allocator) -> int {
	buf: [64]u8
	path := fmt.bprintf(buf[:], "h-%016x/%s", number, name)
	bytes, err := catalog.read_change_source(fd, path, nil, a, remaining = len(dst))
	defer catalog.release_change_source(&bytes)
	if err != .None || !run_file_private(&bytes) {return 0}
	return copy(dst, bytes.bytes)
}

@(private)
run_file_private :: proc(bytes: ^catalog.Change_Source) -> bool {
	return bytes.bundle_body == nil && bytes.file.uid == u32(posix.geteuid()) &&
		bytes.file.mode & 0o7777 == 0o600 && bytes.file.links == 1
}
