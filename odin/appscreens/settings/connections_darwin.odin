#+build darwin
package settings_screen

import "core:mem"
import "core:sync"
import "core:thread"
import "core:time"
import appmodel "../../appmodel"
import approot "../../approot"
import lc "../../localconfig"
import sc "../../serviceclient"
import screenfence "../fence"
import screenprofiles "../profiles"
import appshell "../../appshell"

@(private)
Connection_Op :: enum {
	Device, Passkey, Direct, Save, List, Show, Use, Selected, Remove,
}

@(private)
Connection_Field :: enum {
	Managed, Instance, Generation, Reference, Run, Service_PID, Auth, Auth_PID, User, Origin, Name,
}

@(private)
Connection_Form :: [Connection_Field]appshell.Connection_Field

@(private)
field_text :: proc(form: ^Connection_Form, field: Connection_Field) -> string {
	f := &form[field]
	return string(f.bytes[:f.n])
}

@(private)
Connection_Phase :: enum {Idle, Working, Device, Passkey, Done}

@(private)
Connection_Profile :: struct {
	available: bool,
	name: lc.Profile_Name,
	generation: u64,
	revision: i64,
	locator: lc.Locator,
}

@(private)
Connection_View :: struct {
	available: bool,
	profile: Connection_Profile,
	serial: u64,
	phase: Connection_Phase,
	op: Connection_Op,
	error: sc.Error,
	cleanup: sc.Cleanup,
	seconds: int,
	code: [8]u8,
	index, detail: sc.Result,
}

@(private)
Connection_Intent :: struct {
	form: Connection_Form,
	id, key: u64,
	op: Connection_Op,
	profile: Connection_Profile,
	expected: sc.Result,
}

@(private)
Connection_Job :: struct {
	owner: ^Connections,
	input: Connection_Intent,
	guard: lc.Selection_Guard,
	root: [approot.MAX_PATH]u8,
}

VERB_CONNECTION :: u8(8)

// A stable optional app service. The hub thread consumes inputs and starts
// jobs. The main thread posts inputs, retires them and brokers Desk requests.
// Only the job thread owns account, delivery and wire storage.
Connections :: struct {
	mutex: sync.Mutex,
	allocator: mem.Allocator,
	home: string,
	hub: ^appmodel.Hub,
	worker: ^thread.Thread,
	job: Connection_Job,
	slot: Connection_Intent,
	counter: u64,
	view: Connection_View,
	deadline: time.Tick,
	closed, cancelled, detached: bool,
	passkey: sc.Passkey_Request,
	passkey_result: sc.Error,
	assertion: sc.Assertion,
	assertion_ready: bool,
}

connections_open :: proc(home: string, allocator: mem.Allocator) -> ^Connections {
	c, err := new(Connections, allocator)
	if err != nil {return nil}
	c.home, c.allocator = home, allocator
	return c
}

// Called once by the host before hub service startup.
connections_bind :: proc(c: ^Connections, h: ^appmodel.Hub) {
	if c != nil {c.hub = h}
}

connections_close :: proc(c: ^Connections) {
	if c == nil {return}
	sync.mutex_lock(&c.mutex)
	c.closed, c.cancelled, c.detached = true, true, true
	mem.zero_explicit(&c.slot, size_of(c.slot))
	sync.mutex_unlock(&c.mutex)
	if c.worker != nil {thread.destroy(c.worker)}
	mem.zero_explicit(&c.job, size_of(c.job))
	mem.zero_explicit(&c.assertion, size_of(c.assertion))
	mem.zero_explicit(&c.passkey, size_of(c.passkey))
	free(c, c.allocator)
}

@(private)
connection_notify :: proc(c: ^Connections) {
	if c.hub != nil {appmodel.hub_refresh_source(c.hub, ID)}
}

@(private)
connection_cancel :: proc(c: ^Connections, disconnect: bool) {
	if c == nil {return}
	sync.mutex_lock(&c.mutex)
	c.cancelled = true
	if disconnect {c.detached = true}
	mem.zero_explicit(&c.slot, size_of(c.slot))
	mem.zero_explicit(&c.assertion, size_of(c.assertion))
	mem.zero_explicit(&c.passkey, size_of(c.passkey))
	c.assertion_ready = false
	c.view.code = {}
	if disconnect {c.view = {}}
	sync.mutex_unlock(&c.mutex)
	connection_notify(c)
}

@(private)
connection_reserve :: proc(c: ^Connections, input: ^Connection_Intent) -> u64 {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.closed || c.slot.id != 0 || c.counter == max(u64) {return 0}
	if c.worker != nil && c.view.phase != .Done && !c.detached {return 0}
	c.counter += 1
	c.slot = input^
	c.slot.id = c.counter
	return c.counter
}

@(private)
connection_abandon :: proc(c: ^Connections, id: u64) {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.slot.id == id {mem.zero_explicit(&c.slot, size_of(c.slot))}
}

@(private)
connection_profile :: proc(part: ^Profile_Part, target: ^Target) -> Connection_Profile {
	if part.state != .Ready || !target.locator.valid {return {}}
	return {
		available = true, name = part.names[part.active], generation = target.generation,
		revision = part.catalog_revision, locator = target.locator,
	}
}

@(private)
connection_profile_current :: proc(c: ^Connections, profile: ^Connection_Profile) -> bool {
	if !profile.available {return false}
	observed: screenprofiles.Observed
	screenprofiles.observe(c.home, &observed)
	if observed.state != .Ready || observed.catalog.revision != profile.revision || observed.catalog.active != profile.name {return false}
	index, found := lc.catalog_find(&observed.catalog, lc.name_string(&profile.name))
	return found && observed.catalog.members[index].generation == profile.generation
}

@(private)
connection_current :: proc(data: rawptr) -> bool {
	job := (^Connection_Job)(data)
	c := job.owner
	sync.mutex_lock(&c.mutex)
	live := !c.closed && !c.detached && c.job.input.id == job.input.id
	sync.mutex_unlock(&c.mutex)
	return live && connection_profile_current(c, &job.input.profile)
}

@(private)
connection_cancelled :: proc(data: rawptr) -> bool {
	c := (^Connection_Job)(data).owner
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	return c.cancelled
}

@(private)
connection_enter_mode :: proc(data: rawptr, cancelling: bool) -> bool {
	job := (^Connection_Job)(data)
	c := job.owner
	profile := &job.input.profile
	root, ok := screenprofiles.root(c.home, job.root[:])
	if !ok || !lc.selection_guard_open(&job.guard, root, profile.revision, lc.name_string(&profile.name), profile.generation) {return false}
	sync.mutex_lock(&c.mutex)
	if !c.closed && !c.detached && (cancelling || !c.cancelled) && c.job.input.id == job.input.id {return true}
	sync.mutex_unlock(&c.mutex)
	lc.selection_guard_close(&job.guard)
	return false
}

@(private)
connection_enter :: proc(data: rawptr) -> bool {return connection_enter_mode(data, false)}

@(private)
connection_enter_cancel :: proc(data: rawptr) -> bool {return connection_enter_mode(data, true)}

@(private)
connection_leave :: proc(data: rawptr) {
	job := (^Connection_Job)(data)
	sync.mutex_unlock(&job.owner.mutex)
	lc.selection_guard_close(&job.guard)
}

@(private)
connection_show_code :: proc(data: rawptr, code: [8]u8, deadline: time.Tick) {
	job := (^Connection_Job)(data)
	c := job.owner
	if !connection_enter(data) {return}
	c.view.phase, c.view.code, c.deadline = .Device, code, deadline
	connection_leave(data)
	connection_notify(c)
}

@(private)
connection_ask_passkey :: proc(data: rawptr, request: ^sc.Passkey_Request, out: ^sc.Assertion) -> sc.Error {
	job := (^Connection_Job)(data)
	c := job.owner
	if !connection_enter(data) {return .Stale}
	c.view.phase, c.passkey = .Passkey, request^
	c.assertion_ready = false
	connection_leave(data)
	connection_notify(c)
	for {
		{
			sync.mutex_lock(&c.mutex)
			defer sync.mutex_unlock(&c.mutex)
			if c.cancelled || c.detached || c.closed {return .Stale}
			if time.tick_diff(time.tick_now(), request.deadline) <= 0 {return .Denied}
			if c.assertion_ready {
				err := c.passkey_result
				if err == .None {out^ = c.assertion}
				mem.zero_explicit(&c.assertion, size_of(c.assertion))
				mem.zero_explicit(&c.passkey, size_of(c.passkey))
				c.assertion_ready = false
				c.view.phase = .Working
				return err
			}
		}
		time.sleep(25 * time.Millisecond)
	}
}

@(private)
connection_passkey_offer :: proc(c: ^Connections, id: u64, out: ^sc.Passkey_Request) -> bool {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.closed || c.detached || c.cancelled || c.view.phase != .Passkey ||
	   c.view.serial != id || c.assertion_ready || time.tick_diff(time.tick_now(), c.passkey.deadline) <= 0 {return false}
	out^ = c.passkey
	return true
}

@(private)
connection_passkey_answer :: proc(c: ^Connections, id: u64, err: sc.Error, assertion: ^sc.Assertion) {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.closed || c.detached || c.cancelled || c.view.phase != .Passkey ||
	   c.view.serial != id || c.assertion_ready || time.tick_diff(time.tick_now(), c.passkey.deadline) <= 0 {return}
	if err == .None && assertion != nil {c.assertion = assertion^}
	c.passkey_result, c.assertion_ready = err, true
}

@(private)
connection_request :: proc(input: ^Connection_Intent, buf: []u8) -> (sc.Request, sc.Error) {
	base: [approot.MAX_PATH]u8
	root, found := lc.data_root(&input.profile.locator, base[:])
	if !found {return {}, .Stale}
	name := lc.locator_name(&input.profile.locator)
	if len(root) + 1 + len(name) > len(buf) {return {}, .Usage}
	n := copy(buf, root)
	n += copy(buf[n:], "/")
	n += copy(buf[n:], name)
	form := &input.form
	r := sc.Request{profile = string(buf[:n]), user = field_text(form, .User)}
	switch input.op {
	case .Device, .Passkey: r.verb = .Enroll
	case .Direct: r.verb = .Status
	case .Save: r.verb = .Save
	case .List: r.verb = .List
	case .Show: r.verb = .Show
	case .Use: r.verb = .Use
	case .Selected: r.verb, r.selector = .Status, .Selected
	case .Remove: r.verb = .Remove
	}
	if input.op == .Device || input.op == .Passkey || input.op == .Direct || input.op == .Save {
		d, err := sc.direct_from_fields(field_text(form, .Managed), field_text(form, .Instance),
			field_text(form, .Generation), field_text(form, .Reference), field_text(form, .Run))
		if err != .None {return {}, err}
		r.direct = d
	}
	if r.verb == .Enroll && !sc.peer_fields(&r, field_text(form, .Auth), field_text(form, .Service_PID), field_text(form, .Auth_PID), r.user) {
		return {}, .Usage
	}
	if r.verb == .Save || r.verb == .Show || r.verb == .Use || r.verb == .Remove {
		binding, ok := sc.name_from_text(field_text(form, .Name))
		if !ok {return {}, .Usage}
		r.name = binding
	}
	return r, .None
}

@(private)
connection_execute :: proc(job: ^Connection_Job) -> sc.Enroll_Result {
	path: [approot.MAX_PATH]u8
	r, issue := connection_request(&job.input, path[:])
	if issue != .None {return {error = issue}}
	origin := field_text(&job.input.form, .Origin)
	live := sc.Live{
		data = job, current = connection_current, cancelled = connection_cancelled,
		enter = connection_enter, leave = connection_leave, enter_cancel = connection_enter_cancel,
	}
	if r.verb == .Enroll {
		method := sc.Enrollment.Device if job.input.op == .Device else sc.Enrollment.Passkey
		return sc.native_enroll(r, origin, method, live, {job, connection_show_code, connection_ask_passkey})
	}
	result: sc.Result
	expected: ^sc.Result
	if r.verb == .Use || r.verb == .Save || r.verb == .Remove || r.verb == .Show ||
	   job.input.op == .Selected {expected = &job.input.expected}
	err := sc.native_remote(r, origin, live, &result, expected)
	return {error = err, result = result}
}

@(private)
connection_after_mutation :: proc(job: ^Connection_Job, result: ^sc.Enroll_Result, out: ^sc.Result) {
	if result.error != .None || (job.input.op != .Save && job.input.op != .Use && job.input.op != .Remove) {return}
	path: [approot.MAX_PATH]u8
	request, err := connection_request(&job.input, path[:])
	if err == .None {
		live := sc.Live{
			data = job, current = connection_current, cancelled = connection_cancelled,
			enter = connection_enter, leave = connection_leave, enter_cancel = connection_enter_cancel,
		}
		request.verb = .List
		err = sc.native_remote(request, "", live, out)
	}
	if err != .None || result.result.revision != out.revision {
		out^ = {}
		result.error = .Stale
		result.result = {}
	}
}

@(private)
connection_work :: proc(job: ^Connection_Job) {
	c := job.owner
	result := connection_execute(job)
	updated: sc.Result
	connection_after_mutation(job, &result, &updated)
	profile_current := connection_profile_current(c, &job.input.profile)
	{
		sync.mutex_lock(&c.mutex)
		defer sync.mutex_unlock(&c.mutex)
		mem.zero_explicit(&c.assertion, size_of(c.assertion))
		mem.zero_explicit(&c.passkey, size_of(c.passkey))
		if c.detached || c.closed || !profile_current {
			c.view = {}
		} else {
			c.view.phase, c.view.code = .Done, {}
			c.view.error = .Stale if c.cancelled else result.error
			c.view.cleanup = result.cleanup
			if !c.cancelled && result.error == .None {
				#partial switch job.input.op {
				case .List:
					c.view.index = result.result
				case .Save, .Use, .Remove:
					c.view.index = updated
					c.view.detail = result.result
				case:
					c.view.detail = result.result
				}
			} else if result.error == .Stale {
				c.view.index = {}
			}
		}
		mem.zero_explicit(&job.input.form, size_of(job.input.form))
	}
	connection_notify(c)
}

// Worker handle is used only by the hub source or after it has joined.
@(private)
connection_reap :: proc(c: ^Connections) {
	if c.worker == nil || !thread.is_done(c.worker) {return}
	thread.destroy(c.worker)
	sync.mutex_lock(&c.mutex)
	c.worker = nil
	mem.zero_explicit(&c.job, size_of(c.job))
	sync.mutex_unlock(&c.mutex)
}

@(private)
connection_snapshot :: proc(c: ^Connections, profile: Connection_Profile) -> Connection_View {
	if c == nil {return {}}
	connection_reap(c)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.view.profile != profile {
		c.cancelled, c.detached = true, true
		c.view = {}
	}
	out := c.view
	out.profile, out.available = profile, profile.available
	if out.phase == .Device {out.seconds = max(0, int(time.tick_diff(time.tick_now(), c.deadline) / time.Second))}
	return out
}

@(private)
connection_dispatch :: proc(c: ^Connections, action: appmodel.Action, stamp: u64, profile: Connection_Profile) -> Code {
	if c == nil || action.value_n != size_of(u64) {return .Refused}
	// The action carries only an opaque single-use handle.
	id: u64
	value := action.value
	copy(mem.ptr_to_bytes(&id), value[:size_of(u64)])
	connection_reap(c)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if id == 0 || c.slot.id != id {return .Stale}
	defer mem.zero_explicit(&c.slot, size_of(c.slot))
	input := &c.slot
	index, opened := screenfence.key_open(action.key, stamp, len(Connection_Op))
	if !opened || index != int(input.op) || action.key != input.key || input.profile != profile ||
	   c.closed || c.worker != nil || !connection_profile_current(c, &input.profile) {return .Stale}
	old_index := c.view.index
	c.view = {serial = id, op = input.op, profile = input.profile, phase = .Working}
	if input.op != .List {c.view.index = old_index}
	c.cancelled, c.detached = false, false
	c.job = {owner = c, input = input^}
	// lifetime: c owns the stable job. Reap and close join the worker before clearing it.
	c.worker = thread.create_and_start_with_poly_data(&c.job, connection_work)
	if c.worker == nil {
		mem.zero_explicit(&c.job, size_of(c.job))
		c.view.phase, c.view.error = .Done, .Unavailable
		return .Failed
	}
	return .Done
}
