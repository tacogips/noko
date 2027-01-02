#+build darwin
package flows_screen

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:strconv"

import appmodel "../../appmodel"
import appservice "../../appservice"
import jobs "../../desktopjobs"
import catalog "../../catalog"
import fp "../../flowplan"
import ph "../../planhost"

@(private)
Desktop_Verb :: enum u8 {
	Load_Inputs = 32,
	Preview_File,
	Preview_Revision,
	Publish,
	Preview_Activation,
	Activate,
	Preview_Run,
	Authorize,
	Discard,
	Recheck,
	Agent_Choices,
}

@(private)
Review_Kind :: enum u8 {None, Registration, Activation, Run}

@(private)
Catalog_Desktop_View :: struct {
	key: appmodel.Desktop_Key,
	kind: Review_Kind,
	state: appmodel.Desktop_State,
	target: appmodel.Desktop_Text,
	sequence, previous: i64,
	pair: appmodel.Desktop_Digests,
	steps, parameters, max_issues, max_width: u32,
	agents_needed, command_count, plugin_count, native_count: u32,
	declarations: [64]fp.Parameter_Name,
	declaration_count: int,
	inbound, bundle: bool,
	deadline_ms: u64,
	replace, agent, full_input_detail, inputs_saved: bool,
	unresolved: bool,
	access: [ph.MAX_NODES]Access_Row,
	executables: [3][32]u8,
	access_n: int,
	launch: appmodel.Desktop_State,
	timeline: appmodel.Run_Reference,
	run_stamp: appmodel.Desktop_Stamp,
	selected: u64,
	message: string, // static, never supplied by a plan or user input
	agents: []Catalog_Agent, // draft arena copy, no source values or paths
}

@(private)
Catalog_Desktop :: struct {
	view: Catalog_Desktop_View,
	clock: u64,
	offer: u64,
	offer_key: appmodel.Desktop_Key,
	run_ticket: u64,
	run_root: appmodel.Desktop_Pin,
	stamp: appmodel.Desktop_Stamp,
	inputs: Input_Editor,
	register: Registration,
	activation: appmodel.Desktop_Catalog,
	choice: appmodel.Desktop_Choice,
	grant: []u8,
	unresolved: bool,
	run: u64,
	run_choice: appmodel.Desktop_Catalog,
	run_stamp: appmodel.Desktop_Stamp,
	agents: []Catalog_Agent,
	agent_arena: virtual.Arena,
	agent_ready: bool,
}

@(private)
desktop_destroy :: proc(s: ^Source_State) {
	d := &s.desktop
	inputs_clear(&d.inputs, s.allocator)
	desktop_discard(s)
	if d.agent_ready {virtual.arena_destroy(&d.agent_arena)}
}

@(private)
desktop_discard :: proc(s: ^Source_State) {
	d := &s.desktop
	if s.env.desktop != nil {
		jobs.offer_invalidate((^jobs.Jobs)(s.env.desktop.jobs), d.offer, d.offer_key)
	}
	d.offer, d.offer_key = 0, {}
	if len(d.grant) > 0 {
		mem.zero_explicit(raw_data(d.grant), len(d.grant))
		delete(d.grant, s.allocator)
	}
	d.grant, d.choice, d.activation = nil, {}, {}
	if !d.unresolved {d.register = {}}
	d.view.kind, d.view.access_n = .None, 0
	d.view.access = {}
}

@(private)
desktop_result :: proc(s: ^Source_State, state: appmodel.Desktop_State, message: string) -> appmodel.Desktop_Outcome {
	s.desktop.view.state = state
	s.desktop.view.unresolved = s.desktop.unresolved
	s.desktop.view.message = message
	s.reader.dirty = true
	return {state = state}
}

@(private)
desktop_refused :: proc(s: ^Source_State, e: catalog.Error) -> appmodel.Desktop_Outcome {
	#partial switch e {
	case .Busy, .In_Use: return desktop_result(s, .Busy, "The workflow catalog is busy. Review the selection again.")
	case .Conflict, .Invalid_Target, .Request_Conflict: return desktop_result(s, .Stale, "The source, inputs, or catalog changed. Review the selection again.")
	case .Unknown: return desktop_result(s, .Indeterminate, "Publication is unresolved. Check the receipt before trying again.")
	case .Invalid_Input_File: return desktop_result(s, .Refused, "Choose a complete regular workflow file without links.")
	}
	return desktop_result(s, .Refused, "The catalog refused this selection. Check the workflow, inputs and permissions.")
}

@(private)
desktop_row :: proc(r: ^Reader, key: appmodel.Desktop_Key) -> (^Workflow, bool) {
	part := &r.parts[.Workflows]
	if part.bundle == nil || key.target == 0 {return nil, false}
	at := index_of(r, key.target)
	if at < 0 {return nil, false}
	row := &part.bundle.workflows[at]
	return row, row.sequence > 0 && u64(row.sequence) == key.expected_revision
}

@(private)
desktop_select_registered :: proc(s: ^Source_State, seq: i64) {
	d := &s.desktop
	key := key_of(s.reader, 'w', appmodel.desktop_string(&d.register.target))
	d.view.selected = key
	d.view.sequence = seq
	s.reader.wanted, s.reader.desktop_target, s.reader.desktop_sequence = key, key, u64(seq)
	s.reader.desktop_inputs = &d.inputs.set
	desktop_refresh(s.reader)
}

@(private)
desktop_refresh :: proc(r: ^Reader) {
	r.parts[.Workflows].stale, r.parts[.Workflows].retry_in = true, 0
	r.graph_stale, r.graph_retry, r.dirty = true, 0, true
}

@(private)
desktop_forget_inputs :: proc(s: ^Source_State) {
	inputs_clear(&s.desktop.inputs, s.allocator)
	s.desktop.view.full_input_detail = false
	s.reader.desktop_inputs = nil
	s.reader.desktop_target, s.reader.desktop_sequence = 0, 0
	s.reader.graph_stale, s.reader.graph_retry = true, 0
	s.reader.dirty = true
}

@(private)
desktop_inputs_loaded :: proc(s: ^Source_State, key: appmodel.Desktop_Key, data: []u8, a: mem.Allocator) -> appmodel.Desktop_Outcome {
	editor, valid := decode_inputs(data, s.allocator)
	if !valid {return desktop_result(s, .Refused, "These inputs exceed a limit or repeat a name.")}
	d := &s.desktop
	inputs_clear(&d.inputs, s.allocator)
	d.inputs = editor
	d.view.inputs_saved = true
	s.reader.desktop_inputs = &d.inputs.set
	s.reader.desktop_target, s.reader.desktop_sequence = key.target, key.expected_revision
	s.reader.graph_stale, s.reader.graph_retry = true, 0
	d.view.full_input_detail = false
	if row, ok := desktop_row(s.reader, key); ok {
		s.reader.wanted, s.reader.wanted_at = row.key, index_of(s.reader, row.key)
		def, problem := s.reader.store.definition_inputs(s.reader.store.user, row.id, row.sequence, ph.input_view(&d.inputs.set), a)
		if def.bytes != nil {
			mem.zero_slice(def.bytes)
			delete(def.bytes, a)
		}
		if problem != "" {return desktop_result(s, .Refused, "Inputs saved for this selection. The stored revision requires an exact match.")}
		d.view.full_input_detail = true
	}
	return desktop_result(s, .Completed, "Inputs reviewed.")
}

@(private)
desktop_preview_registration :: proc(s: ^Source_State, key: appmodel.Desktop_Key, verb: Desktop_Verb, data: []u8, a: mem.Allocator) -> appmodel.Desktop_Outcome {
	path, target, origin: string
	sequence: i64
	if verb == .Preview_File {
		first, tail, present := cut_field(string(data), 0)
		if !present || strings.index_byte(tail, 0) >= 0 {return desktop_refused(s, .Invalid_Input)}
		path, target = first, tail
	} else {
		row, current := desktop_row(s.reader, key)
		if !current {return desktop_refused(s, .Conflict)}
		first, tail, present := cut_field(string(data), 0)
		parsed, ok := strconv.parse_i64(first, 10)
		if !present || !ok || parsed <= 0 || !catalog.valid_id(tail) {return desktop_refused(s, .Invalid_Input)}
		origin, sequence, target = row.id, parsed, tail
	}
	registration, review, e := registration_preview(s, path, target, origin, sequence, false, a)
	if e == .Conflict && verb == .Preview_File && key.target != 0 {
		row, ok := desktop_row(s.reader, key)
		if ok && target != "" && row.id == target {
			registration, review, e = registration_preview(s, path, target, "", 0, true, a)
			if e == .None && registration.previous != row.sequence {e = .Conflict}
		}
	}
	if e != .None {return desktop_refused(s, e)}
	d := &s.desktop
	d.register = registration
	v := &d.view
	v.kind, v.target, v.previous = .Registration, registration.target, registration.previous
	v.sequence, v.replace = registration.previous+1, registration.intent == .Update
	v.pair = {review.digests.revision, review.digests.instance}
	v.steps, v.parameters, v.max_issues = review.view.step_count, review.parameters, review.view.max_issues
	v.agents_needed, v.command_count, v.plugin_count, v.native_count = review.agents, review.commands, review.plugins, review.natives
	v.declarations, v.declaration_count = review.declarations, review.declaration_count
	v.inbound, v.bundle = review.content == .Inbound_Worker, registration.bundled
	v.access_n = 0
	return desktop_result(s, .Pending, "Review the catalog edit, then confirm it.")
}

@(private)
Desktop_Commit_State :: struct {
	source: ^Source_State,
	c: ^Catalog,
	key: appmodel.Desktop_Key,
	stop: ^appservice.Signal,
	a: mem.Allocator,
	seq: i64,
	err: catalog.Error,
}

@(private)
publish_registration :: proc(user: rawptr) -> bool {
	x := (^Desktop_Commit_State)(user)
	if appservice.signal_stopped(x.stop) {return false}
	x.seq, x.err = registration_publish(x.source, &x.source.desktop.register, x.a)
	return true
}

@(private)
catalog_activation :: proc(s: ^Source_State, row: ^Workflow, key: appmodel.Desktop_Key, stop: ^appservice.Signal, confirmed: bool, a: mem.Allocator) -> appmodel.Desktop_Outcome {
	c: Catalog
	exists, problem := catalog_open(&s.native, &c, .Desktop, row.id, a)
	if !exists || problem != "" {return desktop_refused(s, .Busy)}
	d := &s.desktop
	loc := catalog_location(&c)
	head, present, _, e := catalog.registration_head(&c.owner, DESKTOP_READER, row.id, a)
	id, _ := appmodel.desktop_text(row.id)
	target := appmodel.Desktop_Catalog{root = loc.store, config = loc.config, authority = loc.authority, id = id, sequence = row.sequence}
	if e == .None && (!present || !head.user_owned || head.claimed || !head.live || head.key.sequence != row.sequence || !head.inactive) {e = .Conflict}
	if e == .None && confirmed {
		if target != d.activation {e = .Conflict} else {
			x := Desktop_Commit_State{source = s, c = &c, key = key, stop = stop, a = a}
			if !s.env.desktop.selection(s.env.desktop.owner, key.stamp, &x, commit_activation) {e = .Conflict} else {e = x.err}
		}
	}
	if c.owner.quarantined {e = .Unknown}
	if closing := catalog_close(&s.native, &c); closing != "" {e = .Unknown}
	if e != .None {return desktop_refused(s, e)}
	if confirmed {
		desktop_refresh(s.reader)
		return desktop_result(s, .Completed, "Workflow activated.")
	}
	d.activation = target
	d.view.kind, d.view.target, d.view.sequence = .Activation, target.id, target.sequence
	return desktop_result(s, .Pending, "Confirm activation of this exact revision.")
}

@(private)
commit_activation :: proc(user: rawptr) -> bool {
	x := (^Desktop_Commit_State)(user)
	if appservice.signal_stopped(x.stop) {return false}
	target := &x.source.desktop.activation
	id := appmodel.desktop_string(&target.id)
	expected := catalog.Snapshot{target.authority, id, target.sequence}
	_, x.err = catalog.set_activation(&x.c.owner, {principal = catalog.ACTIVATION_OWNER, activate = true}, {
		id = id, active = true, origin = expected, expected = expected,
		has_origin = true, has_expected = true, has_expected_active = true, expected_active = false,
	}, x.a)
	return true
}

@(private)
consume_launch :: proc(user: rawptr) -> bool {
	x := (^Desktop_Commit_State)(user)
	return !appservice.signal_stopped(x.stop)
}

@(private)
catalog_run_action :: proc(s: ^Source_State, row: ^Workflow, action: appmodel.Action, input: []u8,
	stop: ^appservice.Signal, confirmed: bool, a: mem.Allocator) -> appmodel.Desktop_Outcome {
	d := &s.desktop
	runtime := s.env.desktop
	if d.run != 0 && (d.view.launch == .Pending || d.view.launch == .Requested || d.view.launch == .Indeterminate) {
		return desktop_result(s, .Busy, "Wait for the previous run's durable journal.")
	}
	if runtime.managed && (!appmodel.desktop_managed_ready(runtime) ||
	   (!confirmed && !appmodel.desktop_preview_allowed(runtime, action.desktop.stamp, stop))) {
		return desktop_result(s, .Refused, "The installed app generation did not authorize this action.")
	}
	c: Catalog
	open, problem := catalog_open(&s.native, &c, .Desktop, row.id, a)
	if !open || problem != "" {return desktop_refused(s, .Busy)}
	defer if c.open {_ = catalog_close(&s.native, &c)}
	target := catalog.Snapshot{c.owner.root.authority, row.id, row.sequence}
	grant := d.grant if confirmed else input
	args, alloc_err := new(Launch_Args, a)
	if alloc_err != nil {return desktop_result(s, .Failed, NO_MEMORY)}
	defer {
		mem.zero_explicit(args, size_of(args^))
		free(args, a)
	}
	choice, review, ready := catalog_launch_prepare(s, action.desktop, &c, target, grant, args, u64(max(i64)), a)
	if !ready {
		if catalog_close(&s.native, &c) != "" {return desktop_refused(s, .Busy)}
		return desktop_result(s, .Refused, "This active revision and its exact inputs do not admit the requested launch.")
	}
	if !confirmed {
		if catalog_close(&s.native, &c) != "" {return desktop_refused(s, .Busy)}
		data, de := make([]u8, len(grant), s.allocator)
		if de != nil {return desktop_result(s, .Failed, NO_MEMORY)}
		copy(data, grant)
		d.grant, d.choice = data, choice
		review.key, review.kind = action.desktop, .Run
		review.timeline, review.launch, review.run_stamp = d.view.timeline, d.view.launch, d.view.run_stamp
		d.view = review
		catalog_offer(s)
		return desktop_result(s, .Pending, "Review the exact target, inputs and access, then authorize launch once.")
	}
	if choice != d.choice {
		if catalog_close(&s.native, &c) != "" {return desktop_refused(s, .Busy)}
		return desktop_refused(s, .Conflict)
	}
	request: appmodel.Desktop_Generation_Request
	defer if request != {} {runtime.managed_abandon(runtime.jobs, request)}
	if runtime.managed {
		selected: bool
		request, selected = runtime.managed_select(runtime.jobs, .Catalog_Run, action.desktop.stamp, stop)
		if !selected || !appmodel.desktop_generation_request_valid(request) {
			if catalog_close(&s.native, &c) != "" {return desktop_refused(s, .Busy)}
			return desktop_result(s, .Refused, "The installed app generation did not authorize this run.")
		}
	}
	x := Desktop_Commit_State{source = s, c = &c, key = action.desktop, stop = stop, a = a}
	if !runtime.selection(runtime.owner, action.desktop.stamp, &x, consume_launch) {
		if catalog_close(&s.native, &c) != "" {return desktop_refused(s, .Busy)}
		return desktop_refused(s, .Conflict)
	}
	d.view.kind = .None // Consume before handing off, even on failure.
	out, number := catalog_launch_send(s, action, &c, choice, request, grant, stop, a)
	if c.open && catalog_close(&s.native, &c) != "" {out.state = .Indeterminate}
	if number == 0 {return desktop_result(s, out.state, "Launch was not admitted.")}
	d.run, d.run_choice, d.run_stamp, d.run_ticket = number, choice.catalog, action.desktop.stamp, action.ticket
	d.view.run_stamp = d.run_stamp
	d.view.launch, d.view.timeline = out.state, nil
	#partial switch out.state {
	case .Committed, .Completed, .Cancelled: d.view.launch = .Pending
	case .None: d.view.launch = .Indeterminate
	}
	desktop_result(s, d.view.launch, "Waiting for the matching durable journal.")
	return {state = d.view.launch}
}

@(private)
same_desktop_selection :: proc(a, b: appmodel.Desktop_Key) -> bool {
	return a.stamp == b.stamp && a.section_generation == b.section_generation && a.target == b.target &&
		a.expected_revision == b.expected_revision
}

@(private)
source_desktop_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
	s := (^Source_State)(state)
	d := &s.desktop
	runtime := s.env.desktop
	hub := s.env.desktop_hub
	if runtime == nil || runtime.selection == nil || hub == nil {return {state = .Refused}}
	input := appmodel.hub_take_desktop(hub, action)
	defer appmodel.hub_release_desktop(hub, input)
	key := action.desktop
	if appmodel.desktop_observe(runtime) != key.stamp || (d.stamp == key.stamp && key.section_generation < d.clock) ||
	   appservice.signal_stopped(stop) {return {state = .Stale}}
	verb := Desktop_Verb(key.verb)
	guarded := verb == .Publish || verb == .Activate || verb == .Authorize
	if guarded && (!same_desktop_selection(key, d.view.key) || len(input) != 0) {return {state = .Stale}}
	consumes_run_review := verb == .Authorize && d.view.kind == .Run
	defer if consumes_run_review {desktop_discard(s)}
	if d.unresolved && verb != .Recheck {return {state = .Indeterminate}}
	if d.stamp != key.stamp {reset_desktop_stamp(s, key.stamp)}
	d.clock = key.section_generation
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return {state = .Failed}}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	context.allocator = a
	if !guarded && verb != .Recheck {
		desktop_discard(s)
		if s.reader.desktop_inputs != nil &&
		   (key.target != s.reader.desktop_target || key.expected_revision != s.reader.desktop_sequence) {
			desktop_forget_inputs(s)
		}
	}
	d.view.selected = 0
	d.view.key = key
	d.view.inputs_saved = false
	row, current := desktop_row(s.reader, key)
	switch verb {
	case .Load_Inputs:
		if key.target != 0 && !current {return desktop_refused(s, .Conflict)}
		return desktop_inputs_loaded(s, key, input, a)
	case .Preview_File, .Preview_Revision:
		return desktop_preview_registration(s, key, verb, input, a)
	case .Publish:
		if d.view.kind != .Registration {return {state = .Stale}}
		d.view.kind = .None
		x := Desktop_Commit_State{source = s, key = key, stop = stop, a = a}
		if !runtime.selection(runtime.owner, key.stamp, &x, publish_registration) {return desktop_refused(s, .Conflict)}
		if x.err != .None {
			d.unresolved = x.err == .Unknown && d.register.request != {}
			return desktop_refused(s, x.err)
		}
		desktop_select_registered(s, x.seq)
		return desktop_result(s, .Completed, "Catalog revision confirmed and reopened.")
	case .Preview_Activation, .Activate:
		if !current || (verb == .Activate && d.view.kind != .Activation) {return desktop_refused(s, .Conflict)}
		d.view.kind = .None
		return catalog_activation(s, row, key, stop, verb == .Activate, a)
	case .Preview_Run, .Authorize:
		if !current || (verb == .Authorize && d.view.kind != .Run) {return desktop_refused(s, .Conflict)}
		if verb == .Authorize && !catalog_take_offer(s) {return {state = .Stale}}
		return catalog_run_action(s, row, action, input, stop, verb == .Authorize, a)
	case .Discard:
		return desktop_result(s, .Completed, "Preview discarded.")
	case .Recheck:
		if !d.unresolved {return {state = .Stale}}
		if seq, ok := registration_recover(s, a); d.unresolved && ok {
			d.unresolved = false
			desktop_select_registered(s, seq)
			return desktop_result(s, .Completed, "Catalog receipt confirmed and revision reopened.")
		}
		return desktop_result(s, .Indeterminate, "Catalog receipt still unresolved.")
	case .Agent_Choices:
		return catalog_agent_choices(s, key)
	}
	return {state = .Refused}
}

@(private)
reset_desktop_stamp :: proc(s: ^Source_State, stamp: appmodel.Desktop_Stamp) {
	d := &s.desktop
	desktop_discard(s)
	d.view = {}
	d.clock, d.stamp, d.agents = 0, stamp, nil
	if d.unresolved {
		d.view.unresolved = true
		d.view.message = "Check the catalog receipt for the unresolved edit."
	}
	if !d.unresolved {
		desktop_forget_inputs(s)
	}
	s.reader.dirty = true
}

@(private)
desktop_read :: proc(s: ^Source_State) {
	d := &s.desktop
	if s.env.desktop == nil {return}
	stamp := appmodel.desktop_observe(s.env.desktop)
	if d.stamp != stamp {reset_desktop_stamp(s, stamp)}
	if d.run == 0 || d.run_stamp != stamp {return}
	if d.view.launch == .Completed || d.view.launch == .Cancelled || d.view.launch == .Failed && d.view.timeline != nil {return}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	context.allocator = a
	observed := catalog_run_observe(s.native.home, d.run, &d.run_choice, a, d.run_root)
	if observed == .None {
		for job in jobs.snapshot((^jobs.Jobs)(s.env.desktop.jobs), stamp) {
			if job.ticket != d.run_ticket {continue}
			state := job.outcome.state
			if state == .None || state == d.view.launch {break}
			if state == .Refused || state == .Stale || state == .Busy || state == .Failed ||
			   state == .Requested || state == .Indeterminate {
				d.view.launch = state
				d.view.message = "Read the local job in Settings for its current disposition."
				s.reader.dirty = true
			}
			break
		}
		return
	}
	if observed != .None && observed != d.view.launch {
		d.view.launch = observed
		d.view.timeline = appmodel.Default_Run{d.run}
		d.view.run_stamp = stamp
		if d.view.kind == .None && d.view.key.stamp == stamp && d.view.key.verb == u8(Desktop_Verb.Authorize) {
			d.view.state = observed
			d.view.message = "Matching run journal confirmed."
		}
		s.reader.dirty = true
	}
}

@(private)
catalog_agent_choices :: proc(s: ^Source_State, key: appmodel.Desktop_Key) -> appmodel.Desktop_Outcome {
	d := &s.desktop
	d.agents = nil
	if catalog_adapters.agents == nil {return desktop_result(s, .Refused, "No configured local agent choices are available.")}
	if d.agent_ready {virtual.arena_destroy(&d.agent_arena)}
	d.agent_ready = virtual.arena_init_growing(&d.agent_arena) == nil
	if !d.agent_ready {return desktop_result(s, .Failed, NO_MEMORY)}
	a := virtual.arena_allocator(&d.agent_arena)
	rows, ok := catalog_adapters.agents(s.native.home, key.stamp, a)
	if !ok || appmodel.desktop_observe(s.env.desktop) != key.stamp {return desktop_refused(s, .Conflict)}
	d.agents = rows
	return desktop_result(s, .Completed, "Choose a configured route and a concrete model.")
}

@(private)
catalog_desktop_snapshot :: proc(s: ^Source_State, a: mem.Allocator) -> (Catalog_Desktop_View, bool) {
	v := s.desktop.view
	if v.full_input_detail {
		row := wanted_row(s.reader)
		v.full_input_detail = row != nil && row.key == s.reader.desktop_target && u64(row.sequence) == s.reader.desktop_sequence
	}
	rows := s.desktop.agents
	if len(rows) == 0 {return v, true}
	copy_rows, err := make([]Catalog_Agent, len(rows), a)
	if err != nil {return {}, false}
	for row, i in rows {
		copy_rows[i] = row
		from := [?]string{row.identity, row.driver, row.vendor, row.profile, row.model, row.effort}
		to := [?]^string{&copy_rows[i].identity, &copy_rows[i].driver, &copy_rows[i].vendor,
			&copy_rows[i].profile, &copy_rows[i].model, &copy_rows[i].effort}
		for val, j in from {
			owned, ce := strings.clone(val, a)
			if ce != nil {return {}, false}
			to[j]^ = owned
		}
	}
	v.agents = copy_rows
	return v, true
}

@(private)
catalog_offer :: proc(s: ^Source_State) {
	d := &s.desktop
	if s.env.desktop.jobs == nil {return}
	full := false
	for &row in d.view.access[:d.view.access_n] {full = full || row.level == .Danger_Full_Access}
	key := d.view.key
	key.verb = u8(Desktop_Verb.Authorize)
	d.offer_key = key
	d.offer, _ = jobs.offer_publish((^jobs.Jobs)(s.env.desktop.jobs), {
		view = {key = key, mode = .Catalog_Run, source = ID, target = d.view.target,
			max_steps = d.view.max_issues, deadline_ms = d.view.deadline_ms, full_access = full},
		user = s, start = start_catalog_offer,
	})
}

@(private)
catalog_take_offer :: proc(s: ^Source_State) -> bool {
	d := &s.desktop
	if s.env.desktop.jobs == nil {return true}
	// Keep the normal Run approval available if slots were still scanning
	// when the review was made. A published offer must be consumed exactly once.
	if d.offer == 0 {return true}
	_, taken := jobs.offer_take((^jobs.Jobs)(s.env.desktop.jobs), d.offer, d.offer_key)
	return taken
}

@(private)
start_catalog_offer :: proc(user: rawptr, ticket: u64, key: appmodel.Desktop_Key, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
	s := (^Source_State)(user)
	if s.desktop.offer_key != key || s.desktop.offer == 0 {return {state = .Stale}}
	s.desktop.offer = 0 // Settings already took the exact offer under the job mutex.
	return source_desktop_act(s, {ticket = ticket, desktop = key, selection = key.stamp}, stop)
}
