#+build darwin
package instances_screen

import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
import approot "../../approot"
import rs "../../runstate"
import app "../../appmodel"
import service "../../appservice"
import execution "../../instanceexecution"
import local "../../instanceexecution/local"
import jobs "../../desktopjobs"
import instances "../../instances"

DESKTOP_HISTORY_LIMIT :: 100 + execution.MAX_CONCURRENT

Desktop_Data :: struct {
	stamp: app.Desktop_Stamp,
	generation, preview_id: u64,
	binding: app.Desktop_Instance,
	history: [DESKTOP_HISTORY_LIMIT]execution.Record,
	count: int,
	active: bool,
	review: local.Review,
	problem: app.Problem,
}

@(private)
Desktop_Reader :: struct {
	runtime: ^app.Desktop_Runtime, // lifetime: borrowed from Env until Source close
	hub: ^app.Hub,                // lifetime: borrowed from the enclosing service
	published: Desktop_Data,
	preview_id, sequence: u64,
	offer: u64,
	offer_key: app.Desktop_Key,
	models: [32]u8,
	requested_mode: app.Desktop_Mode,
	review: local.Review,
	problem: app.Problem,
	payload: []u8, // private owned input, wiped after confirmation or invalidation
}

DESKTOP_PREVIEW_RUN :: u8(20)
DESKTOP_PREVIEW_CONCURRENT :: u8(21)
DESKTOP_PREVIEW_RELOAD :: u8(22)
DESKTOP_AUTHORIZE :: u8(23)
DESKTOP_STOP_SESSION :: u8(24)
DESKTOP_OPEN_SESSION :: u8(25)
DESKTOP_DISMISS :: u8(26)

@(private)
desktop_review_clear :: proc(d: ^Desktop_Reader, allocator: mem.Allocator) {
	if d.runtime != nil {jobs.offer_invalidate((^jobs.Jobs)(d.runtime.jobs), d.offer, d.offer_key)}
	d.offer, d.offer_key = 0, {}
	if len(d.payload) > 0 {
		mem.zero_explicit(raw_data(d.payload), len(d.payload))
		delete(d.payload, allocator)
	}
	d.payload = nil
	d.requested_mode, d.review, d.preview_id = .None, {}, 0
}

@(private)
desktop_changed :: proc(r: ^Reader) -> bool {
	d := &r.desktop
	return d.preview_id != d.published.preview_id || d.problem != d.published.problem ||
		(d.published.generation != 0 && app.desktop_observe(d.runtime) != d.published.stamp)
}

@(private)
make_desktop_data :: proc(r: ^Reader, view: ^instances.View, root: instances.Root_Pin, profile: ^instances.Text, want: ^Want) -> (Desktop_Data, bool) {
	d := &r.desktop
	stamp := app.desktop_observe(d.runtime)
	if !service.desktop_stamp_valid(stamp) || root.inode == 0 || !view.found ||
	   r.observed.state == .Busy || r.observed.catalog.revision != stamp.catalog_revision ||
	   !desktop_app_root(r.home, stamp.root) ||
	   string(stamp.profile[:stamp.profile_n]) != instances.text_string(profile) {
		desktop_review_clear(d, r.allocator)
		d.problem = {}
		return {}, true
	}
	item := &view.items[view.selected]
	p, pk := app.desktop_text(instances.text_string(profile))
	id, ik := app.desktop_text(instances.text_string(&want.identity))
	if !pk || !ik {return {}, false}
	b := app.Desktop_Instance{
		root = {root.device, root.inode}, profile = p, identity = id, scope = app.Desktop_Scope(want.scope),
		revision = item.revision, birth = {item.binding.revision, item.binding.instance},
	}
	buffer: [PATH_MAX]u8
	path, path_ok := folder_path(buffer[:], r.home, "")
	if !path_ok {return {}, false}
	pin := root
	t := instances.Target{path, app.desktop_string(&b.profile), instances.Scope(b.scope)}
	call := Selection_Call{binding = &b}
	why := instances.execution_transact(t, app.desktop_string(&b.identity), false, &pin, &call, visit_selection, r.allocator)
	if why != .None || !call.found {return {}, false}
	out := Desktop_Data{stamp = stamp, generation = d.published.generation, binding = b}
	#reverse for &item in view.history {
		out.active = out.active || execution.active(item.record.phase)
		if out.count == len(out.history) {continue}
		out.history[out.count] = item.record
		out.count += 1
	}
	if out.generation == 0 || out.binding != d.published.binding || out.stamp != d.published.stamp ||
	   out.history != d.published.history {
		desktop_review_clear(d, r.allocator)
		d.problem = {}
		if d.sequence >= (u64(1) << 56) - 1 {return {}, false}
		d.sequence += 1
		out.generation = d.sequence
	}
	out.preview_id, out.review, out.problem = d.preview_id, d.review, d.problem
	return out, true
}

@(private)
Selection_Call :: struct {
	binding: ^app.Desktop_Instance, // lifetime: one transaction
	found: bool,
}

@(private)
visit_selection :: proc(ctx: rawptr, p: ^instances.Key_View) -> instances.Change {
	call := (^Selection_Call)(ctx)
	b := call.binding
	if !p.live || p.row.revision != b.revision || p.row.binding.revision != b.birth.revision ||
	   p.row.binding.instance != b.birth.instance {return {}}
	call.found = true
	b.selected, b.selection_revision = p.selection.present, p.selection.revision
	b.digests = {p.selection.digests.revision, p.selection.digests.instance}
	return {}
}

session_reference :: proc(data: ^Desktop_Data, ordinal: u64) -> (app.Instance_Run, bool) {
	if ordinal == 0 || ordinal > u64(data.count) {return {}, false}
	row := data.history[ordinal-1]
	binding := data.binding
	binding.revision, binding.selection_revision, binding.selected = row.revision, row.revision, true
	binding.digests = {row.selected.revision, row.selected.instance}
	ref := app.Instance_Run{binding, row.session}
	return ref, app.run_reference_valid(app.Run_Reference(ref))
}

// Each token is terminated by NUL. Empty argv has no input slot. No path or
// model is parsed as shell text. The resulting strings borrow input.
decode_operands :: proc(input: []u8, out: ^[local.GRANT_TOKENS]string) -> ([]string, bool) {
	start, count := 0, 0
	for byte, i in input {
		if byte != 0 {continue}
		if i == start || i - start > 1023 || count == len(out) {return nil, false}
		out[count] = string(input[start:i])
		start, count = i + 1, count + 1
	}
	return out[:count], start == len(input)
}

@(private)
Desktop_Launch_Call :: struct {
	runtime: ^app.Desktop_Runtime,
	admission: app.Desktop_Admission,
	request: app.Desktop_Generation_Request,
	stop: ^service.Signal,
	out: app.Desktop_Outcome,
}

@(private)
launch_desktop :: proc(user: rawptr) -> bool {
	call := (^Desktop_Launch_Call)(user)
	runtime := call.runtime
	if runtime.managed {
		call.out = runtime.managed_launch(runtime.jobs, call.admission, call.request, call.stop)
	} else {
		call.out = runtime.launch(runtime.jobs, call.admission, call.stop)
	}
	return true
}

@(private)
desktop_refusal :: proc(why: string) -> app.Desktop_State {
	switch why {
	case "Stale", "NotFound": return .Stale
	case "Busy": return .Busy
	case "Indeterminate": return .Indeterminate
	}
	return .Refused
}

@(private)
source_desktop_act :: proc(state: rawptr, action: app.Action, stopped: ^service.Signal) -> app.Desktop_Outcome {
	r := (^Reader)(state)
	d := &r.desktop
	input := app.hub_take_desktop(d.hub, action)
	defer app.hub_release_desktop(d.hub, input)
	shot := &d.published
	key := action.desktop
	if !r.valid || shot.generation == 0 || key.stamp != shot.stamp || key.section_generation != shot.generation ||
	   key.stamp != app.desktop_observe(d.runtime) || !desktop_app_root(r.home, key.stamp.root) || !r.want.set ||
	   app.desktop_string(&shot.binding.identity) != instances.text_string(&r.want.identity) ||
	   shot.binding.scope != app.Desktop_Scope(r.want.scope) {
		return {state = .Stale}
	}
	buf: [PATH_MAX]u8
	root, ok := folder_path(buf[:], r.home, "")
	if !ok {return {state = .Refused}}
	if key.verb == DESKTOP_STOP_SESSION || key.verb == DESKTOP_OPEN_SESSION {
		return desktop_session_action(r, action, root, stopped)
	}
	if key.expected_revision != shot.binding.revision {return {state = .Stale}}
	target := local.Target{root = root, binding = shot.binding, home = r.home}
	switch key.verb {
	case DESKTOP_PREVIEW_RUN, DESKTOP_PREVIEW_CONCURRENT, DESKTOP_PREVIEW_RELOAD:
		if key.target != shot.generation {return {state = .Stale}}
		desktop_review_clear(d, r.allocator)
		d.problem = {}
		if !app.desktop_preview_allowed(d.runtime, key.stamp, stopped) {return {state = .Refused}}
		mode := app.Desktop_Mode.Instance_Run
		if key.verb == DESKTOP_PREVIEW_CONCURRENT {mode = .Instance_Concurrent}
		if key.verb == DESKTOP_PREVIEW_RELOAD {mode = .Instance_Reload}
		return desktop_preview(r, target, mode, input)
	case DESKTOP_AUTHORIZE:
		if key.target == 0 || key.target != d.preview_id || key.target != shot.preview_id {return {state = .Stale}}
		if d.runtime.jobs != nil && d.offer != 0 {
			if _, taken := jobs.offer_take((^jobs.Jobs)(d.runtime.jobs), d.offer, d.offer_key); !taken {
				desktop_review_clear(d, r.allocator)
				return {state = .Stale}
			}
		}
		return desktop_authorize(r, target, action, stopped)
	case DESKTOP_DISMISS:
		if key.target != d.preview_id {return {state = .Stale}}
		desktop_review_clear(d, r.allocator)
		d.problem = {}
		return {state = .Completed}
	}
	return {state = .Refused}
}

@(private)
desktop_preview :: proc(r: ^Reader, target: local.Target, mode: app.Desktop_Mode, input: []u8) -> app.Desktop_Outcome {
	d := &r.desktop
	slots: [local.GRANT_TOKENS]string
	operands, decoded := decode_operands(input, &slots)
	if !decoded {return {state = .Refused}}
	args: [40]string
	revision: [24]u8
	t := target
	tail := local.command_tail(&t, mode, operands, &args, &revision)
	review: local.Review
	if why := local.preview(t, mode, operands, tail, &review); why != "" {
		app.problem_set(&d.problem, why)
		return {state = desktop_refusal(why)}
	}
	if d.published.stamp != app.desktop_observe(d.runtime) || d.sequence >= (u64(1) << 56) - 1 {return {state = .Stale}}
	kept, err := make([]u8, len(input), r.allocator)
	if err != nil {return {state = .Refused}}
	copy(kept, input)
	d.sequence += 1
	d.preview_id, d.requested_mode, d.review, d.payload = d.sequence, mode, review, kept
	instance_offer(r, target.binding.identity)
	return {state = .Committed}
}

@(private)
desktop_authorize :: proc(r: ^Reader, target: local.Target, action: app.Action, stopped: ^service.Signal) -> app.Desktop_Outcome {
	d := &r.desktop
	runtime := d.runtime
	mode := d.review.choice.mode
	defer desktop_review_clear(d, r.allocator)
	if runtime == nil || runtime.selection == nil {return {state = .Refused}}
	if runtime.managed {
		if !app.desktop_managed_ready(runtime) {return {state = .Refused}}
	} else if runtime.launch == nil {return {state = .Refused}}
	slots: [local.GRANT_TOKENS]string
	operands, decoded := decode_operands(d.payload, &slots)
	if !decoded {return {state = .Refused}}
	args: [40]string
	revision: [24]u8
	t := target
	tail := local.command_tail(&t, mode, operands, &args, &revision)
	checked: local.Review
	if why := local.preview(t, mode, operands, tail, &checked); why != "" {
		app.problem_set(&d.problem, why)
		return {state = desktop_refusal(why)}
	}
	// A candidate mode must validate on its own. Consent still belongs to
	// the original request, even when two modes produce the same argv.
	if mode != d.requested_mode {
		tail = local.command_tail(&t, d.requested_mode, operands, &args, &revision)
		if local.preview(t, d.requested_mode, operands, tail, &checked) != "" {return {state = .Stale}}
	}
	if checked != d.review {return {state = .Stale}}
	call := Desktop_Launch_Call{
		runtime = runtime, stop = stopped,
		admission = {ticket = action.ticket, key = action.desktop, choice = checked.choice, args = tail,
			catalog_config_fd = -1, catalog_store_fd = -1},
	}
	defer if call.request != {} {runtime.managed_abandon(runtime.jobs, call.request)}
	if runtime.managed {
		selected: bool
		call.request, selected = runtime.managed_select(runtime.jobs, checked.choice.mode, action.desktop.stamp, stopped)
		if !selected || !app.desktop_generation_request_valid(call.request) {return {state = .Refused}}
		if stopped != nil && service.signal_stopped(stopped) {return {state = .Stale}}
	}
	if !runtime.selection(runtime.owner, action.desktop.stamp, &call, launch_desktop) {return {state = .Stale}}
	r.valid = false
	return call.out
}

@(private)
desktop_session_action :: proc(r: ^Reader, action: app.Action, root: string, stopped: ^service.Signal) -> app.Desktop_Outcome {
	key := action.desktop
	ref, ok := session_reference(&r.desktop.published, key.target)
	if !ok || key.expected_revision != ref.binding.revision {return {state = .Stale}}
	arena := virtual.arena_allocator(&r.scratch)
	defer free_all(arena)
	run := app.Run_Reference(ref)
	if key.verb == DESKTOP_OPEN_SESSION {
		_, status := local.observe_session(root, ref, nil, nil, arena)
		#partial switch status {
		case .Ready: return {state = .Committed, run = run}
		case .Pending: return {state = .Pending}
		case .Stale: return {state = .Stale}
		case: return {state = .Indeterminate}
		}
	}
	rt := r.desktop.runtime
	if rt.selection == nil {return {state = .Refused}}
	r.valid = false
	call := Desktop_Stop_Call{root = root, run = ref, allocator = arena, stopped = stopped}
	if !rt.selection(rt.owner, key.stamp, &call, request_desktop_stop) {return {state = .Stale}}
	#partial switch call.state {
	case .Requested: return {state = .Requested, run = run}
	case .Settled: return {state = .Completed, run = run}
	case .Stale: return {state = .Stale}
	case .Busy: return {state = .Busy}
	case: return {state = .Indeterminate}
	}
}

@(private)
desktop_app_root :: proc(home: string, pin: app.Desktop_Pin) -> bool {
	fd, state, _ := approot.open_explained(home, .App, false)
	if state != .Ready {return false}
	st: posix.stat_t
	ok := posix.fstat(posix.FD(fd), &st) == .OK && pin == (app.Desktop_Pin{u64(u32(st.st_dev)), u64(st.st_ino)})
	return posix.close(posix.FD(fd)) == .OK && ok
}

@(private)
desktop_reconcile :: proc(r: ^Reader, stopped: ^service.Signal) {
	d := &r.desktop.published
	if !d.active || d.generation == 0 || d.stamp != app.desktop_observe(r.desktop.runtime) ||
	   r.observed.state == .Busy || d.stamp.catalog_revision != r.observed.catalog.revision ||
	   !desktop_app_root(r.home, d.stamp.root) {return}
	buf: [PATH_MAX]u8
	root, ok := folder_path(buf[:], r.home, "")
	if !ok {return}
	arena := virtual.arena_allocator(&r.scratch)
	for row, i in d.history[:d.count] {
		if stopped != nil && service.signal_stopped(stopped) {return}
		if !execution.active(row.phase) {continue}
		ref, valid := session_reference(d, u64(i+1))
		if !valid {continue}
		terminal := false
		probe :: proc(user: rawptr, fd: i32, view: ^local.Session_View) -> bool {
			(^bool)(user)^ = view.receipt.terminal.cause != rs.Cause.None
			return true
		}
		_, observed := local.observe_session(root, ref, probe, &terminal, arena)
		if observed == .Ready && terminal {_, _ = local.reconcile_session(root, ref, arena)}
		free_all(arena)
	}
}

@(private)
Desktop_Stop_Call :: struct {
	root: string, // lifetime: borrowed through the selection callback
	run: app.Instance_Run,
	allocator: mem.Allocator,
	stopped: ^service.Signal,
	state: local.Session_State,
}

@(private)
request_desktop_stop :: proc(user: rawptr) -> bool {
	call := (^Desktop_Stop_Call)(user)
	if call.stopped != nil && service.signal_stopped(call.stopped) {return false}
	call.state = local.request_session_stop(call.root, call.run, call.allocator)
	return true
}

@(private)
instance_offer :: proc(r: ^Reader, identity: app.Desktop_Text) {
	d := &r.desktop
	if d.runtime == nil || d.runtime.jobs == nil || d.review.choice.mode == .Instance_Reload {return}
	full := false
	for &row in d.review.access[:d.review.count] {full = full || row.access.level == .Danger_Full_Access}
	key := desktop_key(&d.published, DESKTOP_AUTHORIZE, d.preview_id, d.published.binding.revision)
	d.offer_key = key
	d.offer, _ = jobs.offer_publish((^jobs.Jobs)(d.runtime.jobs), {
		view = {key = key, mode = d.review.choice.mode, source = ID, target = identity,
			max_steps = d.review.steps, deadline_ms = d.review.deadline_ms, full_access = full},
		user = r, start = start_instance_offer,
	})
}

@(private)
start_instance_offer :: proc(user: rawptr, ticket: u64, key: app.Desktop_Key, stop: ^service.Signal) -> app.Desktop_Outcome {
	r := (^Reader)(user)
	if r.desktop.offer_key != key || r.desktop.offer == 0 {return {state = .Stale}}
	r.desktop.offer = 0
	return source_desktop_act(r, {ticket = ticket, desktop = key, selection = key.stamp}, stop)
}
