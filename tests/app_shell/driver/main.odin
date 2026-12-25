#+build darwin
// Driver of tests/app_shell/check.py. Every mode prints one JSON object per line
// and judges nothing: the expected values are in check.py. No window is ever
// shown, no menu is opened and HOME must lie below the given scratch folder.
//
// usage: driver pixels|native|status|runs SCRATCH
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import runs_screen "../../../odin/appscreens/runs"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import runhome "../../../odin/runhome"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

WAIT :: 30 * time.Second

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("usage: driver pixels|native|status|runs SCRATCH")}
	home := string(posix.getenv("HOME"))
	below := strings.concatenate({args[1], "/"}, context.temp_allocator)
	if !strings.has_prefix(home, below) {return fail("HOME is not below the scratch folder")}
	switch args[0] {
	case "pixels": return pixels()
	case "native": return native()
	case "status": return status()
	case "runs": return runs(home)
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

shot :: proc(sh: ^appshell.Shell, scale: int, name: string) -> bool {
	p, err := appshell.shell_capture(sh, 1380, 840, f64(scale))
	if err != .None {
		fmt.eprintfln("driver: capture failed: %v", err)
		return false
	}
	defer paint.release(&p)
	fmt.println(
		`{"shot":"`, name, `","scale":`, scale, `,"width":`, p.width, `,"height":`, p.height,
		`,"sidebar":`, pixel(&p, 10 * scale, 400 * scale),
		`,"canvas":`, pixel(&p, 210 * scale, 5 * scale),
		`,"bar_ink":`, bar_ink(&p, scale),
		`,"row_targets":`, row_targets(sh),
		`,"commands":`, len(ui.window_commands(&sh.scene)),
		`,"labels":`, sh.frame.label_count,
		`}`, sep = "",
	)
	return true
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
	sh:         ^appshell.Shell, // lifetime: owned by native
	generation: u64, // of the last counted frame
	counted:    bool, // a frame of this session
	reopened:   bool,
	frames:     int,
	ended:      int,
	failed:     int,
	shown:      int, // turns that saw the window key, main or visible
}

native_turn :: proc(event: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	n := (^Native)(user)
	sh := n.sh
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
		n.counted = false
		if event.result.failure != .None {n.failed += 1}
	case .Idle:
		if n.ended == 1 && !n.reopened {
			n.reopened = true
			sh.intents.open = true
		}
	}
	return appshell.shell_turn(event, sh)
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
	fmt.println(
		`{"failure":"`, result.failure, `","frames":`, state.frames, `,"ended":`, state.ended,
		`,"failed":`, state.failed, `,"shown":`, state.shown,
		`,"forbidden":`, window.unattended_forbidden_count(), `}`, sep = "",
	)
	// A stalled scope keeps the window and its hooks: nothing may be freed then.
	if result.failure == .None {shell_close(hub, sh)}
	return 0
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
	fmt.println(
		`{"failure":"`, result.failure, `","begin":"`, state.begin, `","attach":"`, state.attached,
		`","updates":`, state.count, `,"first":"`, state.updates[0], `","second":"`, state.updates[1],
		`","detach":"`, state.detached, `"}`, sep = "",
	)
	return 0
}

// ---- real store, hub and supervisor ------------------------------------------

// Takes snapshots until the run has the state. False after WAIT.
wait_for :: proc(model: ^appmodel.Model, number: u64, state: runhome.State) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(model)
		if data, ok := appmodel.model_data(model, "runs", runs_screen.Data); ok && !data.loading {
			for row in data.rows {
				if row.number == number && row.state == state {return true}
			}
		}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

print_rows :: proc(model: ^appmodel.Model) {
	data, ok := appmodel.model_data(model, "runs", runs_screen.Data)
	if !ok {return}
	#reverse for &row in data.rows {
		fmt.println(
			`{"run":`, row.number, `,"workflow":"`, string(row.workflow[:row.workflow_n]),
			`","state":"`, runhome.state_name(row.state), `"}`, sep = "",
		)
	}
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

// Run 1 has ended and run 2 is held by its agent; check.py made both.
follow :: proc(hub: ^appmodel.Hub, model: ^appmodel.Model) -> int {
	if !wait_for(model, 2, .Running) || !wait_for(model, 1, .Completed) {
		print_rows(model)
		return fail("the runs were not shown")
	}
	print_rows(model)
	ticket, posted := appmodel.hub_post(hub, 0, runs_screen.VERB_CANCEL, 2)
	if !posted {return fail("the cancel was refused")}
	outcome, done := wait_outcome(model, ticket)
	if !done {return fail("no outcome")}
	fmt.println(`{"code":`, outcome.code, `}`, sep = "")
	if !wait_for(model, 2, .Cancelled) {
		print_rows(model)
		return fail("run 2 did not show cancelled")
	}
	print_rows(model)
	return 0
}

runs :: proc(home: string) -> int {
	supervisor, opened := appservice.open(posix.FD(-1), appservice.DEFAULT_TIMING, context.allocator)
	if !opened {return fail("no supervisor")}
	sources := [?]appmodel.Source{runs_screen.SCREEN.source}
	hub, made := appmodel.hub_create({home = home}, sources[:], context.allocator)
	if !made {return fail("no hub")}
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) != .None {return fail("no worker")}
	model := appmodel.Model{hub = hub}
	code := follow(hub, &model)
	// The process ends here: a worker that did not stop keeps the hub.
	if !appservice.shutdown(supervisor, 10_000) {return fail("the worker did not stop")}
	appmodel.model_destroy(&model)
	appmodel.hub_destroy(hub)
	return code
}
