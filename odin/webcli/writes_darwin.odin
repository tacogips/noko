#+build darwin
package webcli

// Composition of the loopback instance writes
// (docs/migration/noko-web-instance-actions.md). webactions decides, the
// instance store holds the birth record and a session owns each execution.
// All procedures run on the serving thread. A session thread shares only its
// two atomics.

import "base:intrinsics"
import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import "core:thread"
import "core:time"
import fp "../flowplan"
import fpl "../flowplan/local"
import fr "../flowrun"
import ins "../instances"
import rs "../runstate"
import store "../runstore"
import wa "../webactions"
import "../webhost"

@(private)
MAX_TARGETS :: 32
@(private)
COMPUTE_POLICY :: "noko-web-compute-1"

// The operator-selected locations of one host. Strings are borrowed until
// writer_close returns.
@(private)
Locations :: struct {
	root, profile:    string,
	scope:            ins.Scope,
	definition, runs: string,
}

// Owned admitted definition bytes and what they compiled to. Volatile.
@(private)
Live_Plan :: struct {
	source:             []u8,
	workflow:           wa.Name,
	revision, instance: [32]u8,
	limit:              u32,
}

// The stored row captured at admission. The store never changes it for us.
@(private)
Pin :: struct {
	revision: u64,
	binding:  ins.Binding,
}

@(private)
Entry :: struct {
	identity: wa.Name,
	target:   wa.Target,
	live:     Live_Plan,
	pin:      Pin,
	session:  ^Session,
}

// The boundary of making and opening one instance directory.
@(private)
Dir_Ops :: struct {
	user:  rawptr,
	// .NONE when this call made the directory.
	make:  proc(user: rawptr, root_fd: i32, name: cstring) -> posix.Errno,
	open:  proc(user: rawptr, root_fd: i32, name: cstring) -> i32,
	close: proc(user: rawptr, fd: i32),
}

@(private)
disk_dir_ops :: proc() -> Dir_Ops {
	return {
		make = proc(user: rawptr, root_fd: i32, name: cstring) -> posix.Errno {
			if posix.mkdirat(posix.FD(root_fd), name, transmute(posix.mode_t)u16(0o700)) == .OK {return .NONE}
			return posix.errno()
		},
		open = proc(user: rawptr, root_fd: i32, name: cstring) -> i32 {
			return i32(posix.openat(posix.FD(root_fd), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		},
		close = proc(user: rawptr, fd: i32) {close_fd(fd)},
	}
}

@(private)
Writer :: struct {
	at:           Locations,
	allocator:    mem.Allocator,
	definition:   Id, // the pinned parent directory of the definition
	// The store directory selected at startup. A create or a row read is refused
	// elsewhere.
	root_pin:     ins.Root_Pin,
	runs:         Id,
	runs_fd:      i32,
	probe:        Probe_Ops, // the run root check before a run directory is made
	dirs:         Dir_Ops,
	io:           Definition_Io,
	output:       Output_Ops, // where a fixed diagnostic for the operator goes
	output_since: time.Tick, // borrowed by output
	entries:      [MAX_TARGETS]Entry,
	used:         int,
}

@(private)
writer_open :: proc(at: Locations, allocator: mem.Allocator) -> ^Writer {
	parent, _, split := split_path(at.definition)
	if !split {return nil}
	runs_chain, store_chain, definition_chain: Chain
	runs_fd, runs_ok := walk(at.runs, &runs_chain)
	if !runs_ok {return nil}
	keep := false
	defer if !keep {close_fd(runs_fd)}
	store_fd, store_ok := walk(at.root, &store_chain)
	if !store_ok {return nil}
	close_fd(store_fd)
	definition_fd, definition_ok := walk(parent, &definition_chain)
	if !definition_ok {return nil}
	close_fd(definition_fd)
	// Neither root contains the other and the definition lies outside the runs.
	runs := chain_last(&runs_chain)
	if chain_has(&runs_chain, chain_last(&store_chain)) || chain_has(&store_chain, runs) ||
	   chain_has(&definition_chain, runs) {
		return nil
	}
	if _, owned := private_dir(runs_fd); !owned {return nil}
	// runstore owns the ACL and local volume rules. This probe creates nothing.
	probe: store.Owner
	if !probe_runs(&probe, runs_fd, runs, store.acquire_existing, store.close) {return nil}
	source, readable := read_definition(at.definition, chain_last(&definition_chain), disk_definition_io(), allocator)
	if !readable {return nil}
	delete(source, allocator)
	w, err := new(Writer, allocator)
	if err != nil {return nil}
	w.at, w.allocator = at, allocator
	w.probe, w.io = {store.acquire_existing, store.close}, disk_definition_io()
	w.dirs = disk_dir_ops()
	// lifetime: output borrows output_since of the same heap writer.
	w.output = fd_output_ops(&w.output_since)
	w.definition, w.runs, w.runs_fd = chain_last(&definition_chain), runs, runs_fd
	selected := chain_last(&store_chain)
	w.root_pin = {selected.device, selected.inode}
	keep = true
	return w
}

@(private)
Probe_Acquire :: #type proc(out: ^store.Owner, root_fd: i32, device, inode: u64) -> (u64, store.Status)
@(private)
Probe_Close :: #type proc(owner: ^store.Owner, token: u64) -> store.Status
@(private)
Probe_Ops :: struct {
	acquire: Probe_Acquire,
	release: Probe_Close,
}

@(private)
RELEASE_WARNING :: "noko serve: warning: a run lock could not be released\n"

// Best effort: one attempt on standard error with no wait, so that a full pipe
// cannot hold up the joins that follow.
@(private)
warn_release :: proc(output: Output_Ops) {
	line := RELEASE_WARNING
	_ = write_now(output, 2, transmute([]u8)line)
}

// Whether writes may be enabled over the run root. A missing lock or a busy
// one is admissible and leaves nothing to close. An acquired owner is closed
// once, and a release that fails refuses the root.
@(private)
probe_runs :: proc(
	probe: ^store.Owner, root_fd: i32, id: Id, acquire: Probe_Acquire, release: Probe_Close,
) -> bool {
	token, status := acquire(probe, root_fd, id.device, id.inode)
	#partial switch status.reason {
	case .None: return release(probe, token).reason == .None
	case .Missing, .Busy: return true
	}
	return false
}

@(private)
writer_close :: proc(w: ^Writer) {
	if w == nil {return}
	drain(w)
	for &entry in w.entries[:w.used] {delete(entry.live.source, w.allocator)}
	close_fd(w.runs_fd)
	free(w, w.allocator)
}

@(private)
writer_writes :: proc(w: ^Writer) -> webhost.Writes {
	if w == nil {return {}}
	return {user = w, handle = handle, stop = stop}
}

@(private)
stop :: proc(user: rawptr) {
	drain((^Writer)(user))
}

// Latch every session, then join every one of them.
@(private)
drain :: proc(w: ^Writer) {
	for &entry in w.entries[:w.used] {
		if entry.session != nil {intrinsics.atomic_store(&entry.session.cancel, 1)}
	}
	for &entry in w.entries[:w.used] {
		if entry.session != nil {finish(w, &entry)}
	}
}

// Join one session and apply its completion to the reservation it belongs to.
@(private)
finish :: proc(w: ^Writer, entry: ^Entry) {
	s := entry.session
	thread.join(s.worker)
	entry.target, _ = wa.settle(entry.target, s.header.identity.run_id, s.uncertain)
	release_failed := s.release_failed
	session_destroy(s)
	entry.session = nil
	if release_failed {warn_release(w.output)}
}

@(private)
reap :: proc(w: ^Writer) {
	for &entry in w.entries[:w.used] {
		if entry.session != nil && intrinsics.atomic_load(&entry.session.done) != 0 {finish(w, &entry)}
	}
}

@(private)
find :: proc(w: ^Writer, identity: string) -> ^Entry {
	for &entry in w.entries[:w.used] {
		if wa.name_string(&entry.identity) == identity {return &entry}
	}
	return nil
}

@(private)
fail :: proc(out: []u8, status: int, code: string) -> (int, string) {
	return status, wa.error_body(out, code)
}

@(private)
handle :: proc(user: rawptr, request: ^wa.Request, out: []u8) -> (status: int, body: string) {
	w := (^Writer)(user)
	reap(w)
	if request.op == .Create {return create(w, request, out)}
	return operate(w, request, out)
}

@(private)
Load_Error :: enum u8 {
	None,
	Unavailable, // the pinned definition cannot be read safely
	Rejected,    // the plan is not an admissible local compute plan
	Resource,
}

// Read and admit the pinned definition: compute steps only, no durable
// question. On success the caller owns source.
@(private)
load_candidate :: proc(w: ^Writer) -> (candidate: Live_Plan, why: Load_Error) {
	source, readable := read_definition(w.at.definition, w.definition, w.io, w.allocator)
	if !readable {return {}, .Unavailable}
	defer if why != .None {delete(source, w.allocator)}
	plan, diagnostic := fp.compile(source, nil, w.allocator)
	defer fp.release(&plan)
	if plan == nil || diagnostic.code != .None {
		return {}, .Resource if diagnostic.code == .Out_Of_Memory else .Rejected
	}
	capabilities := fp.Capabilities{roles = {.Compute}}
	if fp.admit(&plan, capabilities).code != .None {return {}, .Rejected}
	if _, question := fp.question(&plan); question != .Absent {return {}, .Rejected}
	summary, ok := fp.summary(&plan)
	if !ok || !wa.public_name(summary.id) {return {}, .Rejected}
	owner, code := fpl.open_owner(&plan, capabilities, w.allocator)
	if code != .None {return {}, .Rejected}
	fpl.release_owner(&owner)
	candidate.source = source
	candidate.workflow.n = u8(copy(candidate.workflow.b[:], summary.id))
	candidate.revision, candidate.instance = summary.revision, summary.instance
	candidate.limit = u32(clamp(int(summary.max_issues), 1, int(fr.MAX_BUDGET)))
	return candidate, .None
}

@(private)
load_failure :: proc(out: []u8, why: Load_Error) -> (int, string) {
	#partial switch why {
	case .Rejected: return fail(out, 422, "plan_rejected")
	case .Resource: return fail(out, 503, "unavailable")
	}
	return fail(out, 500, "definition_unavailable")
}

@(private)
store_target :: proc(w: ^Writer) -> ins.Target {
	return {root = w.at.root, profile = w.at.profile, scope = w.at.scope}
}

@(private)
pin_row :: proc(user: rawptr, row: ^ins.Projection) {
	pin := (^Pin)(user)
	pin.revision, pin.binding = row.revision, row.binding
}

// Locked read of the live row. Only the store directory selected at startup is
// read, so a copy put at its path authorizes nothing. Nothing borrowed survives
// the visit.
@(private)
project_row :: proc(w: ^Writer, identity: string) -> (pin: Pin, why: ins.Error) {
	why = ins.project_pinned(store_target(w), identity, w.root_pin, pin_row, &pin, w.allocator)
	return
}

@(private)
row_failure :: proc(out: []u8, why: ins.Error) -> (int, string) {
	#partial switch why {
	case .Not_Found: return fail(out, 409, "row_removed")
	case .Busy: return fail(out, 503, "unavailable")
	}
	return fail(out, 500, "storage")
}

// The row must still be the captured one and name the plan that will run. An
// empty code means it does.
@(private)
check_row :: proc(w: ^Writer, entry: ^Entry, workflow: ^wa.Name, out: []u8) -> (status: int, body: string) {
	pin, why := project_row(w, wa.name_string(&entry.identity))
	if why != .None {return row_failure(out, why)}
	if pin != entry.pin || ins.text_string(&pin.binding.workflow) != wa.name_string(workflow) {
		return fail(out, 409, "row_conflict")
	}
	return 0, ""
}

@(private)
create :: proc(w: ^Writer, request: ^wa.Request, out: []u8) -> (status: int, body: string) {
	identity := wa.name_string(&request.identity)
	workflow := wa.name_string(&request.workflow)
	if entry := find(w, identity); entry != nil {
		if entry.target.phase != .Frozen {
			pin, why := project_row(w, identity)
			if why != .None {return row_failure(out, why)}
			if ins.text_string(&pin.binding.workflow) != workflow {return fail(out, 409, "workflow_conflict")}
		}
		decision := wa.decide(entry.target, {kind = .Create}, true)
		return wa.render(out, identity, decision.receipt)
	}
	// The slot is reserved before any durable effect.
	if w.used == MAX_TARGETS {return fail(out, 503, "capacity")}
	candidate, loaded := load_candidate(w)
	if loaded != .None {return load_failure(out, loaded)}
	keep := false
	defer if !keep {delete(candidate.source, w.allocator)}
	if wa.name_string(&candidate.workflow) != workflow {return fail(out, 422, "workflow_mismatch")}

	result := ins.execute(store_target(w), {
		verb = .Create,
		identity = identity,
		workflow = workflow,
		display_name = identity,
		definition = w.at.definition,
		pin = &w.root_pin, // read by execute before it returns
	}, w.allocator)
	defer ins.result_release(&result)
	pin: Pin
	existing := false
	#partial switch result.error {
	case .None:
		if len(result.items) != 1 {return fail(out, 500, "storage")}
		pin = {result.items[0].revision, result.items[0].binding}
		if pin.binding.revision != candidate.revision || pin.binding.instance != candidate.instance {
			return fail(out, 409, "definition_changed")
		}
	case .Already_Exists:
		why: ins.Error
		pin, why = project_row(w, identity)
		if why != .None {return row_failure(out, why)}
		if ins.text_string(&pin.binding.workflow) != workflow {return fail(out, 409, "workflow_conflict")}
		existing = true
	case .Not_Found, .Stale: return fail(out, 409, "row_conflict")
	case .Invalid_Definition, .Definition_Denied, .Workflow_Mismatch: return fail(out, 422, "plan_rejected")
	case .Busy, .Limit: return fail(out, 503, "unavailable")
	case .Indeterminate:
		entry := &w.entries[w.used]
		entry^ = {identity = request.identity, target = {phase = .Frozen}}
		w.used += 1
		return fail(out, 500, "uncertain_commit")
	case: return fail(out, 500, "storage")
	}

	entry := &w.entries[w.used]
	entry^ = {identity = request.identity, live = candidate, pin = pin}
	keep = true
	w.used += 1
	decision := wa.decide(entry.target, {kind = .Create, plan = 1, existing = existing}, true)
	receipt: wa.Receipt
	entry.target, receipt = wa.commit(entry.target, decision, true)
	return wa.render(out, identity, receipt)
}

@(private)
new_run_id :: proc() -> u64 {
	bytes: [8]u8
	for {
		crypto.rand_bytes(bytes[:])
		id := transmute(u64)bytes
		if id != 0 {return id}
	}
}

@(private)
operate :: proc(w: ^Writer, request: ^wa.Request, out: []u8) -> (status: int, body: string) {
	identity := wa.name_string(&request.identity)
	command := wa.Command{generation = request.generation}
	switch request.op {
	case .Create: return fail(out, 500, "internal")
	case .Action: command.kind = .Start if request.action == .Start else .Stop
	case .Run:
		command.kind = .Run
		command.session = new_run_id()
	case .Cancel: command.kind = .Cancel
	case .Cancel_Session:
		command.kind = .Cancel_Session
		command.session = request.session
	case .Reload: command.kind = .Reload
	}
	entry := find(w, identity)
	if entry == nil {
		return wa.render(out, identity, wa.decide({}, command, true).receipt)
	}
	if command.kind == .Reload {command.plan = entry.target.plan}
	decision := wa.decide(entry.target, command, true)
	// An idle, current reload looks at the definition before it can be a no-op.
	if command.kind == .Reload && decision.receipt.outcome == .Unchanged && !decision.replay {
		return reload(w, entry, command, out)
	}
	if decision.effect == .Launch {return launch(w, entry, command.session, decision, out)}
	if decision.effect == .Signal {intrinsics.atomic_store(&entry.session.cancel, 1)}
	receipt: wa.Receipt
	entry.target, receipt = wa.commit(entry.target, decision, true)
	return wa.render(out, identity, receipt)
}

// Stage a candidate, recheck the row and swap it in one step that cannot fail.
@(private)
reload :: proc(w: ^Writer, entry: ^Entry, command: wa.Command, out: []u8) -> (status: int, body: string) {
	identity := wa.name_string(&entry.identity)
	candidate, loaded := load_candidate(w)
	if loaded != .None {return load_failure(out, loaded)}
	keep := false
	defer if !keep {delete(candidate.source, w.allocator)}
	staged := command
	staged.plan = entry.target.plan
	if string(candidate.source) != string(entry.live.source) {
		if code, refusal := check_row(w, entry, &candidate.workflow, out); code != 0 {return code, refusal}
		staged.plan += 1
	}
	decision := wa.decide(entry.target, staged, true)
	receipt: wa.Receipt
	entry.target, receipt = wa.commit(entry.target, decision, true)
	if decision.effect == .Swap {
		delete(entry.live.source, w.allocator)
		entry.live = candidate
		keep = true
	}
	return wa.render(out, identity, receipt)
}

// Each instance has its own run directory, since runstore admits one owner per
// root. The name is derived from owner values only.
@(private)
run_directory :: proc(w: ^Writer, identity: string) -> (fd: i32, id: Id, ok: bool) {
	chain: Chain
	root := walk(w.at.runs, &chain) or_return
	close_fd(root)
	if chain_last(&chain) != w.runs {return -1, {}, false}
	if _, owned := private_dir(w.runs_fd); !owned {return -1, {}, false}
	// The mode and owner say nothing of an ACL granted since startup. runstore
	// refuses one on the pinned descriptor. This probe creates nothing.
	probe: store.Owner
	if !probe_runs(&probe, w.runs_fd, w.runs, w.probe.acquire, w.probe.release) {return -1, {}, false}

	hash: sha2.Context_256
	sha2.init_256(&hash)
	scope := "user" if w.at.scope == .User else "project"
	for part in ([?]string{scope, w.at.profile, identity}) {
		size := u32(len(part))
		prefix := [4]u8{u8(size >> 24), u8(size >> 16), u8(size >> 8), u8(size)}
		sha2.update(&hash, prefix[:])
		sha2.update(&hash, transmute([]u8)part)
	}
	digest: [32]u8
	sha2.final(&hash, digest[:])
	name: [2 + 64 + 1]u8
	name[0], name[1] = 'i', '-'
	digits := "0123456789abcdef"
	for value, i in digest {
		name[2 + 2 * i] = digits[value >> 4]
		name[3 + 2 * i] = digits[value & 15]
	}
	path := cstring(&name[0])
	// The mode is asked for at creation and never changed afterwards: what is
	// opened may not be what was made, so it is only accepted or refused.
	made := w.dirs.make(w.dirs.user, w.runs_fd, path)
	if made != .NONE && made != .EEXIST {return -1, {}, false}
	fd = w.dirs.open(w.dirs.user, w.runs_fd, path)
	if fd < 0 {return -1, {}, false}
	id, ok = private_dir(fd)
	if !ok {
		w.dirs.close(w.dirs.user, fd)
		return -1, {}, false
	}
	return fd, id, true
}

// The thread is started before the receipt is published.
@(private)
launch :: proc(w: ^Writer, entry: ^Entry, run_id: u64, decision: wa.Decision, out: []u8) -> (status: int, body: string) {
	if code, refusal := check_row(w, entry, &entry.live.workflow, out); code != 0 {return code, refusal}
	identity := wa.name_string(&entry.identity)
	fd, id, ok := run_directory(w, identity)
	if !ok {return fail(out, 500, "storage")}

	policy: [32]u8
	hash: sha2.Context_256
	sha2.init_256(&hash)
	name := string(COMPUTE_POLICY)
	sha2.update(&hash, transmute([]u8)name)
	sha2.final(&hash, policy[:])
	header := rs.Header {
		identity = {run_id = run_id, definition = entry.live.instance, policy = policy},
		limit = entry.live.limit,
		deadline_ms = DEADLINE_MS,
	}
	session := session_create(entry.live.source, header, w.allocator)
	started := false
	if session == nil {
		close_fd(fd)
	} else {
		session.root_fd, session.device, session.inode = fd, id.device, id.inode
		started = session_start(session)
		if started {entry.session = session} else {session_destroy(session)}
	}
	receipt: wa.Receipt
	entry.target, receipt = wa.commit(entry.target, decision, started)
	return wa.render(out, identity, receipt)
}
