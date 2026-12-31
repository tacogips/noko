package appmodel

import appservice "../appservice"
import "core:mem"
import "core:sync"

Desktop_Stamp :: appservice.Desktop_Stamp
Desktop_Pin :: appservice.Desktop_Pin

Desktop_Text :: struct {bytes: [128]u8, n: u8}

desktop_text :: proc(s: string) -> (t: Desktop_Text, ok: bool) {
	if len(s) == 0 || len(s) > len(t.bytes) {return {}, false}
	for c in transmute([]u8)s {
		if c == 0 {return {}, false}
	}
	t.n = u8(copy(t.bytes[:], s))
	return t, true
}

desktop_string :: proc(t: ^Desktop_Text) -> string {
	return string(t.bytes[:t.n]) if int(t.n) <= len(t.bytes) else ""
}

Desktop_Digests :: struct {revision, instance: [32]u8}
Desktop_Scope :: enum u8 {User, Project}

Desktop_Instance :: struct {
	root: Desktop_Pin,
	profile, identity: Desktop_Text,
	scope: Desktop_Scope,
	revision, selection_revision: u64,
	selected: bool,
	birth, digests: Desktop_Digests,
}

Desktop_Catalog :: struct {
	root, config: Desktop_Pin,
	authority: [16]u8,
	id: Desktop_Text,
	sequence: i64,
	digests: Desktop_Digests,
}

Default_Run :: struct {number: u64}
Instance_Run :: struct {binding: Desktop_Instance, session: u64}
Run_Reference :: union {Default_Run, Instance_Run}

run_reference_valid :: proc(ref: Run_Reference) -> bool {
	switch r in ref {
	case Default_Run:
		return r.number > 0
	case Instance_Run:
		b := r.binding
		return r.session > 0 && r.session <= u64(max(i64)) && b.root.inode != 0 &&
			b.birth.revision != {} && b.birth.instance != {} && b.revision > 0 && b.selected && b.selection_revision > 0 &&
			b.digests.revision != {} && b.digests.instance != {} &&
			(b.scope == .User || b.scope == .Project) && desktop_string(&b.profile) != "" && desktop_string(&b.identity) != ""
	}
	return false
}

Desktop_Mode :: enum u8 {None, Catalog_Run, Instance_Run, Instance_Concurrent, Instance_Reload}

Desktop_Choice :: struct {
	mode: Desktop_Mode,
	catalog: Desktop_Catalog,
	instance: Desktop_Instance,
	next_session: u64,
	active_sessions: [3]u64,
	active_count: u8,
	// Commitments to the exact preview, ordered argv and agent grant.
	preview, operation, grant: [32]u8,
}

Desktop_Key :: struct {
	stamp: Desktop_Stamp,
	section_generation: u64,
	verb: u8,
	target: u64, // exact source-owned key
	expected_revision: u64,
}

Desktop_State :: enum u8 {
	None, Refused, Stale, Busy, Pending, Requested, Committed, Completed, Cancelled, Failed, Indeterminate,
}

Desktop_Outcome :: struct {
	key: Desktop_Key,
	state: Desktop_State,
	run: Run_Reference,
}

// Both descriptors are borrowed through launch; only Catalog_Run uses them.
// Args contains the public command tail without the executable or private verb.
Desktop_Admission :: struct {
	ticket: u64,
	key: Desktop_Key,
	choice: Desktop_Choice,
	args: []string,
	catalog_config_fd, catalog_store_fd: i32,
	default_root: Desktop_Pin, // reserved default run directory, Catalog_Run only
}

// The caller already owns and consumes the single affirmative confirmation.
// The callback checks current facts and takes custody synchronously or refuses.
// Any data kept by it must be copied or duplicated before returning.
Desktop_Launch :: proc(user: rawptr, admission: Desktop_Admission, stop: ^appservice.Signal) -> Desktop_Outcome
Desktop_Stop :: proc(user: rawptr, ticket: u64, key: Desktop_Key) -> Desktop_Outcome

Desktop_Generation_Request :: struct {session: [32]u8, serial: u64}

// Selection serializes Source-side admission with local profile writes.
// The callback must be short and cannot call Selection again or wait for UI.
Desktop_Commit :: appservice.Desktop_Commit
Desktop_Runtime :: struct {
	owner, jobs: rawptr,
	observe: proc(owner: rawptr) -> Desktop_Stamp, // cached, thread safe, no I/O
	selection: proc(owner: rawptr, stamp: Desktop_Stamp, user: rawptr, commit: Desktop_Commit) -> bool,
	change: proc(owner, user: rawptr, change: Desktop_Commit) -> bool,
	launch: Desktop_Launch,
	stop: Desktop_Stop,
	// Managed callbacks borrow jobs through the synchronous Source action.
	// Preflight, select and before_reserve may inspect installed state. Call
	// them outside the selection commit. Abandon releases an unpublished
	// request and is safe after launch has transferred custody to Jobs.
	managed: bool,
	managed_preflight: proc(user: rawptr, stamp: Desktop_Stamp, stop: ^appservice.Signal) -> bool,
	managed_select: proc(user: rawptr, mode: Desktop_Mode, stamp: Desktop_Stamp, stop: ^appservice.Signal) -> (Desktop_Generation_Request, bool),
	managed_before_reserve: proc(user: rawptr, request: Desktop_Generation_Request, stop: ^appservice.Signal) -> bool,
	managed_launch: proc(user: rawptr, admission: Desktop_Admission, request: Desktop_Generation_Request, stop: ^appservice.Signal) -> Desktop_Outcome,
	managed_abandon: proc(user: rawptr, request: Desktop_Generation_Request),
}

desktop_managed_ready :: proc(runtime: ^Desktop_Runtime) -> bool {
	return runtime != nil && runtime.managed && runtime.jobs != nil &&
	       runtime.managed_preflight != nil && runtime.managed_select != nil &&
	       runtime.managed_before_reserve != nil && runtime.managed_launch != nil && runtime.managed_abandon != nil
}

// Callback wiring only. Admission still checks the current selection and stop signal.
desktop_launch_ready :: proc(runtime: ^Desktop_Runtime) -> bool {
	if runtime == nil {return false}
	if runtime.managed {return desktop_managed_ready(runtime)}
	return runtime.launch != nil
}

desktop_generation_request_valid :: proc(request: Desktop_Generation_Request) -> bool {
	return request.session != {} && request.serial != 0
}

// Preview checks do not obtain a request or grant authority to launch.
desktop_preview_allowed :: proc(runtime: ^Desktop_Runtime, stamp: Desktop_Stamp, stop: ^appservice.Signal) -> bool {
	if runtime == nil {return false}
	if !runtime.managed {return true}
	return desktop_managed_ready(runtime) && runtime.managed_preflight(runtime.jobs, stamp, stop) &&
	       desktop_observe(runtime) == stamp && (stop == nil || !appservice.signal_stopped(stop))
}

desktop_observe :: proc(runtime: ^Desktop_Runtime) -> Desktop_Stamp {
	if runtime == nil || runtime.observe == nil {return {}}
	return runtime.observe(runtime.owner)
}

DESKTOP_INPUT_MAX :: AUTHOR_INPUT_MAX

@(private)
Desktop_Input :: struct {action: Action, data: []u8}

@(private)
desktop_input_clear :: proc(h: ^Hub) {
	hub_release_desktop(h, h.desktop_input.data)
	h.desktop_input = {}
}

hub_post_desktop :: proc(h: ^Hub, section: int, key: Desktop_Key, value: []u8 = nil, input: []u8 = nil) -> (ticket: u64, ok: bool) {
	if h == nil || section < 0 || section >= h.count ||
	   h.sources[section].desktop_act == nil || !appservice.desktop_stamp_valid(key.stamp) ||
	   key.stamp != desktop_observe(h.env.desktop) || key.section_generation == 0 ||
	   len(value) > ACTION_VALUE_MAX || len(input) > DESKTOP_INPUT_MAX {return 0, false}
	{
		sync.mutex_lock(&h.mutex)
		defer sync.mutex_unlock(&h.mutex)
		if h.stopped || h.next_ticket == max(u64) || key.stamp != desktop_observe(h.env.desktop) ||
		   h.queued + h.running + h.outcome_count >= h.room ||
		   (len(input) != 0 && h.desktop_input.data != nil) {return 0, false}
		action := Action{ticket = h.next_ticket + 1, section = section, verb = key.verb, key = key.target, desktop = key, selection = key.stamp}
		action.value_n = u8(copy(action.value[:], value))
		if len(input) != 0 {
			data, err := make([]u8, len(input), h.allocator)
			if err != nil {return 0, false}
			copy(data, input)
			h.desktop_input = {action, data}
		}
		h.next_ticket = action.ticket
		ticket = action.ticket
		h.queue[(h.queue_first + h.queued) % MAX_ACTIONS] = action
		h.queued += 1
	}
	appservice.signal_notify(&h.signal)
	return ticket, true
}

// Must be called by the running Source. Ownership moves once, and the Source
// releases it even on refusal. The hub otherwise wipes it on finish or stop.
hub_take_desktop :: proc(h: ^Hub, action: Action) -> []u8 {
	if h == nil || action.ticket == 0 || action.desktop.stamp != desktop_observe(h.env.desktop) {return nil}
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.desktop_input.action != action || h.desktop_running != action.ticket ||
	   action.desktop.stamp != desktop_observe(h.env.desktop) {return nil}
	data := h.desktop_input.data
	h.desktop_input = {}
	return data
}

hub_release_desktop :: proc(h: ^Hub, data: []u8) {
	if len(data) == 0 {return}
	mem.zero_explicit(raw_data(data), len(data))
	delete(data, h.allocator)
}

// The shell calls this as soon as it observes retirement. An input that
// already moved belongs to its Source, which still has to check admission.
hub_invalidate_selection :: proc(h: ^Hub) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	stamp := desktop_observe(h.env.desktop)
	if h.desktop_input.action.selection != stamp {desktop_input_clear(h)}
	if h.author_input.action.selection != stamp {author_input_clear(h)}
}
