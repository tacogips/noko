#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

import appmodel "../../../odin/appmodel"
import appservice "../../../odin/appservice"
import profiles "../../../odin/appscreens/profiles"
import request "../../../odin/appscreens/operations/request"
import host "../../../odin/instancehost"
import ins "../../../odin/instances"
import lc "../../../odin/localconfig"
import kit "../../app_shell/kit"

Probe :: struct {
	mode, home, root: string,
	proposal: host.Proposal,
	job: ^host.Job, // feed owns until its synchronous close
	ready, release, closing, finished: sync.Sema,
	result: host.Result,
	entries, journaled, closed, joins, observer_timeout: int,
	started, released_at_marker: bool,
}

probe_profile :: proc(home: string) -> (host.Profile, bool) {
	o, err := new(profiles.Observed)
	if err != nil {return {}, false}
	defer free(o)
	profiles.observe(home, o)
	if o.state != .Ready && o.state != .Absent {return {}, false}
	name, ok := ins.text_make(profiles.active_name(o))
	return {name, o.catalog.revision, o.state == .Absent}, ok
}

probe_guard :: proc(ctx: rawptr, expected: host.Profile) -> bool {
	p := (^Probe)(ctx)
	profile, ok := probe_profile(p.home)
	return ok && profile == expected
}

proposal_of :: proc(p: ^Probe, identity: string, scope: ins.Scope = .User) -> host.Proposal {
	profile, ok := probe_profile(p.home)
	if !ok {return {}}
	pin: ins.Root_Pin
	view := ins.read_view(p.root, ins.text_string(&profile.name), {true, scope, identity}, &pin)
	defer ins.view_release(&view)
	if view.error != .None || !view.found {return {}}
	row := &view.items[view.selected]
	subject := host.Subject{profile = profile, root = pin, scope = row.scope, identity = row.identity,
		workflow = row.binding.workflow, birth = {row.binding.revision, row.binding.instance}}
	out: host.Inspection
	host.inspect(p.root, subject, row.revision, {p, probe_guard}, &out)
	return out.proposal
}

pause_probe :: proc(p: ^Probe) {
	sync.sema_post(&p.ready)
	if !sync.sema_wait_with_timeout(&p.release, WAIT) {sync.atomic_store(&p.observer_timeout, 1)}
}

before :: proc(ctx: rawptr, stage: host.Stage) {
	p := (^Probe)(ctx)
	switch stage {
	case .Reserve:
		if p.mode == "quit_before_reserve" || p.mode == "stale_root" || p.mode == "stale_profile" ||
		   p.mode == "stale_revision" || p.mode == "changed_number" || p.mode == "changed_reload" {pause_probe(p)}
	case .Create:
		if p.mode == "cut_reserve" {os.exit(75)}
	case .Start:
		if p.mode == "cut_created" {os.exit(75)}
	case .Engine:
		if p.mode == "cut_start" {os.exit(75)}
		if p.mode == "quit_after_start" {pause_probe(p)}
	case .Terminal:
		if p.mode == "cut_terminal" {os.exit(75)}
	case .Settle:
		if p.mode == "cut_settle" {os.exit(75)}
	}
}

entered :: proc(ctx: rawptr) {
	p := (^Probe)(ctx)
	_ = sync.atomic_add(&p.entries, 1)
}

journal :: proc(ctx: rawptr) {
	p := (^Probe)(ctx)
	_ = sync.atomic_add(&p.journaled, 1)
	if p.mode == "cut_journal" {os.exit(75)}
	if p.mode == "quit_owned" || p.mode == "quit_held" || p.mode == "duplicate" || p.mode == "manual_stop" ||
	   p.mode == "quit_replaced_root" || p.mode == "manual_quit" {pause_probe(p)}
}

joined_job :: proc(ctx: rawptr) {
	p := (^Probe)(ctx)
	_ = sync.atomic_add(&p.joins, 1)
}

closing :: proc(ctx: rawptr) {
	p := (^Probe)(ctx)
	sync.sema_post(&p.closing)
	if p.mode == "quit_before_reserve" || p.mode == "quit_after_start" {sync.sema_post(&p.release)}
}

probe_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	return env.connections, env.connections != nil
}

probe_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	p := (^Probe)(state)
	if p.started {
		if result, done := host.job_poll(&p.job); done {
			p.result = result
			sync.sema_post(&p.finished)
		}
		return .Unchanged
	}
	p.started = true
	ok: bool
	p.job, ok = host.job_start(p.root, p.proposal, {p, probe_guard}, {ctx = p, before = before, entered = entered, journaled = journal, closing = closing, joined = joined_job}, context.allocator)
	if !ok {appmodel.problem_set(problem, "Job allocation failed."); return .Failed}
	return .Unchanged
}

probe_close :: proc(state: rawptr) {
	p := (^Probe)(state)
	host.job_close(&p.job)
	_ = sync.atomic_add(&p.closed, 1)
}

PROBE_SOURCE :: appmodel.Source {
	id = "operations_probe", open = probe_open, read = probe_read, close = probe_close,
	visible_ms = 100, hidden_ms = 100,
}

marker_path :: proc(p: ^Probe) -> string {
	return fmt.tprintf("%s/run-%d/h-%016x/cancel", p.root, p.proposal.record.session, p.proposal.record.session)
}

marker_controller :: proc(p: ^Probe) {
	if !sync.sema_wait_with_timeout(&p.closing, WAIT) {return}
	start := time.tick_now()
	path := marker_path(p)
	for time.tick_since(start) < WAIT {
		if exists(path) {
			p.released_at_marker = true
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	sync.sema_post(&p.release)
}

Probe_Line :: struct {
	mode: string,
	session: u64,
	joined, released, closed_before_cleanup, joined_before_cleanup, marker_before_close, marker_released: bool,
	closed, joins, entries, journaled: int,
}

probe_run :: proc(mode, home: string) -> int {
	mode_ok := false
	for allowed in ([?]string{"quit_owned", "quit_held", "quit_before_reserve", "quit_after_start",
		"duplicate", "cut_reserve", "cut_created", "cut_start", "cut_journal", "cut_terminal", "cut_settle", "lookups", "pages", "changed_chain", "expired",
		"stale_profile", "stale_root", "stale_revision", "changed_number", "changed_reload",
		"manual_stop", "manual_quit", "quit_replaced_root", "allocation", "completion_first",
		"stale_selection", "denied_grant", "switch_profile", "unsupported_settings"}) {
		if mode == allowed {mode_ok = true; break}
	}
	if !mode_ok {return fail("unsupported probe")}
	p := Probe{mode = mode, home = home, root = fmt.tprintf("%s/.noko/nokoapp/instances", home)}
	if mode == "switch_profile" {return switch_profile(&p)}
	if mode == "unsupported_settings" {
		vars := [?]ins.Env_Var{{name = "OPERATIONS_FIXTURE", value = "PRIVATE-OPERATIONS-ENVIRONMENT"}}
		updated := ins.execute({p.root, "default", .User}, {verb = .Update, identity = "nightly",
			expected = 1, keep_name = true, env = vars[:]})
		defer ins.result_release(&updated)
		return 0 if updated.error == .None else fail("fixture environment update")
	}
	if mode == "lookups" || mode == "pages" || mode == "changed_chain" || mode == "expired" || mode == "stale_selection" || mode == "denied_grant" {
		return read_probe(&p)
	}
	p.proposal = proposal_of(&p, "nightly")
	if p.proposal.record.session == 0 {return fail("missing typed preview")}
	if mode == "allocation" {return allocation_probe(&p)}
	if mode == "completion_first" {return completion_probe(&p)}
	a := context.allocator
	sup, opened := appservice.open(-1, appservice.DEFAULT_TIMING, a)
	if !opened {return fail("open probe supervisor")}
	sources := [?]appmodel.Source{PROBE_SOURCE}
	// lifetime: the stack fixture stays through both shutdown attempts and any
	// controller join. A failed cleanup exits this test process at once.
	hub, made := appmodel.hub_create({home = home, connections = &p}, sources[:], a)
	if !made {
		_, _ = appservice.shutdown_reported(sup, 3000)
		return fail("open probe hub")
	}
	if appservice.spawn(sup, appmodel.hub_service(hub)) != .None {
		_, _ = appservice.shutdown_reported(sup, 3000)
		appmodel.hub_destroy(hub)
		return fail("start probe feed")
	}
	cut := mode == "cut_reserve" || mode == "cut_created" || mode == "cut_start" || mode == "cut_journal" ||
		mode == "cut_terminal" || mode == "cut_settle"
	// A cut has to exit from its observation. Timing out here cannot pass.
	ready := sync.sema_wait_with_timeout(&p.ready, WAIT)
	out := Probe_Line{mode = mode, session = p.proposal.record.session}
	controller: ^thread.Thread
	if ready {
		out.marker_before_close = exists(marker_path(&p))
		switch mode {
		case "quit_owned":
			appmodel.hub_set_visible(hub, false)
			ready = sync.atomic_load(&p.closed) == 0 && !exists(marker_path(&p))
			// lifetime: p outlives the controller joined below and the feed.
			controller = thread.create_and_start_with_poly_data(&p, marker_controller)
			if controller == nil {ready = false; sync.sema_post(&p.release)}
		case "duplicate":
			second, started := host.job_start(p.root, p.proposal, {&p, probe_guard}, {}, a)
			got, done := wait_job(&second)
			host.job_close(&second)
			ready = started && done && !got.owned && got.failure == "" &&
				got.record.phase == .Running && !exists(marker_path(&p))
			sync.sema_post(&p.release)
			ready = sync.sema_wait_with_timeout(&p.finished, WAIT) && p.result.failure == "" && p.result.owned && p.result.record.phase == .Completed && ready
		case "stale_profile", "stale_root", "stale_revision", "changed_number", "changed_reload", "manual_stop", "manual_quit", "quit_replaced_root":
			ready = external_cut(&p)
			if ready && mode == "manual_quit" {
				// lifetime: the fixture stays through the controller join.
				controller = thread.create_and_start_with_poly_data(&p, marker_controller)
				if controller == nil {ready = false; sync.sema_post(&p.release)}
			}
		}
	}
	if !ready {sync.sema_post(&p.release)}
	_ = appmodel.hub_stop(hub)
	out.joined, out.released = appservice.shutdown_reported(sup, 3000)
	out.closed_before_cleanup = sync.atomic_load(&p.closed) != 0
	out.joined_before_cleanup = sync.atomic_load(&p.joins) != 0
	if controller != nil {thread.destroy(controller)}
	out.marker_released = p.released_at_marker
	if !out.joined {
		sync.sema_post(&p.release)
		joined, released := appservice.shutdown_reported(sup, 10_000)
		if !joined || !released {os.exit(fail("probe cleanup could not join"))}
	}
	appmodel.hub_destroy(hub)
	out.entries, out.journaled = sync.atomic_load(&p.entries), sync.atomic_load(&p.journaled)
	out.closed, out.joins = sync.atomic_load(&p.closed), sync.atomic_load(&p.joins)
	if !ready || cut || sync.atomic_load(&p.observer_timeout) != 0 || out.closed != 1 || out.joins != 1 || !kit.emit(out, context.temp_allocator) {
		return fail("probe handshake")
	}
	return 0
}

external_cut :: proc(p: ^Probe) -> bool {
	// The coordinator changes only the isolated fixture. A file handshake keeps
	// the observer outside image and job locks throughout.
	if !await_change(p) {return false}
	if p.mode == "quit_replaced_root" || p.mode == "manual_quit" {return true}
	sync.sema_post(&p.release)
	if !sync.sema_wait_with_timeout(&p.finished, WAIT) {return false}
	if p.mode == "manual_stop" {return p.result.failure == "" && p.result.record.phase == .Cancelled}
	expected := "Unsafe" if p.mode == "stale_root" else "Stale"
	return p.result.failure == expected && !p.result.owned
}

await_change :: proc(p: ^Probe) -> bool {
	spot := p.home[:len(p.home)-len("/home")]
	if os.write_entire_file_from_string(fmt.tprintf("%s/probe-ready", spot), "ready\n") != nil {return false}
	release := fmt.tprintf("%s/probe-release", spot)
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		if exists(release) {return true}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

wait_job :: proc(job: ^^host.Job) -> (host.Result, bool) {
	start := time.tick_now()
	for job^ != nil && time.tick_since(start) < WAIT {
		result, done := host.job_poll(job)
		if done {return result, true}
		time.sleep(10 * time.Millisecond)
	}
	return {}, false
}

completion_probe :: proc(p: ^Probe) -> int {
	job, ok := host.job_start(p.root, p.proposal, {p, probe_guard},
		{ctx = p, before = before, entered = entered, journaled = journal, joined = joined_job}, context.allocator)
	if !ok {return fail("completion job")}
	result, done := wait_job(&job)
	host.job_close(&job)
	if !done || result.failure != "" || !result.owned || result.record.phase != .Completed ||
	   sync.atomic_load(&p.joins) != 1 || exists(marker_path(p)) {return fail("completion did not win")}
	fmt.println("completion_first confirmed")
	return 0
}

allocation_probe :: proc(p: ^Probe) -> int {
	job, ok := host.job_start(p.root, p.proposal, {p, probe_guard}, {}, mem.nil_allocator())
	if ok || job != nil {return fail("failed job allocation published a job")}
	published: host.Inspection
	for at in 1 ..= 512 {
		fault := Allocation_Fault{backing = context.allocator, at = at}
		probe_inspect(p, {procedure = fault_allocator, data = &fault}, &published)
		if fault.seen < at {
			if published.proposal != p.proposal {return fail("allocation control lost the preview")}
			fmt.printfln("allocation acquisitions checked: %d", at - 1)
			return 0
		}
		if published.proposal.record.session != 0 && published.proposal != p.proposal {return fail("failed acquisition changed the proposal")}
	}
	return fail("allocation probe exceeded its bound")
}

Allocation_Fault :: struct {
	backing: mem.Allocator,
	at, seen: int,
}

fault_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr,
	old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Allocation_Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen == f.at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

probe_inspect :: proc(p: ^Probe, allocator: mem.Allocator, out: ^host.Inspection) {
	context.allocator = allocator
	host.inspect(p.root, p.proposal.subject, p.proposal.record.revision, {p, probe_guard}, out)
}

switch_profile :: proc(p: ^Probe) -> int {
	scratch: profiles.Observed
	if profiles.bootstrap(p.home, &scratch) != .None {return fail("profile bootstrap")}
	path: [4096]u8
	root, found := profiles.root(p.home, path[:])
	if !found {return fail("profile fixture location")}
	c: lc.Catalog
	if lc.catalog_change(root, {op = .Create, expected_revision = 0, expected_profile = "default", name = "other"}, &c) != .None ||
	   lc.catalog_change(root, {op = .Switch, expected_revision = 1, expected_profile = "default", name = "other"}, &c) != .None {
		return fail("profile switch")
	}
	return 0
}

read_probe :: proc(p: ^Probe) -> int {
	profile, ok := probe_profile(p.home)
	if !ok {return fail("profile for read probe")}
	pin: ins.Root_Pin
	view := ins.read_view(p.root, ins.text_string(&profile.name), {true, .User, "nightly"}, &pin)
	defer ins.view_release(&view)
	if view.error != .None || !view.found {return fail("fixture row for read probe")}
	row := &view.items[view.selected]
	subject := host.Subject{profile = profile, root = pin, scope = row.scope, identity = row.identity,
		workflow = row.binding.workflow, birth = {row.binding.revision, row.binding.instance}}
	guard := host.Guard{p, probe_guard}
	if p.mode == "stale_selection" || p.mode == "denied_grant" {
		out: host.Inspection
		host.inspect(p.root, subject, row.revision, guard, &out)
		expect := "Unselected" if p.mode == "stale_selection" else "LaunchNotAuthorized"
		if out.proposal.record.session != 0 || out.refusal != expect {return fail("ineligible definition offered Run")}
		fmt.println(expect)
		return 0
	}
	if len(view.history) != 1 && p.mode == "lookups" {return fail("retained history for lookup")}
	if len(view.history) == 0 {return fail("retained history for page")}
	original := view.history[0].record
	p.proposal = {subject, original}
	if p.mode == "expired" {
		if len(view.history) != 100 || original.session != 2 {return fail("retention bound")}
		p.proposal.record.session = 1
		r := host.run_local(p.root, p.proposal, .Lookup, false, guard, {})
		page, _, status := host.read_events(p.root, p.proposal, {}, 32, guard)
		if r.failure != "Stale" || r.owned || status != .Stale || page.count != 0 {return fail("expired history published")}
		fmt.println("expired history refused")
		return 0
	}
	if p.mode == "lookups" {
		r := host.run_local(p.root, p.proposal, .Lookup, false, guard, {})
		p.proposal.record.session += 1
		missing := host.run_local(p.root, p.proposal, .Lookup, false, guard, {})
		no_consent := host.run_local(p.root, p.proposal, .Confirm, false, guard, {})
		p.proposal.record = original
		p.proposal.record.selected.instance[0] ~= 1
		changed := host.run_local(p.root, p.proposal, .Confirm, true, guard, {})
		if r.failure != "" || r.owned || r.record != original ||
		   missing.failure != "Stale" || no_consent.failure != "Stale" || changed.failure != "Stale" {
			return fail("lookup or negative admission")
		}
		fmt.println("lookups confirmed")
		return 0
	}
	page, cursor, status := host.read_events(p.root, p.proposal, {}, 2, guard)
	if status != .Ready || page.count != 2 {return fail("first typed page")}
	if p.mode == "changed_chain" {
		if !await_change(p) {return fail("journal replacement checkpoint")}
		_, new_head, new_status := host.read_events(p.root, p.proposal, {}, 2, guard)
		cursor.after = page.next_after
		hidden, stamp, stale := host.read_events(p.root, p.proposal, cursor, 2, guard)
		if new_status != .Ready || new_head.chain == cursor.chain || hidden.count != 0 ||
		   stamp != {} || stale != .Stale {return fail("changed confirmed chain accepted the earlier cursor")}
		fmt.println("changed confirmed chain refused")
		return 0
	}
	for bad in ([?]u64{0, 65}) {
		invalid, _, refused := host.read_events(p.root, p.proposal, {}, bad, guard)
		if invalid.count != 0 || refused != .Stale {return fail("invalid page limit")}
	}
	crossed, changed, past := cursor, cursor, cursor
	crossed.session += 1
	changed.chain[0] ~= 1
	past.after = past.head + 1
	for bad in ([?]request.Cursor{crossed, changed, past}) {
		invalid, _, refused := host.read_events(p.root, p.proposal, bad, 2, guard)
		if invalid.count != 0 || refused != .Stale {return fail("crossed, changed or past-end page")}
	}
	fmt.println("pages confirmed")
	return 0
}
