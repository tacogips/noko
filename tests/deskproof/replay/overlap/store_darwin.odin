#+build darwin
package overlap

import "core:os"
import "core:bytes"
import "core:sys/posix"
import x "../../../../odin/instanceexecution"
import host "../../../../odin/instancehost"
import ins "../../../../odin/instances"

@(private)
IDENTITY :: "overlap"
@(private)
WORKFLOW :: "report"
@(private)
SOURCES :: [2]string{
	`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic A"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
	`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic B"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
}
@(private)
FIXTURE_GRANTS :: [2]u64{21, 22}
@(private)
CANCEL_LABEL :: "requested"

@(private)
Store :: struct {
	target: ins.Target,
	pin: ins.Root_Pin,
	plans: [2]x.Digests,
	// The grant belongs to the runner's fit callback. The instance database
	// persists the admitted digests and cancellation label, with no grant column.
	grants: [4]u64,
}

@(private)
open_fixture :: proc(s: Site, buf: ^[4096]u8) -> (root: string, success: bool) {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 || string(base)[0] != '/' {
		return "", fail(s, "fixture.TMPDIR", "absolute private scratch", "missing or relative")
	}
	resolved: [4096]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil {
		return "", fail(s, "fixture.TMPDIR", "resolved directory", string(base))
	}
	path := string(cstring(raw_data(resolved[:])))
	suffix :: "/desk-overlap.XXXXXX"
	if len(path) + len(suffix) >= len(buf) {
		return "", fail(s, "fixture.path", "path with room for private suffix", path)
	}
	n := copy(buf[:], path)
	n += copy(buf[n:], suffix)
	if posix.mkdtemp(raw_data(buf[:])) == nil {
		return "", fail(s, "fixture.mkdtemp", "private directory", posix.errno())
	}
	// Borrows the caller's buffer for the duration of the replay.
	return string(buf[:n]), true
}

@(private)
close_fixture :: proc(s: Site, root: string) -> bool {
	err := os.remove_all(root)
	return err == nil || fail(s, "fixture.cleanup", "removed private directory", err)
}

@(private)
selection :: proc(store: ^Store, id, rev: u64) -> x.Selection {
	if id == 0 {return {}}
	return {present = true, revision = rev, digests = store.plans[id - 1]}
}

@(private)
init_store :: proc(s: Site, store: ^Store, root: string) -> bool {
	store.target = {root, "local", .User}
	for source, i in SOURCES {
		binding, err := ins.admit_source(transmute([]byte)source, WORKFLOW)
		if !same(s, "fixture.admit_source", ins.Error.None, err) {return false}
		store.plans[i] = {binding.revision, binding.instance}
	}
	if store.plans[0].revision == store.plans[1].revision || store.plans[0].instance == store.plans[1].instance {
		return fail(s, "fixture.plan_digests", "distinct revision and instance digests", store.plans)
	}
	admit :: proc(data: rawptr, workflow: string, _: ins.Workflow_Scope) -> (ins.Binding, ins.Error) {
		return ins.admit_source(transmute([]byte)SOURCES[0], workflow)
	}
	created := ins.execute(store.target, {verb = .Create, identity = IDENTITY,
		workflow = WORKFLOW, display_name = "Overlap replay", admit = admit})
	defer ins.result_release(&created)
	if !same(s, "fixture.create", ins.Error.None, created.error) {return false}
	d := change(s, store, {op = .Reload, target = 1}) or_return
	return same(s, "fixture.selection.effect", x.Effect.Select, d.effect)
}

@(private)
digest_id :: proc(digest: [32]u8, plans: [2]x.Digests, plan_digest: bool) -> u64 {
	if digest == {} {return 0}
	for plan, i in plans {
		if digest == (plan.revision if plan_digest else plan.instance) {
			return u64(i) + (1 if plan_digest else 11)
		}
	}
	return max(u64)
}

@(private)
Observation :: struct {
	store: ^Store,
	view: Projection,
	locked: Locked,
	image: ^Image, // optional owned capture under the writer lock
	valid: bool,
	problem: string,
}

@(private)
observe_store :: proc(data: rawptr, view: ^ins.Key_View) -> ins.Change {
	o := (^Observation)(data)
	c, _ := host.decision_context(view, 0)
	cohort := host.active_cohort(view)
	o.locked = {c, cohort}
	p := &o.view
	p^ = {authorized = c.authorized, live = c.live, row = c.row, next = c.next,
		held = c.held.session, count = cohort.count, selected_rev = c.selection.revision}
	if !c.authorized || !c.live || c.birth != o.store.plans[0] ||
	   ins.text_string(&view.row.identity) != IDENTITY || view.row.scope != o.store.target.scope ||
	   ins.text_string(&view.row.profile) != o.store.target.profile || ins.text_string(&view.row.binding.workflow) != WORKFLOW {
		o.problem = "store.authority"
		return {}
	}
	if len(view.history) > len(p.rows) {
		o.problem = "store.history.length"
		return {}
	}
	if cohort.inconsistent {
		o.problem = "store.cohort.inconsistent"
		return {}
	}
	if c.selection.present {
		sources := SOURCES
		p.selected = digest_id(c.selection.digests.revision, o.store.plans, true)
		if p.selected < 1 || p.selected > len(SOURCES) ||
		   c.selection.digests.instance != o.store.plans[p.selected - 1].instance ||
		   string(view.source) != sources[p.selected - 1] {
			o.problem = "store.selection.digests_or_source"
			return {}
		}
	}
	p.length = len(view.history)
	grants := FIXTURE_GRANTS
	active_sessions: [x.MAX_CONCURRENT]u64
	active_count: int
	starting := false
	previous: u64
	for &item, i in view.history {
		record := item.record
		if record.session <= previous || record.session >= c.next ||
		   record.session > u64(len(o.store.grants)) {
			o.problem = "store.history.session"
			return {}
		}
		previous = record.session
		label := ins.text_string(&item.reason)
		p.rows[i] = {
			id = record.session, revision = record.revision, phase = record.phase, retired = item.retired,
			plan = digest_id(record.selected.revision, o.store.plans, true),
			instance = digest_id(record.selected.instance, o.store.plans, false),
			grant = o.store.grants[record.session - 1],
			label = 0 if label == "" else 1 if label == CANCEL_LABEL else max(u64),
		}
		r := p.rows[i]
		if r.retired || r.plan < 1 || r.plan > len(SOURCES) || r.instance != r.plan + 10 ||
		   r.grant != grants[r.plan - 1] || r.label > 1 {
			o.problem = "store.history.payload"
			return {}
		}
		if x.active(record.phase) {
			if active_count >= len(active_sessions) {
				o.problem = "store.cohort.capacity"
				return {}
			}
			active_sessions[active_count] = record.session
			active_count += 1
			starting = starting || record.phase == .Starting
		}
	}
	if cohort.sessions != active_sessions || cohort.count != active_count ||
	   cohort.starting != starting || (active_count == 0 && c.held != {}) {
		o.problem = "store.cohort.fold"
		return {}
	}
	if active_count > 0 && c.held.session != active_sessions[active_count - 1] {
		o.problem = "store.cohort.held"
		return {}
	}
	if o.image != nil {
		o.image^ = capture_image(view)
		if o.image.inode == 0 {
			o.problem = "store.image"
			return {}
		}
	}
	o.valid = true
	return {}
}

@(private)
observe :: proc(s: Site, store: ^Store) -> (projection: Projection, success: bool) {
	o := Observation{store = store}
	err := ins.execution_transact(store.target, IDENTITY, false, &store.pin, &o, observe_store)
	if !same(s, "store.read", ins.Error.None, err) {return {}, false}
	if !o.valid {return {}, fail(s, o.problem, "valid persisted projection", o.view)}
	return o.view, true
}

// The caller owns image.bytes only on success.
@(private)
observe_preimage :: proc(s: Site, store: ^Store) -> (projection: Projection, current: Locked, image: Image, success: bool) {
	before: Image
	o := Observation{store = store, image = &before}
	err := ins.execution_transact(store.target, IDENTITY, true, &store.pin, &o, observe_store)
	if !same(s, "store.preimage", ins.Error.None, err) {
		delete(before.bytes)
		return {}, {}, {}, false
	}
	if !o.valid {
		delete(before.bytes)
		return {}, {}, {}, fail(s, o.problem, "valid locked preimage", o.view)
	}
	return o.view, o.locked, before, true
}

@(private)
Change_Call :: struct {
	store: ^Store,
	input: Input,
	decision: x.Decision,
	ctx: x.Context,
}

@(private)
visit_change :: proc(data: rawptr, view: ^ins.Key_View) -> ins.Change {
	call := (^Change_Call)(data)
	input := call.input
	c, _ := host.decision_context(view, input.target)
	call.ctx = c
	if input.op == .Reload {
		sources := SOURCES
		idx := input.target - 1
		digests := call.store.plans[idx]
		call.decision = x.decide_overlap(c, {op = .Reload, expected = c.row,
			candidate = digests, applied = digests}, .Future_Reload, host.active_cohort(view))
		return {effect = call.decision.effect, selection = call.decision.selection,
			source = transmute([]byte)sources[idx]}
	}
	r := x.Request{session = input.target, expected = c.row}
	#partial switch input.op {
	case .Start: r.op = .Start
	case .Cancel: r.op, r.journaled = .Cancel, input.arg == 1
	case .Settle:
		r.op = .Settle
		r.outcome = .Completed if input.arg == 1 else .Cancelled if input.arg == 2 else .Running
	case: return {}
	}
	call.decision = x.decide(c, r)
	d := call.decision
	result := ins.Change{effect = d.effect, record = d.record, set_reason = d.first}
	if d.first {result.reason, _ = ins.text_make(CANCEL_LABEL)}
	return result
}

@(private)
change :: proc(s: Site, store: ^Store, input: Input) -> (decision: x.Decision, success: bool) {
	call := Change_Call{store = store, input = input}
	err := ins.execution_transact(store.target, IDENTITY, true, &store.pin, &call, visit_change)
	if !same(s, "store.change", ins.Error.None, err) {return {}, false}
	d, c := call.decision, call.ctx
	if input.op == .Reload && d.reason == .None {
		want := selection(store, input.target, c.row)
		expected := x.Decision{selection = want, effect = .Select if want != c.selection else .None}
		if !same(s, "reload.decision", expected, d) {return {}, false}
	}
	// Signal and an equal-terminal retry return an exact record even though
	// the store publishes nothing. Check the payload independently of the effect.
	if d.effect == .Signal || (input.op == .Settle && d.reason == .None && d.effect == .None) {
		expected := x.Decision{effect = .Signal if input.op == .Cancel else .None, record = c.target}
		if !same(s, "target.decision", expected, d) {return {}, false}
	}
	if d.effect == .Update {
		next := c.target
		#partial switch input.op {
		case .Start: next.phase = .Running
		case .Cancel: next.phase = .Cancelling
		case .Settle: next.phase = .Completed if input.arg == 1 else .Cancelled
		}
		expected := x.Decision{effect = .Update, record = next, first = input.op == .Cancel}
		if !same(s, "target.update", expected, d) {return {}, false}
	}
	if d.reason != .None && !same(s, "change.refused.decision", x.Decision{reason = d.reason}, d) {
		return {}, false
	}
	return d, true
}

@(private)
Image :: struct {
	bytes: []byte,
	inode: u64,
}

@(private)
read_image :: proc(s: Site, store: ^Store) -> (image: Image, success: bool) {
	// Observe the production publication under the same directory lock used
	// by a writer. This callback publishes no Change.
	got: Image
	visit :: proc(data: rawptr, view: ^ins.Key_View) -> ins.Change {
		((^Image)(data))^ = capture_image(view)
		return {}
	}
	err := ins.execution_transact(store.target, IDENTITY, true, &store.pin, &got, visit)
	if !same(s, "store.image.read", ins.Error.None, err) || got.inode == 0 || len(got.bytes) == 0 {
		delete(got.bytes)
		return {}, fail(s, "store.image", "nonempty locked image", got.inode)
	}
	return got, true
}

@(private)
capture_image :: proc(view: ^ins.Key_View) -> Image {
	fd := posix.openat(posix.FD(view.root_fd), "instances.img", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}}
	content, inode := read_image_fd(fd)
	if posix.close(fd) != .OK || inode == 0 {
		delete(content)
		return {}
	}
	return {content, inode}
}

@(private)
read_image_fd :: proc(fd: posix.FD) -> ([]byte, u64) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) ||
	   st.st_size <= 0 || st.st_size > 64 * 1024 * 1024 {return nil, 0}
	data, err := make([]byte, int(st.st_size))
	if err != nil {return nil, 0}
	for at := 0; at < len(data); {
		remaining := data[at:]
		n := posix.read(fd, raw_data(remaining), uint(len(remaining)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {
			delete(data)
			return nil, 0
		}
		at += int(n)
	}
	return data, u64(st.st_ino)
}

@(private)
unchanged_image :: proc(s: Site, store: ^Store, before: Image) -> bool {
	after := read_image(s, store) or_return
	defer delete(after.bytes)
	return same_image(s, before, after)
}

@(private)
same_image :: proc(s: Site, before, after: Image) -> bool {
	return same(s, "store.image.inode", before.inode, after.inode) &&
		(bytes.equal(before.bytes, after.bytes) || fail(s, "store.image.bytes", "unchanged image", "different bytes"))
}

@(private)
different_image :: proc(s: Site, before, after: Image) -> bool {
	return (!bytes.equal(before.bytes, after.bytes) ||
		fail(s, "store.image.bytes", "new published bytes", "unchanged bytes")) &&
		(before.inode != after.inode ||
		fail(s, "store.image.inode", "atomic replacement", after.inode))
}

@(private)
changed_image :: proc(s: Site, store: ^Store, before: Image) -> bool {
	after := read_image(s, store) or_return
	defer delete(after.bytes)
	return different_image(s, before, after)
}

@(private)
append_projection :: proc(before: Projection, store: ^Store, record: x.Record) -> Projection {
	after := before
	grants := FIXTURE_GRANTS
	plan := digest_id(record.selected.revision, store.plans, true)
	after.rows[after.length] = {id = record.session, revision = record.revision,
		plan = plan, instance = digest_id(record.selected.instance, store.plans, false),
		grant = grants[plan - 1], phase = record.phase}
	after.length += 1
	after.next += 1
	refold(&after)
	return after
}

@(private)
refold :: proc(p: ^Projection) {
	p.count, p.held = 0, 0
	for row in p.rows[:p.length] {
		if x.active(row.phase) {
			p.count += 1
			p.held = row.id
		}
	}
}
