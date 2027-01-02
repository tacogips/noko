#+build darwin
// Driver of tests/app_shell/check.py. Every mode prints one JSON object per line
// and judges nothing: the expected values are in check.py. No window is ever
// shown, no menu is opened and HOME must be a private folder directly in the given
// scratch folder.
//
// usage: driver pixels|native|shortcuts|status|runs|records|session|owner SCRATCH
package main

import "core:fmt"
import "core:os"
import "core:reflect"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import runs_screen "../../../odin/appscreens/runs"
import appshell "../../../odin/appshell"
import runhome "../../../odin/runhome"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../kit"

WAIT :: 30 * time.Second
// The live session of runs: the periods of a hidden window.
LIVE :: kit.Config{grace_ms = 10_000, visible = false}

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) < 2 || len(args) > 3 || (len(args) == 3) != (args[0] == "owner-profile" || args[0] == "owner-models") {return fail("usage: driver pixels|native|shortcuts|status|runs|records|session|owner SCRATCH")}
	home := string(posix.getenv("HOME"))
	if why := kit.check_home(home, args[1], context.temp_allocator); why != .None {
		fmt.eprintfln("driver: HOME refused: %v", why)
		return 1
	}
	switch args[0] {
	case "pixels": return pixels()
	case "native": return native()
	case "shortcuts": return shortcuts()
	case "status": return status()
	case "runs": return runs(home)
	case "records": return records()
	case "session": return kit.session_control({LIVE}, home, args[1])
	case "owner": return owner_fixture(home)
	case "owner-profile": return owner_profile(home, args[2])
	case "owner-models": return owner_models(home, args[2])
	}
	return fail("unknown mode")
}

// ---- shell with published data -----------------------------------------------

nap :: proc(user: rawptr, wait_ms: int) -> bool {
	time.sleep(time.Millisecond)
	return true
}

// The sources are never opened: no worker runs in these modes.
shell_open :: proc(desk: appshell.Desk) -> (^appmodel.Hub, ^appshell.Shell, bool) {
	screens := [?]appshell.Screen{runs_screen.SCREEN}
	sources := [?]appmodel.Source{runs_screen.SCREEN.source}
	hub, made := appmodel.hub_create({}, sources[:], context.allocator)
	if !made {return nil, nil, false}
	sh, created := appshell.shell_create(screens[:], hub, desk, context.allocator)
	if !created {
		appmodel.hub_destroy(hub)
		return nil, nil, false
	}
	return hub, sh, true
}

shell_close :: proc(hub: ^appmodel.Hub, sh: ^appshell.Shell) {
	appshell.shell_destroy(sh)
	appmodel.hub_destroy(hub)
}

// Publishes count rows, newest first, all in one state.
publish :: proc(hub: ^appmodel.Hub, count: int, state: runhome.State) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	data, made := appmodel.draft_new(&draft, runs_screen.Data)
	rows, err := make([]runs_screen.Row, count, draft.allocator)
	if !made || err != nil {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	for &row, i in rows {
		row.number = u64(count - i)
		row.state = state
		row.version = 1
		row.workflow_n = copy(row.workflow[:], "daily")
		row.cause_n = copy(row.cause[:], "succeeded")
	}
	data^ = {rows = rows, total = count, active = count if runs_screen.live(state) else 0}
	appmodel.hub_publish(hub, 0, snapshot, draft)
	return true
}

// ---- pixels ------------------------------------------------------------------

// Channel order is BGRA.
pixel :: proc(p: ^paint.Pixels, x, y: int) -> [4]u8 {
	at := y * p.stride + x * 4
	return {p.data[at], p.data[at + 1], p.data[at + 2], p.data[at + 3]}
}

row_targets :: proc(sh: ^appshell.Shell) -> int {
	n := 0
	for c in ui.window_commands(&sh.scene) {
		// KIND_ROW of the Runs screen is 1.
		if c.kind == .Target && u64(c.id) >> 56 == 1 {n += 1}
	}
	return n
}

// Pixels of the bar below the list (points x 200 to 1380, y 785 to 839) that
// differ from its first one by more than 1 in a channel.
bar_ink :: proc(p: ^paint.Pixels, scale: int) -> int {
	first := pixel(p, 210 * scale, 786 * scale)
	n := 0
	for y in 785 * scale ..< 840 * scale {
		for x in 200 * scale ..< 1380 * scale {
			got := pixel(p, x, y)
			for c, i in got {
				if abs(int(c) - int(first[i])) > 1 {
					n += 1
					break
				}
			}
		}
	}
	return n
}

Shot :: struct {
	shot:                                     string,
	scale, width, height:                     int,
	sidebar, canvas:                          [4]u8,
	bar_ink, row_targets, commands, labels: int,
	held_rows:                              int, // in the model the capture drew
}

shot :: proc(sh: ^appshell.Shell, scale: int, name: string) -> bool {
	p, err := appshell.shell_capture(sh, 1380, 840, f64(scale))
	if err != .None {
		fmt.eprintfln("driver: capture failed: %v", err)
		return false
	}
	defer paint.release(&p)
	// Only its length is read, and nothing newer is taken.
	data, held := appmodel.model_data(&sh.model, runs_screen.SCREEN.source.id, runs_screen.Data)
	if !held {
		fmt.eprintln("driver: the capture holds no runs")
		return false
	}
	return kit.emit(Shot{
		shot = name, scale = scale, width = p.width, height = p.height,
		sidebar = pixel(&p, 10 * scale, 400 * scale), canvas = pixel(&p, 210 * scale, 5 * scale),
		bar_ink = bar_ink(&p, scale), row_targets = row_targets(sh),
		commands = len(ui.window_commands(&sh.scene)), labels = sh.frame.label_count,
		held_rows = len(data.rows),
	}, context.temp_allocator)
}

pixels :: proc() -> int {
	desk := appshell.Desk{pump = nap, config = {title = "Noko", width = 1380, height = 840}}
	hub, sh, ok := shell_open(desk)
	if !ok {return fail("no shell")}
	defer shell_close(hub, sh)
	feed :: proc(hub: ^appmodel.Hub, sh: ^appshell.Shell, count: int) -> bool {
		if !publish(hub, count, .Completed) {return false}
		_ = appshell.shell_turn({phase = .Live}, sh)
		return true
	}
	if !feed(hub, sh, 256) {return fail("no memory")}
	if !shot(sh, 1, "light") || !shot(sh, 2, "light") {return 1}
	if !feed(hub, sh, 100) {return fail("no memory")}
	if !shot(sh, 1, "hundred") {return 1}
	if !feed(hub, sh, 256) {return fail("no memory")}
	if !shot(sh, 1, "again") {return 1}
	// One point down the list.
	appshell.shell_scroll(sh, {x = 400, y = 200, dy = -1, precise = true})
	if !shot(sh, 1, "scrolled") || !shot(sh, 2, "scrolled") {return 1}
	// The theme toggle at the foot of the sidebar.
	appshell.shell_pointer(sh, {kind = .Down, x = 100, y = 812})
	appshell.shell_pointer(sh, {kind = .Up, x = 100, y = 812})
	if !shot(sh, 1, "dark") {return 1}
	return 0
}

// ---- native window, never shown ----------------------------------------------

Native :: struct {
	sh:                 ^appshell.Shell, // lifetime: owned by native
	generation:         u64, // of the last counted frame
	counted:            bool, // a frame of this session
	reopened:           bool,
	frames:             int,
	ended:              int,
	failed:             int,
	shown:              int, // turns that saw the window key, main or visible
	saw_turn:           bool,
	last_phase:         window.Resident_Phase,
	last_attempt:       u64,
	last_action:        window.Resident_Action,
	last_ended_attempt: u64,
}

native_turn :: proc(event: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	n := (^Native)(user)
	sh := n.sh
	n.saw_turn = true
	n.last_phase, n.last_attempt = event.phase, event.attempt
	#partial switch event.phase {
	case .Live:
		if sh.win != nil {
			s := window.unattended_window_state(sh.win)
			if s.key || s.main || s.visible {n.shown += 1}
			if !n.counted && sh.generation > n.generation && !sh.shown_pending {
				n.counted = true
				n.generation = sh.generation
				n.frames += 1
				if n.frames == 1 {
					sh.intents.close = true
				} else {
					sh.intents.quit = true
				}
			}
		}
	case .Ended:
		n.ended += 1
		n.last_ended_attempt = event.attempt
		n.counted = false
		if event.result.failure != .None {n.failed += 1}
	case .Idle:
		if n.ended == 1 && !n.reopened {
			n.reopened = true
			sh.intents.open = true
		}
	}
	request := appshell.shell_turn(event, sh)
	n.last_action = request.action
	return request
}

Native_Line :: struct {
	failure:                                   string,
	frames, ended, failed, shown, forbidden: int,
}

native :: proc() -> int {
	desk := appshell.Desk {
		pump = nap,
		config = {title = "Noko", width = 1380, height = 840, unattended = true},
	}
	hub, sh, ok := shell_open(desk)
	if !ok {return fail("no shell")}
	state := Native{sh = sh}
	sh.intents.open = true
	result := window.run_resident_unattended(native_turn, &state)
	if result.failure != .None {
		diag := window.result_diag(&result)
		if len(diag) == 0 {diag = "<empty>"}
		fmt.eprintfln("native: failure=%v saw_turn=%v last_phase=%v last_attempt=%d last_action=%v reopen_requested=%v last_ended_attempt=%d diag=%q",
			result.failure, state.saw_turn, state.last_phase, state.last_attempt, state.last_action, state.reopened,
			state.last_ended_attempt, diag)
	}
	written := kit.emit(Native_Line{
		failure = reflect.enum_string(result.failure), frames = state.frames, ended = state.ended,
		failed = state.failed, shown = state.shown, forbidden = int(window.unattended_forbidden_count()),
	}, context.temp_allocator)
	// A stalled scope keeps the window and its hooks: nothing may be freed then.
	if result.failure == .None {shell_close(hub, sh)}
	return 0 if written else 1
}

// ---- status item, in no menu bar ---------------------------------------------

Status :: struct {
	hub:      ^appmodel.Hub, // lifetime: owned by status
	begin:    status_item.Result,
	attached: status_item.Result,
	updates:  [4]status_item.Result,
	count:    int,
	detached: status_item.Result,
}

status_attach :: proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {
	s := (^Status)(user)
	s.begin = status_item.begin_accessory()
	if s.begin != .Ok {return {}, false}
	handle, result := status_item.attach_unattended(spec)
	s.attached = result
	return handle, result == .Ok
}

status_update :: proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool {
	s := (^Status)(user)
	result := status_item.update(h, spec)
	if s.count < len(s.updates) {
		s.updates[s.count] = result
		s.count += 1
	}
	return result == .Ok
}

status_detach :: proc(user: rawptr, h: status_item.Handle) {
	(^Status)(user).detached = status_item.detach(h)
}

status_poll :: proc(user: rawptr, h: status_item.Handle) -> (u64, bool) {
	return 0, false
}

// Two changes of the data, each followed by a turn that publishes the menu.
status_run :: proc(
	user: rawptr,
	turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request,
	data: rawptr,
) -> window.Result {
	s := (^Status)(user)
	for count in 1 ..= 2 {
		if !publish(s.hub, count, .Running) {return {failure = .Allocation}}
		_ = turn({phase = .Idle}, data) // the open request is not honored
	}
	return {}
}

Status_Line :: struct {
	failure, begin, attach:  string,
	updates:                 int,
	first, second, detach:   string,
}

status :: proc() -> int {
	state: Status
	desk := appshell.Desk {
		user = &state,
		attach = status_attach,
		update = status_update,
		detach = status_detach,
		poll = status_poll,
		pump = nap,
		run = status_run,
		config = {title = "Noko", width = 1380, height = 840},
	}
	hub, sh, ok := shell_open(desk)
	if !ok {return fail("no shell")}
	defer shell_close(hub, sh)
	state.hub = hub
	result := appshell.shell_run(sh)
	written := kit.emit(Status_Line{
		failure = reflect.enum_string(result.failure), begin = reflect.enum_string(state.begin),
		attach = reflect.enum_string(state.attached), updates = state.count,
		first = reflect.enum_string(state.updates[0]), second = reflect.enum_string(state.updates[1]),
		detach = reflect.enum_string(state.detached),
	}, context.temp_allocator)
	return 0 if written else 1
}

// ---- real store, hub and supervisor ------------------------------------------

has_row :: proc(data: ^runs_screen.Data, number: u64, state: runhome.State) -> bool {
	for row in data.rows {
		if row.number == number && row.state == state {return true}
	}
	return false
}

Row_Line :: struct {
	run:             u64,
	workflow, state: string,
}

// The rows, oldest first. False at the first line that was not written.
print_rows :: proc(data: ^runs_screen.Data, memory: kit.Memory) -> bool {
	#reverse for &row in data.rows {
		line := Row_Line{row.number, string(row.workflow[:row.workflow_n]), runhome.state_name(row.state)}
		if !kit.emit_step(line, memory) {return false}
	}
	return true
}

wait_outcome :: proc(model: ^appmodel.Model, ticket: u64) -> (appmodel.Outcome, bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(model)
		if outcome, ok := appmodel.model_outcome(model); ok && outcome.ticket == ticket {
			return outcome, true
		}
		time.sleep(10 * time.Millisecond)
	}
	return {}, false
}

Code_Line :: struct {
	code: u8,
}

// What the steps of follow read and ask.
View :: struct {
	ctx:    rawptr, // lifetime: owned by the caller of follow_rows
	// The rows before the cancel, or after it; borrowed until the next call of
	// either procedure. ok false: they were not shown in time.
	rows:   proc(ctx: rawptr, cancelled: bool) -> (data: ^runs_screen.Data, ok: bool),
	cancel: proc(ctx: rawptr, run: u64) -> (code: u8, ok: bool),
}

// The rows, only then the cancel of run 2, its outcome and the rows after it.
follow_rows :: proc(view: View, memory: kit.Memory) -> int {
	data, ok := view.rows(view.ctx, false)
	if !ok {
		if data != nil {_ = print_rows(data, memory)}
		return fail("the runs were not shown")
	}
	if !print_rows(data, memory) {return 1}
	code, done := view.cancel(view.ctx, 2)
	if !done {return fail("no outcome")}
	if !kit.emit_step(Code_Line{code}, memory) {return 1}
	data, ok = view.rows(view.ctx, true)
	if !ok {
		if data != nil {_ = print_rows(data, memory)}
		return fail("run 2 did not show cancelled")
	}
	return 0 if print_rows(data, memory) else 1
}

// Takes snapshots until run 2 is held and run 1 has ended, or run 2 is
// cancelled. check.py made both.
live_rows :: proc(ctx: rawptr, cancelled: bool) -> (data: ^runs_screen.Data, ok: bool) {
	s := (^kit.Session)(ctx)
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(&s.model)
		got, has := appmodel.model_data(&s.model, "runs", runs_screen.Data)
		data = got if has else nil
		if has && !got.loading {
			if cancelled && has_row(got, 2, .Cancelled) {return got, true}
			if !cancelled && has_row(got, 2, .Running) && has_row(got, 1, .Completed) {return got, true}
		}
		time.sleep(10 * time.Millisecond)
	}
	return data, false
}

live_cancel :: proc(ctx: rawptr, run: u64) -> (code: u8, ok: bool) {
	s := (^kit.Session)(ctx)
	ticket, posted := appmodel.hub_post(s.hub, 0, runs_screen.VERB_CANCEL, run)
	if !posted {
		fmt.eprintln("driver: the cancel was refused")
		return
	}
	outcome := wait_outcome(&s.model, ticket) or_return
	return outcome.code, true
}

follow :: proc(s: ^kit.Session, user: rawptr) -> int {
	return follow_rows({ctx = s, rows = live_rows, cancel = live_cancel}, kit.live_memory())
}

// ---- the steps of follow under refused output --------------------------------

Control :: struct {
	before, after: ^runs_screen.Data, // lifetime: owned by the caller of traced
	memory:        kit.Memory,
	steps:         ^kit.Steps, // lifetime: owned by the caller of traced
}

noted_rows :: proc(ctx: rawptr, cancelled: bool) -> (data: ^runs_screen.Data, ok: bool) {
	c := (^Control)(ctx)
	return c.after if cancelled else c.before, true
}

noted_cancel :: proc(ctx: rawptr, run: u64) -> (code: u8, ok: bool) {
	kit.note_request((^Control)(ctx).steps, "cancel", run)
	return 0, true
}

follow_control :: proc(s: ^kit.Session, user: rawptr) -> int {
	c := (^Control)(user)
	return follow_rows({ctx = c, rows = noted_rows, cancel = noted_cancel}, c.memory)
}

synthetic_row :: proc(number: u64, workflow: string, state: runhome.State) -> (row: runs_screen.Row) {
	row.number, row.state = number, state
	row.workflow_n = copy(row.workflow[:], workflow)
	return
}

// A row before the cancel, the code line after it and the last row, each not
// written whole; then every line through short writes. check.py holds what each
// must have done.
records :: proc() -> int {
	// Quotes and a line separator, which stay inside their record.
	QUOTED :: "the \"daily\"\u2028plan"
	before := [?]runs_screen.Row{synthetic_row(2, "ask", .Running), synthetic_row(1, QUOTED, .Completed)}
	after := [?]runs_screen.Row{synthetic_row(2, "ask", .Cancelled), synthetic_row(1, QUOTED, .Completed)}
	first := runs_screen.Data{rows = before[:]}
	second := runs_screen.Data{rows = after[:]}
	cases := [?]struct {
		name:          string,
		whole, prefix: int,
		step:          int,
	}{
		{"first row cut", 0, 5, max(int)},
		{"second row unended", 1, kit.ALL, max(int)},
		{"code unended", 2, kit.ALL, max(int)},
		{"last row cut", 4, 5, max(int)},
		{"short writes", kit.ALL, 0, 3},
	}
	for c in cases {
		writer := kit.Faulty{whole = c.whole, prefix = c.prefix, step = c.step}
		noted: kit.Steps
		control := Control{before = &first, after = &second, memory = kit.live_memory(), steps = &noted}
		control.memory.out = kit.faulty(&writer)
		if !kit.traced(c.name, LIVE, follow_control, &control, &noted) {return 1}
	}
	return 0
}

runs :: proc(home: string) -> int {
	sources := [?]appmodel.Source{runs_screen.SCREEN.source}
	code, _ := kit.session_run(kit.production(), LIVE, {home = home}, sources[:], follow, nil)
	return code
}
