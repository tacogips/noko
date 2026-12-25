#+build darwin
package runhost

// The workflow tree of one root run (docs/migration/noko-workflow-calls.md
// sections 5, 9 and 11): the closure check made before anything durable
// exists, the frozen callee file, its reload and the consent rule for the
// whole tree.

import "core:mem"
import "core:os"
import "core:sys/posix"
import cr "../commandrun"
import fpl "../flowplan"
import fr "../flowrun"
import ph "../planhost"
import wc "../workflowcall"

@(private)
CALLEES_NAME :: "callees"
@(private)
CALLS_NAME :: "calls"

// The longest store root of a run that calls: the files of a child store
// (ROOT/h-IDHEX/calls/c-NAME/h-IDHEX/r-HASH) must still fit a path.
@(private)
CALL_ROOT_MAX :: 860

// lifetime: owned by the root Session. Freed in step_hosts_release, after the
// pool joined every worker. Child sessions and workers only borrow it, and only
// runs changes while they live.
@(private)
Call_Tree :: struct {
	a:       mem.Allocator, // thread safe: child sessions allocate with it
	req:     ^Request, // lifetime: the root Session's own request
	file:    []u8, // the bytes of `callees`, owned
	callees: wc.Callees, // slices of file
	digest:  [32]u8, // SHA-256 of file
	calls_fd: i32,
	device:  u64,
	root:    [1024]u8, // ROOT/h-IDHEX/calls
	root_n:  int,
	runs:    u32, // atomic: try records in calls_fd
}

@(private)
Call_Session :: struct {
	tree:    ^Call_Tree, // shared by every child session
	frame:   ^Call_Frame, // nil in the root session
	granted: bool,
}

@(private)
Call_Way :: struct {
	callee:    u8,
	input_as:  fpl.Call_Input,
	parameter: u8, // index into the callee's declarations, for Text
}

@(private)
CALL_WAYS :: wc.MAX_CALLEES * (2 + 64)

// Scratch of one closure check. Nothing here outlives it.
@(private)
Call_Scan :: struct {
	ids:         [wc.MAX_CALLEES][wc.MAX_ID]u8,
	id_n:        [wc.MAX_CALLEES]int,
	snaps:       [wc.MAX_CALLEES]fr.Snapshot, // backing owned until call_scan_release
	n, total:    int,
	params:      [wc.MAX_CALLEES][64]fpl.Parameter_Name,
	n_params:    [wc.MAX_CALLEES]int,
	object_seen: [wc.MAX_CALLEES]bool,
	none_seen:   [wc.MAX_CALLEES]bool,
	text_seen:   [wc.MAX_CALLEES]u64,
	queue:       [CALL_WAYS]Call_Way,
	tail:        int,
	agents:      bool,
	commands:    bool,
	graph:       wc.Graph,
	root_id:     [wc.MAX_ID]u8,
	root_n:      int,
}

@(private)
call_scan_release :: proc(scan: ^Call_Scan, a: mem.Allocator) {
	for &snap in scan.snaps[:scan.n] {
		if snap.backing != nil {
			mem.zero_explicit(raw_data(snap.backing), len(snap.backing))
			delete(snap.backing, a)
		}
		snap = {}
	}
	mem.zero_explicit(scan, size_of(Call_Scan))
	free(scan, a)
}

// One refusal line: the fixed code and the workflow it is about. Ids are
// validated identifiers.
@(private)
call_refuse :: proc(out: ^Report, code, id: string) -> bool {
	report_error(out, code)
	if len(id) > 0 {
		out.call.set = true
		out.call.id_len = copy(out.call.id[:], id)
	}
	return false
}

@(private)
call_callee_id :: proc(scan: ^Call_Scan, i: int) -> string {
	return string(scan.ids[i][:scan.id_n[i]])
}

// Returns the index of the definition of id, reading DIR/id.json once.
@(private)
call_load :: proc(s: ^Session, out: ^Report, scan: ^Call_Scan, id: string) -> (int, bool) {
	for i in 0 ..< scan.n {
		if call_callee_id(scan, i) == id {return i, true}
	}
	if scan.n == wc.MAX_CALLEES {return 0, call_refuse(out, "call_limit", id)}
	path: [1280]u8
	dir := s.req.workflow_dir
	n := copy(path[:], dir)
	if dir != "/" {n += copy(path[n:], "/")}
	n += copy(path[n:], id)
	n += copy(path[n:], ".json")
	snap := s.platform.snapshot(s.platform.ctx, string(path[:n]), s.a)
	switch snap.status {
	case .Ok:
	case .Io: return 0, call_refuse(out, "call_missing", id)
	case .Limit: return 0, call_refuse(out, "call_limit", id)
	case .Out_Of_Memory: return 0, call_refuse(out, "out_of_memory", id)
	}
	// Owned by the scan from here on, also when a later check refuses.
	at := scan.n
	scan.snaps[at] = snap
	scan.id_n[at] = copy(scan.ids[at][:], id)
	scan.n += 1
	scan.total += len(snap.bytes)
	if scan.total > wc.MAX_TREE_BYTES {return 0, call_refuse(out, "call_limit", id)}
	count, code := fpl.declared_parameters(snap.bytes, &scan.params[at], s.a)
	#partial switch code {
	case .None:
	case .Out_Of_Memory: return 0, call_refuse(out, "out_of_memory", id)
	case: return 0, call_refuse(out, "call_invalid", id)
	}
	scan.n_params[at] = count
	return at, true
}

// Checks that the call can supply exactly what the callee declares and queues a
// way of admission the first time it is seen.
@(private)
call_way :: proc(out: ^Report, scan: ^Call_Scan, callee: int, view: fpl.Workflow_View) -> bool {
	params := scan.params[callee][:scan.n_params[callee]]
	way := Call_Way{callee = u8(callee), input_as = view.input_as}
	seen: bool
	switch view.input_as {
	case .Object:
		if len(params) == 0 {return call_refuse(out, "call_input", view.id)}
		seen, scan.object_seen[callee] = scan.object_seen[callee], true
	case .None:
		for &p in params {
			if p.required {return call_refuse(out, "call_input", view.id)}
		}
		seen, scan.none_seen[callee] = scan.none_seen[callee], true
	case .Text:
		index := -1
		for &p, i in params {
			if string(p.text[:p.n]) == view.parameter {
				index = i
			} else if p.required {
				return call_refuse(out, "call_input", view.id)
			}
		}
		if index < 0 {return call_refuse(out, "call_input", view.id)}
		way.parameter = u8(index)
		bit := u64(1) << uint(index)
		seen = scan.text_seen[callee] & bit != 0
		scan.text_seen[callee] |= bit
	}
	if seen {return true}
	if scan.tail == len(scan.queue) {return call_refuse(out, "call_limit", view.id)}
	scan.queue[scan.tail] = way
	scan.tail += 1
	return true
}

// Records the calls of one admitted plan, the node from of the graph.
@(private)
call_walk :: proc(s: ^Session, out: ^Report, scan: ^Call_Scan, handle: ^fpl.Plan, from: int) -> bool {
	sum, ok := fpl.summary(handle)
	if !ok {return call_refuse(out, "internal", "")}
	scan.agents = scan.agents || sum.agents > 0
	scan.commands = scan.commands || sum.commands > 0
	for i in 0 ..< sum.steps {
		sv, found := fpl.step(handle, fpl.Step_Index(i))
		if !found {return call_refuse(out, "internal", "")}
		view, is_call := fpl.workflow(handle, sv.node)
		if !is_call {continue}
		// A definition named like the root would reach itself.
		if view.id == string(scan.root_id[:scan.root_n]) {return call_refuse(out, "call_cycle", view.id)}
		fanout := sv.role == .Worker
		width := u8(1)
		if fanout {
			owner, has_owner := fpl.step(handle, sv.owner)
			if !has_owner {return call_refuse(out, "internal", "")}
			edge, has_edge := fpl.edge(handle, owner.first)
			if !has_edge {return call_refuse(out, "internal", "")}
			width = u8(clamp(edge.concurrency, 1, 2))
		}
		callee, loaded := call_load(s, out, scan, view.id)
		if !loaded || !call_way(out, scan, callee, view) {return false}
		if !wc.graph_add(&scan.graph, from, callee + 1, fanout, width) {return call_refuse(out, "internal", "")}
	}
	return true
}

// Every secret variable of one callee must be usable. Only names are reported.
@(private)
call_secrets :: proc(s: ^Session, out: ^Report, ad: ^Admitted, id: string) -> bool {
	plan := admitted_plan(ad)
	for i in 0 ..< plan.n_nodes {
		index := fpl.Node_Index(i)
		view, is_command := fpl.command(&ad.handle, index)
		if !is_command {continue}
		for k in 0 ..< view.env {
			entry, known := fpl.command_env(&ad.handle, index, k)
			if !known {return call_refuse(out, "internal", id)}
			if !entry.is_secret {continue}
			value, found := os.lookup_env_alloc(entry.secret, s.a)
			code := ""
			if !found {
				code = "secret_missing"
			} else if len(value) < SECRET_MIN || len(value) > cr.MAX_SECRET {
				code = "secret_invalid"
			}
			if found {
				mem.zero_explicit(raw_data(value), len(value))
				delete(value, s.a)
			}
			if code != "" {
				node, _ := fpl.node(&ad.handle, index)
				out.command.set = true
				out.command.node_len = copy(out.command.node[:], node.id)
				out.command.name_len = copy(out.command.name[:], entry.secret)
				return call_refuse(out, code, id)
			}
		}
	}
	return true
}

// Admits one callee the way it is called and records its own calls.
@(private)
call_visit :: proc(s: ^Session, out: ^Report, scan: ^Call_Scan, way: Call_Way) -> bool {
	callee := int(way.callee)
	id := call_callee_id(scan, callee)
	source := scan.snaps[callee].bytes
	form := fpl.source_form(source, s.a)
	if form == .Out_Of_Memory {return call_refuse(out, "out_of_memory", id)}
	// Nobody could answer a question of a callee.
	if form == .Old_Wait {return call_refuse(out, "call_question", id)}
	bindings: [64]fpl.Binding
	count := 0
	switch way.input_as {
	case .Object:
		for &p in scan.params[callee][:scan.n_params[callee]] {
			bindings[count] = {name = string(p.text[:p.n]), value = "x"}
			count += 1
		}
	case .Text:
		p := &scan.params[callee][way.parameter]
		bindings[0] = {name = string(p.text[:p.n]), value = "x"}
		count = 1
	case .None:
	}
	ad, code := admit_bound(source, bindings[:count], s.a)
	if len(code) != 0 {
		return call_refuse(out, "out_of_memory" if code == "out_of_memory" else "call_invalid", id)
	}
	defer admitted_release(&ad)
	plan := admitted_plan(&ad)
	if !admitted_id_is(&ad, id) {return call_refuse(out, "call_id", id)}
	if plan_has_question(plan) {return call_refuse(out, "call_question", id)}
	if s.req.has_grant && fr.grant_valid(&s.req.grant) {
		if r := fr.grant_access_check(plan, &s.req.grant); r.refused {
			report_access(out, r)
			return call_refuse(out, "access_unsupported", id)
		}
	}
	if s.req.commands {
		if r := command_access_check(plan); r.refused {
			report_access(out, r)
			return call_refuse(out, "access_unsupported", id)
		}
		if !call_secrets(s, out, &ad, id) {return false}
	}
	return call_walk(s, out, scan, &ad.handle, callee + 1)
}

// Encodes the checked definitions into the tree, which then owns the bytes.
@(private)
call_freeze :: proc(s: ^Session, out: ^Report, scan: ^Call_Scan, tree: ^Call_Tree) -> bool {
	req := &s.req
	callees := wc.Callees {
		max_steps = req.max_steps,
		agents = s.plan.agents > 0 || scan.agents,
		commands = s.plan.commands > 0 || scan.commands,
		n = scan.n,
	}
	callees.grant = command_fingerprint(req.command_dir, req.has_grant, req.grant) if callees.commands else grant_fingerprint(req.has_grant, req.grant)
	for i in 0 ..< scan.n {
		callees.rows[i] = {id = call_callee_id(scan, i), source = scan.snaps[i].bytes}
	}
	size, ok := wc.callees_size(&callees)
	if !ok {return call_refuse(out, "call_limit", "")}
	file, err := make([]u8, size, s.a)
	if err != nil {return call_refuse(out, "out_of_memory", "")}
	tree.file = file
	n, encoded := wc.callees_encode(&callees, tree.file)
	decoded, readable := wc.callees_decode(tree.file[:n])
	if !encoded || n != size || !readable {return call_refuse(out, "internal_validate", "")}
	tree.callees = decoded
	tree.digest = sha256(tree.file)
	return true
}

@(private)
call_tree_new :: proc(s: ^Session) -> ^Call_Tree {
	tree, err := new(Call_Tree, s.a)
	if err != nil {return nil}
	tree.a = s.a
	tree.req = &s.req
	tree.calls_fd = -1
	tree.device = s.device
	s.calls.tree = tree // released by calls_release on every path
	return tree
}

// Run only, after the root plan was admitted and before a directory, lock or
// pool exists. A child session trusts the tree it was given.
@(private)
calls_open :: proc(s: ^Session, out: ^Report) -> bool {
	if s.calls.frame != nil {return true}
	plan := s.plan
	if (plan.calls > 0) != s.req.workflows {
		report_error(out, "denied")
		return false
	}
	if plan.calls == 0 {return true}
	if len(s.req.root) > CALL_ROOT_MAX {return call_refuse(out, "call_limit", "")}
	if !s.admitted.has || s.platform.snapshot == nil {return call_refuse(out, "internal", "")}
	tree := call_tree_new(s)
	if tree == nil {return call_refuse(out, "out_of_memory", "")}
	scan, err := new(Call_Scan, s.a)
	if err != nil {return call_refuse(out, "out_of_memory", "")}
	defer call_scan_release(scan, s.a)
	sum, ok := fpl.summary(&s.admitted.handle)
	if !ok {return call_refuse(out, "internal", "")}
	scan.root_n = copy(scan.root_id[:], sum.id)
	scan.graph.n = wc.MAX_CALLEES + 1
	if !call_walk(s, out, scan, &s.admitted.handle, 0) {return false}
	for head := 0; head < scan.tail; head += 1 {
		if !call_visit(s, out, scan, scan.queue[head]) {return false}
	}
	scan.graph.n = 1 + scan.n
	why, node := wc.graph_check(&scan.graph)
	about := string(scan.root_id[:scan.root_n]) if node == 0 else call_callee_id(scan, node - 1)
	switch why {
	case .None:
	case .Invalid: return call_refuse(out, "internal", about)
	case .Cycle: return call_refuse(out, "call_cycle", about)
	case .Depth: return call_refuse(out, "call_depth", about)
	case .Fanout: return call_refuse(out, "call_fanout", about)
	case .Width: return call_refuse(out, "call_width", about)
	}
	return call_freeze(s, out, scan, tree)
}

@(private)
call_tree_root :: proc(s: ^Session, tree: ^Call_Tree) {
	idname := id_hex(s.req.run_id)
	n := copy(tree.root[:], s.req.root)
	n += copy(tree.root[n:], "/h-")
	n += copy(tree.root[n:], idname[:])
	n += copy(tree.root[n:], "/" + CALLS_NAME)
	tree.root_n = n
}

// Writes the frozen definitions and makes calls/ below the host directory. A
// child writes nothing.
@(private)
calls_stage :: proc(s: ^Session, out: ^Report) -> bool {
	tree := s.calls.tree
	if s.calls.frame != nil || tree == nil {return true}
	if r := write_immutable(s.host_fd, CALLEES_NAME, tree.file, s.device); r != .None {
		set_store_error(out, r, .Stage)
		return false
	}
	fd, r := make_host_dir(s.host_fd, CALLS_NAME)
	if r != .None {
		set_store_error(out, r, .Stage)
		return false
	}
	tree.calls_fd = fd
	tree.device = s.device
	call_tree_root(s, tree)
	return true
}

// Calls visit with every entry name of calls/. False when it cannot be read.
@(private)
call_entries :: proc(calls_fd: i32, ctx: rawptr, visit: proc(ctx: rawptr, leaf: string)) -> bool {
	// A fresh descriptor, so no shared directory offset is moved.
	fd := posix.openat(posix.FD(calls_fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	dir := posix.fdopendir(fd)
	if dir == nil {
		posix.close(fd)
		return false
	}
	defer _ = posix.closedir(dir)
	for {
		rh_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {return rh_errno()^ == 0}
		visit(ctx, string(cstring(rawptr(&item.d_name[0]))))
	}
}

@(private)
call_count_record :: proc(ctx: rawptr, leaf: string) {
	if prefix, _, ok := wc.entry_parse(leaf); ok && prefix == 'r' {
		(^u32)(ctx)^ += 1
	}
}

// Resume, status and cancel. Only the frozen bytes are read, never DIR.
@(private)
calls_reopen :: proc(s: ^Session, out: ^Report) -> bool {
	plan := s.plan
	if frame := s.calls.frame; frame != nil {
		tree := frame.tree
		if tree.callees.rows[frame.callee].digest != s.identity.definition ||
		   plan.calls > 0 && tree.digest != s.binding_fp {
			structural(s, out, "corrupt_validate")
			return false
		}
		return true
	}
	if plan.calls == 0 {return true}
	tree := call_tree_new(s)
	if tree == nil {
		structural(s, out, "out_of_memory")
		return false
	}
	buf, err := make([]u8, wc.MAX_FILE_BYTES + 1, s.a)
	if err != nil {
		structural(s, out, "out_of_memory")
		return false
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, s.a)
	}
	n, reason := read_private_file(s.host_fd, CALLEES_NAME, buf, 0, s.device)
	if reason != .None || sha256(buf[:n]) != s.binding_fp {
		structural(s, out, "corrupt_validate")
		return false
	}
	file, ferr := make([]u8, n, s.a)
	if ferr != nil {
		structural(s, out, "out_of_memory")
		return false
	}
	copy(file, buf[:n])
	tree.file = file
	callees, ok := wc.callees_decode(tree.file)
	if !ok {
		structural(s, out, "corrupt_validate")
		return false
	}
	tree.callees = callees
	tree.digest = s.binding_fp
	fd, fr_reason := open_named_dir(s.host_fd, CALLS_NAME)
	if fr_reason != .None {
		structural(s, out, "corrupt_validate")
		return false
	}
	tree.calls_fd = fd
	call_tree_root(s, tree)
	runs: u32
	if !call_entries(tree.calls_fd, &runs, call_count_record) {
		structural(s, out, "io_read")
		return false
	}
	tree.runs = runs
	return true
}

// The grants the whole tree needs, for the root of a run with calls. Every
// other session needs what its own plan says.
@(private)
tree_need :: proc(s: ^Session) -> (agents, commands: bool) {
	if s.calls.frame == nil && s.calls.tree != nil {
		return s.calls.tree.callees.agents, s.calls.tree.callees.commands
	}
	return s.plan.agents > 0, s.plan.commands > 0
}

// One grant for the whole tree, compared with the frozen fingerprint. A child
// was already proven to belong to the tree, and it is only reached through a
// root whose grant matched.
@(private)
calls_grant_ok :: proc(s: ^Session) -> bool {
	if s.calls.frame != nil {return true}
	tree := s.calls.tree
	if tree == nil {return false}
	req := &s.req
	if len(req.allow_model) != 0 || req.profile_mode {return false}
	if req.has_grant && !fr.grant_valid(&req.grant) {return false}
	agents, commands := tree_need(s)
	if agents != req.has_grant || commands != req.commands {return false}
	now := command_fingerprint(req.command_dir, req.has_grant, req.grant) if commands else grant_fingerprint(req.has_grant, req.grant)
	return now == tree.callees.grant
}

@(private)
calls_release :: proc(s: ^Session) {
	if s.calls.frame != nil {return} // borrowed from the root
	tree := s.calls.tree
	if tree == nil {return}
	close_fd(tree.calls_fd)
	tree.calls_fd = -1
	if tree.file != nil {
		mem.zero_explicit(raw_data(tree.file), len(tree.file))
		delete(tree.file, tree.a)
	}
	a := tree.a
	mem.zero_explicit(tree, size_of(Call_Tree))
	free(tree, a)
	s.calls.tree = nil
}

// The admission of a child, with the values its caller bound. The codes never
// carry a name or a value.
@(private)
admit_bound :: proc(source: []u8, bindings: []fpl.Binding, a: mem.Allocator) -> (ad: Admitted, code: string) {
	caps := ph.run_caps(true, true, true)
	handle, d := ph.open(source, bindings, caps, a)
	#partial switch d.code {
	case .None:
	case .Unknown_Binding: return {}, "input_unknown"
	case .Missing_Binding: return {}, "input_missing"
	case: return {}, admit_code_text(d.code)
	}
	return admit_finish(handle, caps, a)
}
