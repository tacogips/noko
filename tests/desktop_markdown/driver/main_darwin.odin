#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import appshell "../../../odin/appshell"
import runs "../../../odin/appscreens/runs"
import timeline "../../../odin/appscreens/timeline"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../../app_shell/kit"

WIDTH :: 1120
HEIGHT :: 650
NARROW :: 670
PANE_X :: 440
LINES_Y :: HEIGHT - 240 + 28
WAIT :: 5 * time.Second
TARGET_RUN :: u64(2)
PROBE :: "Timeline heading"
NOT_STORED :: "The output of this step is not stored."
DAMAGED :: "The stored output does not match the run and is not shown."
SCREENS := [?]appshell.Screen{runs.SCREEN, timeline.SCREEN}

Desk_State :: struct {
	open, refresh, quit, queued: u64,
	mode, journal, backup, damage: string,
	attached, detached: bool,
}

menu_ids :: proc(s: ^Desk_State, spec: status_item.Spec) -> bool {
	s.open, s.refresh, s.quit = 0, 0, 0
	for section in spec.sections {
		for row in section.rows {
			if !row.enabled {continue}
			switch row.title {
			case "Open Noko": s.open = row.id
			case "Refresh": s.refresh = row.id
			case "Quit Noko": s.quit = row.id
			}
		}
	}
	return s.open != 0 && s.refresh != 0 && s.quit != 0
}

attach :: proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {
	s := (^Desk_State)(user)
	s.attached = menu_ids(s, spec)
	return {}, s.attached
}

update :: proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool {
	return menu_ids((^Desk_State)(user), spec)
}

detach :: proc(user: rawptr, h: status_item.Handle) {
	(^Desk_State)(user).detached = true
}

poll :: proc(user: rawptr, h: status_item.Handle) -> (u64, bool) {
	s := (^Desk_State)(user)
	id := s.queued
	s.queued = 0
	return id, id != 0
}

pump :: proc(user: rawptr, wait_ms: int) -> bool {
	time.sleep(time.Millisecond)
	return true
}

fail :: proc(reason: string) -> window.Result {
	fmt.eprintfln("desktop markdown: %s", reason)
	return {failure = .Draw_Rejected}
}

click :: proc(sh: ^appshell.Shell, x, y: f64) {
	appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
}

target :: proc(sh: ^appshell.Shell, kind: u8, key: u64) -> bool {
	for c in ui.window_commands(&sh.scene) {
		if c.kind != .Target || u64(c.id) != (u64(kind) << 56 | key) {continue}
		click(sh, f64(c.rect.left + c.rect.width / 2), f64(c.rect.top + c.rect.height / 2))
		return true
	}
	return false
}

frame :: proc(sh: ^appshell.Shell, width: f64 = WIDTH) -> bool {
	p, err := appshell.shell_capture(sh, width, HEIGHT, 1)
	if err != .None {return false}
	paint.release(&p)
	return sh.content_valid && sh.frame.dropped == 0
}

label :: proc(sh: ^appshell.Shell, text: string) -> (paint.Label, bool) {
	for l in sh.frame.labels[:sh.frame.label_count] {
		if l.text == text {return l, true}
	}
	return {}, false
}

wait_label :: proc(sh: ^appshell.Shell, text: string, width: f64 = WIDTH) -> bool {
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if !frame(sh, width) {return false}
		if _, ok := label(sh, text); ok {return true}
	}
	return false
}

dispatches :: proc(sh: ^appshell.Shell) -> u64 {
	h := sh.model.hub
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	return h.next_ticket
}

pixel :: proc(p: ^paint.Pixels, x, y: int) -> [4]u8 {
	at := y * p.stride + x * 4
	return {p.data[at], p.data[at + 1], p.data[at + 2], p.data[at + 3]}
}

Shot :: struct {
	phase: string,
	width, scale, rows: int,
	clicks: int,
	dispatches: u64,
}

image :: proc(sh: ^appshell.Shell, width, scale: int, phase: string, inert: bool) -> bool {
	p, err := appshell.shell_capture(sh, f64(width), HEIGHT, f64(scale))
	if err != .None {return false}
	defer paint.release(&p)
	if p.width != width * scale || p.height != HEIGHT * scale || sh.frame.dropped != 0 {return false}
	heading, h := label(sh, PROBE)
	plain, a := label(sh, "Plain e\u0301 日本語")
	bullet, b := label(sh, "Indented item")
	quote, q := label(sh, "Quoted text")
	code, c := label(sh, "    [literal](file:///no-code)")
	if !(h && a && b && q && c) {return false}
	if heading.size_pt != 14 || plain.size_pt != 11 || plain.baseline.x != PANE_X + 16 ||
	   bullet.baseline.x <= plain.baseline.x || quote.baseline.x <= plain.baseline.x ||
	   code.baseline.x != plain.baseline.x + 6 {return false}
	qy, cy, py := int(quote.baseline.y) - 5, int(code.baseline.y) - 5, int(plain.baseline.y) - 5
	// Inspect the quote rule, code fill and the outside of the pane's content
	// in the captured pixels, away from glyph advances.
	if pixel(&p, 456 * scale, qy * scale) == pixel(&p, 453 * scale, qy * scale) ||
	   pixel(&p, (width - 20) * scale, cy * scale) == pixel(&p, (width - 20) * scale, py * scale) ||
	   pixel(&p, (width - 10) * scale, cy * scale) != pixel(&p, (width - 10) * scale, py * scale) {
		return false
	}
	rows, clicks := 0, 0
	for l in sh.frame.labels[:sh.frame.label_count] {
		if l.clip.top != LINES_Y {continue}
		rows += 1
		if l.clip.left != PANE_X || l.clip.width != f32(width - PANE_X) ||
		   l.clip.top + l.clip.height != HEIGHT {return false}
	}
	if rows < 9 || rows > 13 {return false}
	if width == NARROW {
		clipped := false
		for l in sh.frame.labels[:sh.frame.label_count] {
			if l.clip.top == LINES_Y && strings.has_prefix(l.text, "xxxxxxxx") && strings.has_suffix(l.text, "…") {
				clipped = true
			}
		}
		if !clipped {return false}
	}
	for c in ui.window_commands(&sh.scene) {
		if c.kind == .Target && c.rect.top >= LINES_Y && c.rect.left >= PANE_X {return false}
	}
	before := dispatches(sh)
	if inert {
		for text in ([?]string{"Web label", "Image alt", "File label", "Script label", "<b>HTML literal</b>"}) {
			l, found := label(sh, text)
			if !found {return false}
			x, y := l.baseline.x + 5, l.baseline.y - 5
			if ui.window_pick(&sh.scene, {f32(x), f32(y)}).id != ui.NO_ID {return false}
			click(sh, x, y)
			clicks += 1
		}
		_ = appshell.shell_turn({phase = .Live}, sh)
	}
	after := dispatches(sh)
	return after == before && kit.emit(Shot{phase, width, scale, rows, clicks, after - before}, context.temp_allocator)
}

scroll :: proc(sh: ^appshell.Shell, amount: f64) {
	appshell.shell_scroll(sh, {x = 530, y = HEIGHT - 70, dy = amount, precise = true})
}

wait_ready :: proc(sh: ^appshell.Shell) -> bool {
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if !frame(sh) {return false}
		if data, ok := appmodel.model_data(&sh.model, runs.SCREEN.source.id, runs.Data); ok {
			if len(data.rows) == 2 {return true}
		}
	}
	return false
}

attempt :: proc(sh: ^appshell.Shell, n: u64) -> bool {
	key, ok := timeline.show_key(TARGET_RUN, n)
	return ok && target(sh, 2, key)
}

refuses_damaged_output :: proc(sh: ^appshell.Shell) -> bool {
	if !wait_label(sh, DAMAGED) {return false}
	got, ok := appmodel.model_data(&sh.model, timeline.SCREEN.source.id, timeline.Data)
	if !ok || got.run != TARGET_RUN || got.attempt != 2 || got.output != .Damaged ||
	   len(got.lines) != 0 || len(got.styles) != 0 {return false}
	for l in sh.frame.labels[:sh.frame.label_count] {
		if l.clip.top == LINES_Y {return false}
	}
	for c in ui.window_commands(&sh.scene) {
		if c.kind == .Target && c.rect.top >= LINES_Y && c.rect.left >= PANE_X {return false}
	}
	return true
}

lines_ok :: proc(sh: ^appshell.Shell) -> bool {
	data, ok := appmodel.model_data(&sh.model, timeline.SCREEN.source.id, timeline.Data)
	if !ok || data.output != .Shown || len(data.lines) < 200 || len(data.styles) != len(data.lines) {return false}
	if data.lines[2] != "" || data.styles[2].block != .Plain {return false}
	redactions := 0
	literal_tail := false
	saw_wrap, combining_at_edge := false, false
	for line, i in data.lines {
		if strings.contains(line, "sk-") || strings.contains(line, "127.0.0.1") ||
		   strings.contains(line, "destination-canary") {return false}
		if strings.contains(line, "[REDACTED]") {redactions += 1}
		if line == "    LAST [broken](file:///kept" {literal_tail = data.styles[i].block == .Code}
		if i > 0 && line == "語" && strings.has_suffix(data.lines[i - 1], "日e\u0301") {
			combining_at_edge = true
		}
		if i > 0 && data.styles[i].block == .Plain && data.lines[i - 1] == "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" {
			saw_wrap = true
		}
	}
	return redactions == 2 && literal_tail && saw_wrap && combining_at_edge
}

failed_refresh :: proc(sh: ^appshell.Shell, s: ^Desk_State) -> bool {
	journal, je := strings.clone_to_cstring(s.journal, context.temp_allocator)
	backup, be := strings.clone_to_cstring(s.backup, context.temp_allocator)
	damage, de := strings.clone_to_cstring(s.damage, context.temp_allocator)
	if je != nil || be != nil || de != nil {return false}
	// Only the disposable fixture is changed in this probe. Replace the file
	// with a truncated copy and restore the original inode after observing.
	if posix.rename(journal, backup) != 0 {return false}
	if posix.rename(damage, journal) != 0 {
		if posix.rename(backup, journal) != 0 {fmt.eprintln("desktop markdown: could not restore fixture")}
		return false
	}
	s.queued = s.refresh
	begun := time.tick_now()
	refused := false
	for time.tick_since(begun) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if !frame(sh) {break}
		health, has := appmodel.model_health(&sh.model, timeline.SCREEN.source.id)
		if !has || !health.failed {continue}
		retained, held := appmodel.model_data(&sh.model, timeline.SCREEN.source.id, timeline.Data)
		_, stale := label(sh, PROBE)
		refused = held && retained.output == .Shown && !stale &&
		          ui.window_pick(&sh.scene, {461, LINES_Y + 8}).id == ui.NO_ID
		break
	}
	restored := posix.rename(backup, journal) == 0
	if !restored || !refused {return false}
	s.queued = s.refresh
	return wait_label(sh, PROBE) &&
	       kit.emit(Shot{phase = "refresh", dispatches = dispatches(sh)}, context.temp_allocator)
}

offline_window :: proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr) -> window.Result {
	s := (^Desk_State)(user)
	sh := (^appshell.Shell)(data)
	s.queued = s.open
	request := turn({phase = .Idle}, data)
	if request.action != .Open {return fail("menu did not open")}
	host := (^paint.Host)(request.user)
	if !host.on_init(host, nil) || !wait_ready(sh) {return fail("Runs did not load")}
	if !target(sh, 1, TARGET_RUN) || !frame(sh) {return fail("could not select run in Runs")}
	// Runs verifies result blobs while reconstructing status. Timeline can
	// still read the intact journal and let the user inspect the attempt.
	damaged_output := s.mode != "clean" && s.mode != "refresh"
	run_status := "Run 2: Unreadable" if damaged_output else "Run 2: Completed"
	if _, selected := label(sh, run_status); !selected {return fail(run_status)}
	click(sh, 65, 98)
	if !wait_label(sh, "Timeline") || !target(sh, 1, TARGET_RUN) {return fail("could not select run in Timeline")}
	if !wait_label(sh, "q") || !attempt(sh, 2) {return fail("could not select stored attempt")}

	if s.mode == "refresh" {
		if !wait_label(sh, PROBE) || !failed_refresh(sh, s) {return fail("retained output after refresh failure")}
	} else if damaged_output {
		if !refuses_damaged_output(sh) {return fail("damaged output was not refused")}
		if !attempt(sh, 1) || !wait_label(sh, NOT_STORED) {return fail("could not inspect the literal attempt")}
		if !attempt(sh, 2) || !refuses_damaged_output(sh) {return fail("damaged output on reselection")}
		if !kit.emit(Shot{s.mode, WIDTH, 1, 0, 0, dispatches(sh)}, context.temp_allocator) {return fail("write refusal")}
	} else {
		if !wait_label(sh, PROBE) || !lines_ok(sh) {return fail("verified rows")}
		if !image(sh, WIDTH, 1, "normal", true) || !image(sh, WIDTH, 2, "retina", true) {return fail("frame styles, clips or targets")}
		request.hooks.resize(nil, request.user, {width = NARROW, height = HEIGHT, scale = 2})
		if !image(sh, NARROW, 1, "resize", false) {return fail("narrow pane")}
		// Simulate loss of the active display and return on a smaller one.
		request.hooks.visibility(nil, request.user, .Hidden)
		_ = turn({phase = .Live}, data)
		request.hooks.resize(nil, request.user, {width = NARROW, height = HEIGHT, scale = 2, revision = 2})
		request.hooks.visibility(nil, request.user, .Visible)
		if !wait_label(sh, PROBE, NARROW) || !image(sh, NARROW, 2, "display", false) {return fail("restored display")}
		if !frame(sh) {return fail("restore size")}
		for _ in 0 ..< 12 {scroll(sh, -10000)}
		if !frame(sh) {return fail("scroll")}
		if _, ok := label(sh, "    LAST [broken](file:///kept"); !ok {return fail("literal last row not visible")}
		if _, ok := label(sh, PROBE); ok {return fail("heading remained after scroll")}
		// A→B→A before taking another hub snapshot. A retained A must not
		// reappear after B has been dispatched, even if its reply is unread.
		if !attempt(sh, 1) || !frame(sh) {return fail("select literal")}
		if _, ok := label(sh, PROBE); ok {return fail("old result on literal selection")}
		if !attempt(sh, 2) || !frame(sh) {return fail("select stored again")}
		if _, ok := label(sh, PROBE); ok {return fail("old result on reselect")}
		if !wait_label(sh, PROBE) {return fail("new result or scroll reset")}
		if !attempt(sh, 1) || !wait_label(sh, NOT_STORED) ||
		   !attempt(sh, 2) || !wait_label(sh, PROBE) {return fail("literal refusal or reselect")}
		s.queued = s.refresh
		_ = turn({phase = .Live}, data)
	}

	host.on_close(host, nil, .Native_Closed)
	_ = turn({phase = .Ended}, data)
	s.queued = s.open
	request = turn({phase = .Idle}, data)
	if request.action != .Open {return fail("menu did not reopen")}
	host = (^paint.Host)(request.user)
	if !host.on_init(host, nil) {return fail("reopen visibility")}
	if damaged_output {
		if !refuses_damaged_output(sh) {return fail("damaged output after reopening")}
	} else if !wait_label(sh, PROBE) {return fail("result after reopening")}
	s.queued = s.quit
	action := turn({phase = .Live}, data).action
	if action != .Quit && action != .Close {return fail("menu did not quit")}
	host.on_close(host, nil, .Requested)
	_ = turn({phase = .Ended}, data)
	if action == .Close && turn({phase = .Idle}, data).action != .Quit {return fail("quit did not finish")}
	if !kit.emit(Shot{"quit", WIDTH, 1, 0, 0, dispatches(sh)}, context.temp_allocator) {return fail("write quit")}
	return {}
}

run :: proc(app: ^kit.Session, user: rawptr) -> int {
	desk := appshell.Desk{
		user = user, attach = attach, update = update, detach = detach,
		poll = poll, pump = pump, run = offline_window,
		config = {title = "Noko", width = WIDTH, height = HEIGHT},
	}
	sh, made := appshell.shell_create(SCREENS[:], app.hub, desk, context.allocator)
	if !made {return 1}
	defer appshell.shell_destroy(sh)
	result := appshell.shell_run(sh)
	if result.failure != .None || !(^Desk_State)(user).detached {
		fmt.eprintfln("desktop markdown: shell stopped with %v", result.failure)
		return 1
	}
	return 0
}

literal_result :: proc(app: ^kit.Session, reader: ^timeline.Reader, want: timeline.Output_State, token: string) -> bool {
	key, ok := timeline.show_key(TARGET_RUN, 2)
	if !ok || timeline.reader_act(reader, {verb = timeline.VERB_SHOW, key = key}) != 0 {return false}
	snapshot, draft, made := appmodel.snapshot_begin(app.hub)
	if !made {return false}
	published := false
	defer if !published {appmodel.snapshot_free(snapshot, app.hub.allocator)}
	problem: appmodel.Problem
	if timeline.reader_read(reader, true, nil, &draft, &problem) != .Published {return false}
	appmodel.hub_publish(app.hub, 1, snapshot, draft)
	published = true
	// The caller owns a separate hub with no worker. Take and discard the
	// snapshot there; this read cannot replace data in the offscreen journey.
	_ = appmodel.model_take(&app.model)
	got, present := appmodel.model_data(&app.model, timeline.SCREEN.source.id, timeline.Data)
	if !present || got.output != want {return false}
	if want == .Withheld {return len(got.lines) == 0 && len(got.styles) == 0}
	for line in got.lines {
		if line == token {return true}
	}
	return false
}

literal_probe :: proc(home: string) -> bool {
	sources := [?]appmodel.Source{runs.SCREEN.source, timeline.SCREEN.source}
	hub, ok := appmodel.hub_create({home = home}, sources[:], context.allocator)
	if !ok {return false}
	defer appmodel.hub_destroy(hub)
	app := kit.Session{hub = hub, model = {hub = hub}}
	defer appmodel.model_destroy(&app.model)
	literals := [?]string{"fixture", "fixture-long", "line-secret\r\ncontinued"}
	r, opened := timeline.reader_open(timeline.native_store(), home, context.allocator, literals[:])
	if !opened {return false}
	defer timeline.reader_close(r)
	if !literal_result(&app, r, .Shown, "Registered [REDACTED] [REDACTED]") {return false}
	// Every x expands to the marker. The verified agent result fits its kind
	// bound, but the expanded text does not.
	expanding := [?]string{"x"}
	second, ready := timeline.reader_open(timeline.native_store(), home, context.allocator, expanding[:])
	if !ready {return false}
	defer timeline.reader_close(second)
	if !literal_result(&app, second, .Withheld, "") {return false}

	refusal := kit.Refusing{left = kit.ALL, backing = context.allocator}
	// lifetime: refusal owns the allocation policy until the reader closes.
	limited, started := timeline.reader_open(timeline.native_store(), home, kit.refusing(&refusal))
	if !started {return false}
	defer timeline.reader_close(limited)
	if !literal_result(&app, limited, .Shown, PROBE) {return false}
	refusal.left = 0
	if !literal_result(&app, limited, .Withheld, "") {return false}
	refusal.left = kit.ALL
	return literal_result(&app, limited, .Shown, PROBE)
}

main :: proc() {
	if len(os.args) != 3 && len(os.args) != 6 {os.exit(2)}
	state := Desk_State{mode = os.args[1]}
	if state.mode == "literals" {
		os.exit(0 if literal_probe(os.args[2]) && kit.emit(Shot{phase = "literals"}, context.temp_allocator) else 1)
	}
	if state.mode == "refresh" && len(os.args) == 6 {
		state.journal, state.backup, state.damage = os.args[3], os.args[4], os.args[5]
	} else {
		if len(os.args) != 3 {os.exit(2)}
		switch state.mode {
		case "clean", "digest", "invalid-utf8", "over-limit", "short-result", "missing-result":
		case: os.exit(2)
		}
	}
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(SCREENS[:], &sources)
	if !fits {os.exit(1)}
	code, end := kit.session_run(kit.production(), {grace_ms = 3000, visible = true}, {home = os.args[2]}, listed, run, &state)
	if end != .Stopped {
		fmt.eprintfln("desktop markdown: reader shutdown %v", reflect.enum_string(end))
		os.exit(1)
	}
	os.exit(code)
}
