#+test
#+build darwin
package appshell

import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

import appmodel "../appmodel"
import appservice "../appservice"
import paint "../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../vendor/emaki/odin/gekko/status_item"
import txt "../../vendor/emaki/odin/gekko/text"
import ui "../../vendor/emaki/odin/gekko/ui"
import window "../../vendor/emaki/odin/gekko/window"

// ---- a fake screen ------------------------------------------------------------

@(private = "file")
Seen :: struct {
	section: int,
	kind:    Event_Kind,
	target:  Target,
	key:     u16,
	open:    u64,
}

@(private = "file")
Probe :: struct {
	seen:        [dynamic]Seen,
	hide_first:  bool,
	break_build: bool,
	menu_rows:   int,
	badge:       int,
}

@(private = "file")
probe: ^Probe // set for the length of one test; tests run one at a time

@(private = "file")
probe_create :: proc(a: mem.Allocator) -> (rawptr, bool) {
	return probe, true
}

@(private = "file")
probe_destroy :: proc(state: rawptr, a: mem.Allocator) {}

// Target 1 covers (210, 100) to (310, 130), target 2 (210, 200) to (310, 230).
@(private = "file")
probe_build :: proc(state: rawptr, v: ^View, f: ^Frame) {
	p := (^Probe)(state)
	if !p.hide_first {
		frame_target(f, {v.area.left + 10, 100, 100, 30}, {1, 1}, v.theme.subtle)
	}
	frame_target(f, {v.area.left + 10, 200, 100, 30}, {1, 2}, v.theme.subtle)
	frame_label(f, "probe screen", .Body, v.area.left + 10, 40, 300, v.theme.ink)
	if p.break_build {
		_ = ui.pop_clip(f.scene)
	}
}

@(private = "file")
probe_event :: proc(state: rawptr, v: ^View, e: Event) -> bool {
	p := (^Probe)(state)
	append(&p.seen, Seen{section = v.section, kind = e.kind, target = e.target, key = e.key, open = e.open})
	return false
}

@(private = "file")
probe_menu :: proc(state: rawptr, v: ^View, m: ^Menu) {
	p := (^Probe)(state)
	m.badge += p.badge
	names := [?]string{"row one", "row two", "row three", "row four", "row five", "row six", "row seven"}
	for i in 0 ..< min(p.menu_rows, len(names)) {
		menu_add(m, names[i], u64(10 * (v.section + 1) + i))
	}
}

@(private = "file")
dummy_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {return nil, true}
@(private = "file")
dummy_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return .Unchanged
}
@(private = "file")
dummy_close :: proc(state: rawptr) {}

@(private = "file")
probe_screen :: proc(id, title: string) -> Screen {
	return Screen {
		title = title,
		source = {id = id, open = dummy_open, read = dummy_read, close = dummy_close, visible_ms = 100, hidden_ms = 100},
		create = probe_create,
		destroy = probe_destroy,
		build = probe_build,
		event = probe_event,
		menu = probe_menu,
	}
}

// ---- a fake desk --------------------------------------------------------------

@(private = "file")
Fake_Desk :: struct {
	refuse_attach: bool,
	events:        [dynamic]u64, // menu ids that the next poll returns
	updates:       int,
	ran:           bool,
	detached:      bool,
	last_wait:     int,
	title:         strings.Builder, // the last published title
	rows:          strings.Builder, // "id:title:enabled;" of the last published spec
	script:        proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell),
	t:             ^testing.T,
}

@(private = "file")
record :: proc(f: ^Fake_Desk, spec: status_item.Spec) {
	strings.builder_reset(&f.title)
	strings.write_string(&f.title, spec.title)
	strings.builder_reset(&f.rows)
	for section in spec.sections {
		for row in section.rows {
			strings.write_u64(&f.rows, row.id)
			strings.write_byte(&f.rows, ':')
			strings.write_string(&f.rows, row.title)
			strings.write_string(&f.rows, row.enabled ? ":on;" : ":off;")
		}
		strings.write_byte(&f.rows, '|')
	}
}

@(private = "file")
fake_desk :: proc(f: ^Fake_Desk) -> Desk {
	return Desk {
		user = f,
		attach = proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {
			f := (^Fake_Desk)(user)
			if f.refuse_attach {return {}, false}
			record(f, spec)
			return {slot = 1, lifetime = 1}, true
		},
		update = proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool {
			f := (^Fake_Desk)(user)
			f.updates += 1
			record(f, spec)
			return true
		},
		detach = proc(user: rawptr, h: status_item.Handle) {
			(^Fake_Desk)(user).detached = true
		},
		poll = proc(user: rawptr, h: status_item.Handle) -> (u64, bool) {
			f := (^Fake_Desk)(user)
			if len(f.events) == 0 {return 0, false}
			id := f.events[0]
			ordered_remove(&f.events, 0)
			return id, true
		},
		pump = proc(user: rawptr, wait_ms: int) -> bool {
			(^Fake_Desk)(user).last_wait = wait_ms
			return true
		},
		run = proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr) -> window.Result {
			f := (^Fake_Desk)(user)
			f.ran = true
			if f.script != nil {f.script(f.t, f, (^Shell)(data))}
			return {}
		},
		config = {title = "Noko", width = 1380, height = 840},
	}
}

@(private = "file")
desk_done :: proc(f: ^Fake_Desk) {
	delete(f.events)
	strings.builder_destroy(&f.title)
	strings.builder_destroy(&f.rows)
}

@(private = "file")
Rig :: struct {
	probe: Probe,
	desk:  Fake_Desk,
	hub:   ^appmodel.Hub,
	sh:    ^Shell,
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, screens := 1) {
	probe = &r.probe
	all := [?]Screen{probe_screen("a", "Alpha"), probe_screen("b", "Beta")}
	sources: [MAX_SCREENS]appmodel.Source
	list, listed := screen_sources(all[:screens], &sources)
	testing.expect(t, listed)
	hub, made := appmodel.hub_create({}, list, context.allocator)
	testing.expect(t, made)
	r.hub = hub
	sh, ok := shell_create(all[:screens], hub, fake_desk(&r.desk), context.allocator)
	testing.expect(t, ok)
	r.sh = sh
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	delete(r.probe.seen)
	desk_done(&r.desk)
	probe = nil
}

@(private = "file")
press_release :: proc(sh: ^Shell, down_x, down_y, up_x, up_y: f64) {
	shell_pointer(sh, {kind = .Down, x = down_x, y = down_y})
	shell_pointer(sh, {kind = .Up, x = up_x, y = up_y})
}

@(private = "file")
count_kind :: proc(p: ^Probe, kind: Event_Kind) -> (n: int) {
	for s in p.seen {
		if s.kind == kind {n += 1}
	}
	return
}

// ---- the frame on its own -----------------------------------------------------

@(private = "file")
Bare :: struct {
	scene: ui.Window,
	frame: ^Frame,
}

@(private = "file")
bare_open :: proc(t: ^testing.T, b: ^Bare, width, height: f32) {
	ui.window_init(&b.scene, context.allocator)
	b.frame = new(Frame)
	testing.expect(t, frame_init(b.frame, context.allocator))
	viewport := ui.Rect{0, 0, width, height}
	testing.expect_value(t, ui.begin_frame(&b.scene, viewport), ui.Frame_Error.None)
	frame_reset(b.frame, &b.scene, viewport)
}

@(private = "file")
bare_close :: proc(b: ^Bare) {
	frame_destroy(b.frame)
	free(b.frame)
	ui.window_close(&b.scene)
}

@(test)
frame_text :: proc(t: ^testing.T) {
	b: Bare
	bare_open(t, &b, 100000, 600)
	defer bare_close(&b)
	f := b.frame
	white := ui.Color{1, 1, 1, 1}
	long := strings.repeat("あ", 667) // 2001 bytes
	defer delete(long)
	inputs := [?]string{"a\nb", "x\u2028y", "q\xffz", "t\tu\x7f", long}
	for text, i in inputs {
		frame_label(f, text, .Body, 0, f32(20 + 20 * i), 90000, white)
	}
	testing.expect_value(t, f.label_count, len(inputs))
	for label in f.labels[:f.label_count] {
		testing.expect_value(t, txt.validate_line_text(label.text), txt.Error.None)
		testing.expect(t, utf8.valid_string(label.text))
	}
	testing.expect_value(t, f.labels[0].text, "a b")
	testing.expect_value(t, f.labels[1].text, "x y")
	testing.expect_value(t, f.labels[2].text, "q?z")
	testing.expect_value(t, f.labels[3].text, "t u ")
	// 1024 bytes hold 341 whole three byte characters.
	testing.expect_value(t, len(f.labels[4].text), 1023)
}

@(test)
frame_limits :: proc(t: ^testing.T) {
	b: Bare
	bare_open(t, &b, 400, 300)
	defer bare_close(&b)
	f := b.frame
	for _ in 0 ..< 2000 {
		frame_label(f, "row", .Body, 4, 20, 100, {1, 1, 1, 1})
	}
	testing.expect_value(t, f.label_count, 512)
	testing.expect_value(t, f.dropped, 1488)
	for _ in 0 ..< 1100 {
		frame_rect(f, {0, 0, 10, 10}, {1, 0, 0, 1})
	}
	testing.expect_value(t, f.quads, 1024)
	testing.expect_value(t, f.dropped, 1488 + 76)
	_, err := ui.commit_frame(&b.scene)
	testing.expect_value(t, err, ui.Frame_Error.None)
	painter: paint.Painter
	testing.expect_value(t, paint.init(&painter, {max_quads = MAX_QUADS, max_labels = MAX_LABELS}), paint.Error.None)
	defer paint.destroy(&painter)
	pixels, perr := paint.capture(&painter, paint.Scene{scene = &b.scene, generation = 1, width = 400, height = 300, scale = 1, clear = {0, 0, 0, 1}, labels = f.labels[:f.label_count]})
	defer paint.release(&pixels)
	testing.expect_value(t, perr, paint.Error.None)
}

@(test)
label_clip :: proc(t: ^testing.T) {
	b: Bare
	bare_open(t, &b, 800, 600)
	defer bare_close(&b)
	f := b.frame
	testing.expect(t, frame_push_clip(f, {0, 0, 100, 50}))
	frame_label(f, "inside", .Body, 4, 30, 500, {1, 1, 1, 1})
	frame_label(f, "below", .Body, 4, 200, 500, {1, 1, 1, 1})
	testing.expect_value(t, f.label_count, 1)
	testing.expect_value(t, f.labels[0].clip, ui.Rect{0, 0, 100, 50})
	testing.expect(t, frame_push_clip(f, {50, 0, 200, 600}))
	frame_label(f, "nested", .Body, 60, 30, 500, {1, 1, 1, 1})
	testing.expect_value(t, f.label_count, 2)
	testing.expect_value(t, f.labels[1].clip, ui.Rect{50, 0, 50, 50})
	frame_pop_clip(f)
	frame_pop_clip(f)
	frame_label(f, "open", .Body, 4, 200, 500, {1, 1, 1, 1})
	testing.expect_value(t, f.labels[2].clip, ui.Rect{0, 0, 800, 600})
	// A negative extent draws nothing and counts nothing.
	frame_rect(f, {10, 10, -5, 5}, {1, 1, 1, 1})
	testing.expect_value(t, f.quads, 0)
	testing.expect_value(t, f.dropped, 0)
}

@(test)
ellipsis :: proc(t: ^testing.T) {
	b: Bare
	bare_open(t, &b, 800, 600)
	defer bare_close(&b)
	f := b.frame
	long :: "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz"
	frame_label(f, long, .Body, 0, 20, 80, {1, 1, 1, 1})
	frame_label(f, "ab", .Body, 0, 40, 80, {1, 1, 1, 1})
	testing.expect_value(t, f.label_count, 2)
	cut := f.labels[0].text
	testing.expect(t, strings.has_suffix(cut, "…"), cut)
	testing.expect(t, len(cut) > len("…") && len(cut) < len(long), cut)
	testing.expect(t, strings.has_prefix(long, cut[:len(cut) - len("…")]), cut)
	metrics, err := txt.font_measure(&f.fonts[.Body], cut)
	testing.expect_value(t, err, txt.Error.None)
	testing.expect(t, metrics.advance <= 80, cut)
	testing.expect_value(t, f.labels[1].text, "ab")
}

// ---- the confirmation --------------------------------------------------------

// True, the labels, the number of targets and the kind of the first one, for one
// question in a bar of this width, after filling the frame with `filled` labels
// and cutting it at cut. The lines are copies; on an allocation failure the test
// fails and they are empty.
@(private = "file")
confirm_case :: proc(t: ^testing.T, question: string, bar_width: f32, cut: f32 = 600, filled := 0) -> (whole: bool, lines: [2]string, targets: int, first: u8) {
	b: Bare
	bare_open(t, &b, 800, 600)
	defer bare_close(&b)
	f := b.frame
	for _ in 0 ..< filled {
		frame_label(f, "x", .Body, 0, 20, 100, {1, 1, 1, 1})
	}
	theme := theme_for(false)
	pushed := frame_push_clip(f, {0, 0, 800, cut})
	testing.expect(t, pushed)
	whole = frame_confirm(f, &theme, {0, 500, bar_width, 56}, {question = question, yes = "Yes", keep = "Keep", yes_to = {1, 7}, keep_to = {2, 7}})
	frame_pop_clip(f)
	for i in 0 ..< min(f.label_count - filled, len(lines)) {
		// Borrowed from the frame that closes here.
		copied, err := strings.clone(f.labels[filled + i].text, context.temp_allocator)
		if !testing.expect(t, err == nil, "cannot copy a line") {return false, {}, 0, 0}
		lines[i] = copied
	}
	if f.target_count > 0 {first = target_of(f.targets[0]).kind}
	return whole, lines, f.target_count, first
}

// The baselines of the first two labels of a confirmation cut at cut.
@(private = "file")
confirm_baselines :: proc(t: ^testing.T, question: string, cut: f32) -> (out: [2]f32) {
	b: Bare
	bare_open(t, &b, 800, 600)
	defer bare_close(&b)
	theme := theme_for(false)
	testing.expect(t, frame_push_clip(b.frame, {0, 0, 800, cut}))
	frame_confirm(b.frame, &theme, {0, 500, 800, 56}, {question = question, yes = "Yes", keep = "Keep", yes_to = {1, 7}, keep_to = {2, 7}})
	frame_pop_clip(b.frame)
	if testing.expect(t, b.frame.label_count >= 2) {
		for i in 0 ..< 2 {out[i] = f32(b.frame.labels[i].baseline.y)}
	}
	return
}

@(test)
confirm_only_whole :: proc(t: ^testing.T) {
	short :: "Remove profile work-alpha?"
	whole, lines, targets, _ := confirm_case(t, short, 800)
	testing.expect(t, whole)
	testing.expect_value(t, lines[0], short)
	testing.expect_value(t, targets, 2)
	// Beside two buttons only 56 points are left: no Yes, only Keep.
	whole, lines, targets, _ = confirm_case(t, short, 400)
	testing.expect(t, !whole)
	testing.expect_value(t, lines[1], PROMPT_REVEAL)
	testing.expect_value(t, targets, 1)
	// A longer question takes two lines and stays complete.
	words, words_err := strings.repeat("word ", 16, context.temp_allocator)
	if !testing.expect(t, words_err == nil) {return}
	two, two_err := strings.concatenate({words, "end?"}, context.temp_allocator)
	if !testing.expect(t, two_err == nil) {return}
	whole, lines, targets, _ = confirm_case(t, two, 800)
	testing.expect(t, whole)
	testing.expect(t, lines[0] != "" && lines[1] != "")
	joined, joined_err := strings.concatenate({lines[0], " ", lines[1]}, context.temp_allocator)
	if !testing.expect(t, joined_err == nil) {return}
	testing.expect_value(t, joined, two)
	// More than two lines hold is never confirmable.
	long, long_err := strings.repeat("word ", 80, context.temp_allocator)
	if !testing.expect(t, long_err == nil) {return}
	whole, _, targets, _ = confirm_case(t, long, 800)
	testing.expect(t, !whole)
	testing.expect_value(t, targets, 1)
	// Wide, with only the foot of the buttons cut (the bar starts at 500, they
	// end at 544): no Yes, and both the question and the advice are whole. The one
	// target is Keep, whose title is whole.
	cut_kind: u8
	whole, lines, targets, cut_kind = confirm_case(t, short, 800, cut = 543)
	testing.expect(t, !whole)
	testing.expect_value(t, targets, 1)
	testing.expect_value(t, cut_kind, u8(2)) // Keep
	testing.expect_value(t, lines[0], short)
	testing.expect_value(t, lines[1], PROMPT_REVEAL)
	for baseline, i in confirm_baselines(t, short, 543) {
		size := f32(14) if i == 0 else f32(11)
		testing.expect(t, baseline - size >= 500 - 0.01 && baseline + 0.4 * size <= 543 + 0.01)
	}
	// Room for one line only: the advice. Keep's title would end at 538.6, below
	// the clip, so it has neither a label nor a target.
	whole, lines, targets, _ = confirm_case(t, short, 800, cut = 530)
	testing.expect(t, !whole)
	testing.expect_value(t, lines[0], PROMPT_REVEAL)
	testing.expect_value(t, lines[1], "")
	testing.expect_value(t, targets, 0)
	// The whole bar again.
	whole, _, targets, _ = confirm_case(t, short, 800, cut = 600)
	testing.expect(t, whole)
	testing.expect_value(t, targets, 2)
	// Labels left for the question and Keep only: Yes gets no target without
	// its title.
	kind: u8
	whole, _, targets, kind = confirm_case(t, short, 800, filled = MAX_LABELS - 2)
	testing.expect(t, !whole)
	testing.expect_value(t, targets, 1)
	testing.expect_value(t, kind, u8(2)) // Keep
}

// ---- input ------------------------------------------------------------------

@(test)
click_needs_same_target :: proc(t: ^testing.T) {
	r: Rig
	rig_open(t, &r)
	defer rig_close(&r)
	shell_build(r.sh, 1380, 840)
	press_release(r.sh, 260, 115, 260, 215)
	testing.expect_value(t, count_kind(&r.probe, .Click), 0)
	press_release(r.sh, 260, 115, 600, 600)
	testing.expect_value(t, count_kind(&r.probe, .Click), 0)
	press_release(r.sh, 260, 215, 262, 217)
	testing.expect_value(t, count_kind(&r.probe, .Click), 1)
	testing.expect_value(t, r.probe.seen[len(r.probe.seen) - 1].target, Target{1, 2})
	// The sidebar is the shell's own: the screen hears nothing of it.
	press_release(r.sh, 100, 60, 100, 60)
	testing.expect_value(t, count_kind(&r.probe, .Click), 1)
	testing.expect_value(t, cross_section_cases(t), 1)
}


// A captured content target belongs to the committed section, even across
// failed frames and a return to the original section.
@(private = "file")
cross_section_cases :: proc(t: ^testing.T) -> int {
	gap_cases := 0
	for scenario in 0 ..< 5 {
		r: Rig
		rig_open(t, &r, 2)
		shell_build(r.sh, 1380, 840)
		shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
		shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
		testing.expect_value(t, count_kind(&r.probe, .Hidden), 1)
		testing.expect_value(t, r.probe.seen[0].section, 0)
		testing.expect_value(t, r.sh.pressed, ui.NO_ID)
		shell_shown(r.sh)
		testing.expect_value(t, count_kind(&r.probe, .Shown), 0)
		if scenario == 3 {
			// A press in the gap, before the next section is committed, must not
			// capture the old content target.
			testing.expect(t, !r.sh.content_valid)
			shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
			shell_build(r.sh, 1380, 840)
			testing.expect(t, r.sh.content_valid && !r.sh.dirty)
			shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
			testing.expect_value(t, count_kind(&r.probe, .Click), 0)
			gap_cases += 1
			rig_close(&r)
			continue
		}
		if scenario == 1 {shell_build(r.sh, 1380, 840)}
		if scenario == 2 {
			r.probe.break_build = true
			shell_build(r.sh, 1380, 840)
		}
		if scenario == 4 {
			shell_key(r.sh, {kind = .Down, key_code = window.KEY_1, modifiers = {.Command}})
		}
		shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
		testing.expect_value(t, count_kind(&r.probe, .Click), 0)
		if scenario == 2 {
			press_release(r.sh, 260, 115, 260, 115)
			testing.expect_value(t, count_kind(&r.probe, .Click), 0)
			shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
			r.probe.break_build = false
			shell_build(r.sh, 1380, 840)
			shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
			testing.expect_value(t, count_kind(&r.probe, .Click), 0)
		}
		if scenario == 1 {
			press_release(r.sh, 260, 115, 260, 115)
			testing.expect_value(t, count_kind(&r.probe, .Click), 1)
			testing.expect_value(t, r.probe.seen[len(r.probe.seen)-1].section, 1)
			shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
			r.sh.dirty = true
			shell_build(r.sh, 1380, 840)
			shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
			testing.expect_value(t, count_kind(&r.probe, .Click), 2)
			press_release(r.sh, 100, 60, 100, 60)
			testing.expect_value(t, r.sh.active, 0)
		}
		rig_close(&r)
	}
	return gap_cases
}

@(test)
target_gone_while_pressed :: proc(t: ^testing.T) {
	r: Rig
	rig_open(t, &r)
	defer rig_close(&r)
	shell_build(r.sh, 1380, 840)
	shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
	testing.expect(t, r.sh.pressed != ui.NO_ID)
	r.probe.hide_first = true
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	testing.expect_value(t, r.sh.pressed, ui.NO_ID)
	r.probe.hide_first = false
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
	testing.expect_value(t, count_kind(&r.probe, .Click), 0)
}

@(test)
keys :: proc(t: ^testing.T) {
	r: Rig
	rig_open(t, &r, 2)
	defer rig_close(&r)
	key :: proc(code: u16, command: bool, kind: window.Key_Kind = .Down) -> window.Key {
		return {kind = kind, key_code = code, modifiers = command ? window.Modifiers{.Command} : window.Modifiers{}}
	}
	testing.expect(t, shell_key(r.sh, key(window.KEY_2, true)))
	testing.expect_value(t, r.sh.active, 1)
	// Leaving a screen hides it.
	testing.expect_value(t, count_kind(&r.probe, .Hidden), 1)
	testing.expect_value(t, r.probe.seen[0].section, 0)
	testing.expect(t, shell_key(r.sh, key(window.KEY_1, true)))
	testing.expect_value(t, r.sh.active, 0)
	testing.expect(t, shell_key(r.sh, key(window.KEY_R, true)))
	testing.expect_value(t, r.hub.refresh, appmodel.Sections{0, 1})
	testing.expect(t, shell_key(r.sh, key(window.KEY_W, true)))
	testing.expect(t, shell_key(r.sh, key(window.KEY_Q, true)))
	testing.expect(t, r.sh.intents.quit)
	before := len(r.probe.seen)
	testing.expect(t, !shell_key(r.sh, key(window.KEY_UP, false, .Up)))
	testing.expect_value(t, len(r.probe.seen), before)
	shell_key(r.sh, key(window.KEY_UP, false))
	testing.expect_value(t, r.probe.seen[len(r.probe.seen) - 1].kind, Event_Kind.Key)
	testing.expect_value(t, r.probe.seen[len(r.probe.seen) - 1].key, u16(window.KEY_UP))
	// Command and a digit without a screen reaches the screen.
	shell_key(r.sh, key(window.KEY_3, true))
	testing.expect_value(t, r.probe.seen[len(r.probe.seen) - 1].key, u16(window.KEY_3))
}

// ---- menu and turns -----------------------------------------------------------

@(test)
menu_rows :: proc(t: ^testing.T) {
	r: Rig
	r.probe.menu_rows = 7
	r.probe.badge = 2
	rig_open(t, &r, 2)
	defer rig_close(&r)
	r.desk.t = t
	r.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
		testing.expect_value(t, strings.to_string(f.title), "Noko 4")
		testing.expect_value(
			t,
			strings.to_string(f.rows),
			"1:Open Noko:on;|100:row one:on;101:row two:on;102:row three:on;103:row four:on;104:row five:on;" +
			"105:row one:on;106:row two:on;107:row three:on;108:row four:on;109:row five:on;|2:Refresh:on;3:Quit Noko:on;|",
		)
		_ = shell_turn({phase = .Idle}, sh)
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, f.updates, 0)
		probe.badge = 0
		probe.menu_rows = 0
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, f.updates, 1)
		testing.expect_value(t, strings.to_string(f.title), "Noko")
		testing.expect_value(t, strings.to_string(f.rows), "1:Open Noko:on;|2:Refresh:on;3:Quit Noko:on;|")
		probe.menu_rows = 2
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, f.updates, 2)
		// Row 102 is the first row of the second screen.
		append(&f.events, 102)
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, sh.active, 1)
		last := probe.seen[len(probe.seen) - 1]
		testing.expect_value(t, last.kind, Event_Kind.Open_Key)
		testing.expect_value(t, last.open, u64(20))
		testing.expect_value(t, last.section, 1)
		// An id outside the published rows does nothing.
		seen := len(probe.seen)
		append(&f.events, 140)
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, len(probe.seen), seen)
	}
	result := shell_run(r.sh)
	testing.expect_value(t, result.failure, window.Failure.None)
	testing.expect(t, r.desk.ran && r.desk.detached)
}

@(test)
turn_reopens :: proc(t: ^testing.T) {
	r: Rig
	rig_open(t, &r)
	defer rig_close(&r)
	r.desk.t = t
	r.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
		first := shell_turn({phase = .Idle}, sh)
		testing.expect_value(t, f.last_wait, 1) // the open intent waits
		testing.expect_value(t, first.action, window.Resident_Action.Open)
		testing.expect(t, first.hooks.init != nil && first.hooks.pointer != nil && first.hooks.visibility != nil)
		testing.expect(t, first.user == &sh.host && sh.painter.state != nil)
		testing.expect_value(t, first.config.title, "Noko")
		live := shell_turn({phase = .Live}, sh)
		testing.expect_value(t, live.action, window.Resident_Action.Wait)
		testing.expect_value(t, f.last_wait, 50)
		ended := shell_turn({phase = .Ended}, sh)
		testing.expect_value(t, ended.action, window.Resident_Action.Wait)
		testing.expect(t, sh.painter.state == nil)
		idle := shell_turn({phase = .Idle}, sh)
		testing.expect_value(t, idle.action, window.Resident_Action.Wait)
		testing.expect_value(t, f.last_wait, 500)
		append(&f.events, ID_OPEN)
		second := shell_turn({phase = .Idle}, sh)
		testing.expect_value(t, second.action, window.Resident_Action.Open)
		testing.expect(t, sh.painter.state != nil)
		append(&f.events, ID_OPEN)
		focus := shell_turn({phase = .Live}, sh)
		testing.expect_value(t, focus.action, window.Resident_Action.Wait)
		append(&f.events, ID_QUIT)
		quit := shell_turn({phase = .Live}, sh)
		testing.expect_value(t, quit.action, window.Resident_Action.Quit)
		_ = shell_turn({phase = .Ended}, sh)
	}
	testing.expect_value(t, shell_run(r.sh).failure, window.Failure.None)
	testing.expect(t, r.desk.detached)
}

@(test)
failure_does_not_loop :: proc(t: ^testing.T) {
	r: Rig
	rig_open(t, &r)
	defer rig_close(&r)
	r.desk.t = t
	r.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
		testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Open)
		_ = shell_turn({phase = .Ended, result = {failure = .Draw_Rejected}}, sh)
		for _ in 0 ..< 3 {
			testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Wait)
		}
		testing.expect(t, strings.contains(strings.to_string(f.rows), "4:The window stopped: Draw_Rejected:off;1:Open Noko:on;"))
		append(&f.events, ID_OPEN)
		testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Open)
		_ = shell_turn({phase = .Live}, sh)
		testing.expect(t, !strings.contains(strings.to_string(f.rows), "The window stopped"))
	}
	// The last window that failed is what shell_run reports.
	result := shell_run(r.sh)
	testing.expect_value(t, result.failure, window.Failure.Draw_Rejected)

	other: Rig
	rig_open(t, &other)
	other.desk.refuse_attach = true
	testing.expect_value(t, shell_run(other.sh).failure, window.Failure.Init_Rejected)
	testing.expect(t, !other.desk.ran)
	rig_close(&other)
}

@(test)
build_failure_keeps_scene :: proc(t: ^testing.T) {
	r: Rig
	rig_open(t, &r)
	defer rig_close(&r)
	shell_build(r.sh, 1380, 840)
	testing.expect(t, !r.sh.dirty)
	generation := r.sh.generation
	commands := len(ui.window_commands(&r.sh.scene))
	testing.expect(t, commands > 0 && r.sh.frame.label_count > 0)
	r.probe.break_build = true
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	testing.expect(t, r.sh.dirty)
	testing.expect_value(t, r.sh.generation, generation)
	testing.expect_value(t, r.sh.frame.label_count, 0)
	testing.expect_value(t, len(ui.window_commands(&r.sh.scene)), commands)
	pixels, err := shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
	r.probe.break_build = false
	shell_build(r.sh, 1380, 840)
	testing.expect(t, !r.sh.dirty)
	testing.expect_value(t, r.sh.generation, generation + 1)
	// The frame before a failed replacement is never reported as shown.
	view := view_of(r.sh, 0)
	testing.expect(t, !view_presented(&view))
	shown := count_kind(&r.probe, .Shown)
	r.probe.break_build = true
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	shell_shown(r.sh)
	testing.expect_value(t, count_kind(&r.probe, .Shown), shown)
	testing.expect(t, !view_presented(&view))
	r.probe.break_build = false
	shell_build(r.sh, 1380, 840)
	testing.expect(t, !view_presented(&view))
	shell_shown(r.sh)
	testing.expect(t, view_presented(&view))
}
