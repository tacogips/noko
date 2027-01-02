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
	section:   int,
	kind:      Event_Kind,
	target:    Target,
	key:       u16,
	modifiers: window.Modifiers,
	repeat:    bool,
	open:      u64,
}

@(private = "file")
Probe :: struct {
	seen:        [dynamic]Seen,
	lost:        bool, // an event could not be recorded; the history is incomplete
	hide_first:  bool,
	break_build: bool,
	redraw:      bool, // every event asks for a redraw
	builds:      int,
	menu_rows:   int,
	badge:       int,
	menu_calls:  int,
}

// lifetime: the current rig owns the probe through shell destruction. Tests run one at a time.
@(private = "file")
probe: ^Probe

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
	p.builds += 1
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
	n, err := append(&p.seen, Seen{
		section = v.section, kind = e.kind, target = e.target, key = e.key,
		modifiers = e.modifiers, repeat = e.repeat, open = e.open,
	})
	if err != nil || n != 1 {p.lost = true}
	return p.redraw
}

@(private = "file")
probe_menu :: proc(state: rawptr, v: ^View, m: ^Menu) {
	p := (^Probe)(state)
	p.menu_calls += 1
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
	updates:       int, // attempts, refused ones too
	refuse_updates: int,
	fail_pumps:    int,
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
			if f.refuse_updates > 0 {
				f.refuse_updates -= 1
				return false
			}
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
			f := (^Fake_Desk)(user)
			f.last_wait = wait_ms
			if f.fail_pumps > 0 {
				f.fail_pumps -= 1
				return false
			}
			return true
		},
		pump_error = proc(user: rawptr) -> status_item.Result {return .Not_Owner},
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
rig_alloc :: proc(t: ^testing.T, a: mem.Allocator) -> ^Rig {
	r, err := new(Rig, a)
	if !testing.expect(t, err == nil && r != nil) {return nil}
	return r
}

// False with nothing left to close and no test failure recorded.
@(private = "file")
rig_make :: proc(r: ^Rig, screens: int, a: mem.Allocator) -> bool {
	probe = &r.probe
	all := [?]Screen{probe_screen("a", "Alpha"), probe_screen("b", "Beta")}
	sources: [MAX_SCREENS]appmodel.Source
	list, listed := screen_sources(all[:screens], &sources)
	if !listed {
		probe = nil
		return false
	}
	hub, made := appmodel.hub_create({}, list, a)
	if !made {
		probe = nil
		return false
	}
	// lifetime: Desk.user borrows r.desk until the shell is destroyed.
	sh, ok := shell_create(all[:screens], hub, fake_desk(&r.desk), a)
	if !ok {
		appmodel.hub_destroy(hub)
		probe = nil
		return false
	}
	r.hub, r.sh = hub, sh
	return true
}

// False with nothing left to close.
@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, screens := 1) -> bool {
	return testing.expect(t, rig_make(r, screens, context.allocator), "the rig cannot be set up")
}

// Queues a menu id for the next poll. False: nothing may be driven.
@(private = "file")
queue :: proc(t: ^testing.T, f: ^Fake_Desk, id: u64) -> bool {
	n, err := append(&f.events, id)
	return testing.expect(t, err == nil && n == 1, "the event was not queued")
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	probe = nil
	delete(r.probe.seen)
	desk_done(&r.desk)
}

@(private = "file")
press_release :: proc(sh: ^Shell, down_x, down_y, up_x, up_y: f64) {
	shell_pointer(sh, {kind = .Down, x = down_x, y = down_y})
	shell_pointer(sh, {kind = .Up, x = up_x, y = up_y})
}

// Every read of the history goes through these. An incomplete history answers
// nothing, so neither a presence nor an absence can be read from it.
@(private = "file")
count_kind :: proc(p: ^Probe, kind: Event_Kind) -> (n: int, ok: bool) {
	if p.lost {return 0, false}
	for s in p.seen {
		if s.kind == kind {n += 1}
	}
	return n, true
}

@(private = "file")
seen_at :: proc(p: ^Probe, i: int) -> (Seen, bool) {
	if p.lost || i < 0 || i >= len(p.seen) {return {}, false}
	return p.seen[i], true
}

@(private = "file")
seen_count :: proc(p: ^Probe) -> (int, bool) {
	if p.lost {return 0, false}
	return len(p.seen), true
}

@(private = "file")
HISTORY_LOST :: "the probe history is incomplete"

@(private = "file")
expect_count :: proc(t: ^testing.T, p: ^Probe, kind: Event_Kind, want: int, loc := #caller_location) -> bool {
	n, ok := count_kind(p, kind)
	if !testing.expect(t, ok, HISTORY_LOST, loc = loc) {return false}
	return testing.expect_value(t, n, want, loc = loc)
}

@(private = "file")
expect_seen :: proc(t: ^testing.T, p: ^Probe, i: int, loc := #caller_location) -> (Seen, bool) {
	s, ok := seen_at(p, i)
	return s, testing.expect(t, ok, "no such observation in a complete history", loc = loc)
}

@(private = "file")
expect_last :: proc(t: ^testing.T, p: ^Probe, loc := #caller_location) -> (Seen, bool) {
	return expect_seen(t, p, len(p.seen) - 1, loc)
}

// Fails every allocation after the first `left` ones.
@(private = "file")
Short :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
short_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Short)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.left == 0 {return nil, .Out_Of_Memory}
		s.left -= 1
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Every refused setup allocation leaves nothing behind and nothing to drive.
@(test)
refused_setup_stops :: proc(t: ^testing.T) {
	refused := 0
	for n in 0 ..< 64 {
		// lifetime: the rig, which allocates through it, closes in this iteration.
		short := Short{backing = context.allocator, left = n}
		a := context.allocator
		r := rig_alloc(t, a)
		if r == nil {return}
		defer free(r, a)
		if !rig_make(r, 2, {procedure = short_proc, data = &short}) {
			testing.expect(t, r.hub == nil && r.sh == nil && probe == nil)
			testing.expect(t, !r.desk.ran)
			refused += 1
			continue
		}
		rig_close(r)
		break
	}
	// The hub and the shell are two allocations at the least; the loop reached a
	// rig that opens.
	testing.expect(t, refused >= 2 && refused < 64)
}

// A refused history allocation, at the first event and at a later growth after a
// valid prefix, leaves a history that answers nothing, and stays that way.
@(test)
refused_history_is_reported :: proc(t: ^testing.T) {
	up := window.Key{kind = .Down, key_code = window.KEY_UP}
	for allowed in 0 ..< 2 {
		// lifetime: short outlives the rig, whose history frees through it.
		short := Short{backing = context.allocator, left = allowed}
		a := context.allocator
		r := rig_alloc(t, a)
		if r == nil {return}
		defer free(r, a)
		if !rig_open(t, r, 2) {return}
		defer rig_close(r)
		r.probe.seen.allocator = {procedure = short_proc, data = &short}
		shell_build(r.sh, 1380, 840)
		if allowed == 0 {
			shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
			testing.expect_value(t, r.sh.active, 1) // the shell itself went on
			testing.expect_value(t, len(r.probe.seen), 0)
		} else {
			for _ in 0 ..< 64 {
				shell_key(r.sh, up)
				if r.probe.lost {break}
			}
			testing.expect(t, len(r.probe.seen) > 0)
		}
		if !testing.expect(t, r.probe.lost, "the refusal was not recorded") {continue}
		held := len(r.probe.seen)
		short.left = max(int)
		shell_key(r.sh, up)
		testing.expect(t, r.probe.lost)
		testing.expect(t, len(r.probe.seen) >= held)
		_, counted := count_kind(&r.probe, .Click)
		_, first := seen_at(&r.probe, 0)
		_, last := seen_at(&r.probe, len(r.probe.seen) - 1)
		_, sized := seen_count(&r.probe)
		testing.expect(t, !counted && !first && !last && !sized)
	}
	// A fresh rig records again.
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r, 2) {return}
	defer rig_close(r)
	shell_build(r.sh, 1380, 840)
	shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	if !expect_count(t, &r.probe, .Hidden, 1) {return}
	hidden, ok := expect_seen(t, &r.probe, 0)
	if !ok {return}
	testing.expect_value(t, hidden.section, 0)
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
	{
		a := context.allocator
		r := rig_alloc(t, a)
		if r == nil {return}
		defer free(r, a)
		if !rig_open(t, r) {return}
		defer rig_close(r)
		shell_build(r.sh, 1380, 840)
		press_release(r.sh, 260, 115, 260, 215)
		if !expect_count(t, &r.probe, .Click, 0) {return}
		press_release(r.sh, 260, 115, 600, 600)
		if !expect_count(t, &r.probe, .Click, 0) {return}
		press_release(r.sh, 260, 215, 262, 217)
		if !expect_count(t, &r.probe, .Click, 1) {return}
		clicked, got := expect_last(t, &r.probe)
		if !got {return}
		testing.expect_value(t, clicked.target, Target{1, 2})
		// The sidebar is the shell's own: the screen hears nothing of it.
		press_release(r.sh, 100, 60, 100, 60)
		if !expect_count(t, &r.probe, .Click, 1) {return}
	}
	testing.expect_value(t, cross_section_cases(t), 1)
	theme_keeps_clear(t)
}

// The toggle never lies on a section row. With two sections their rows end at
// y = 116, so it needs 160 points: at 92 it would lie on the first row, at 128 on
// the second.
@(private = "file")
theme_keeps_clear :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r, 2) {return}
	defer rig_close(r)
	dark := r.sh.theme.dark
	Case :: struct {
		height, y: f64,
		section:   int,
	}
	for c in ([?]Case{{92, 64, 0}, {128, 100, 1}, {159, 120, -1}}) {
		shell_key(r.sh, {kind = .Down, key_code = window.KEY_1 if c.section == 1 else window.KEY_2, modifiers = {.Command}})
		shell_build(r.sh, 1380, c.height)
		testing.expect_value(t, toggles(r.sh), 0)
		for label in r.sh.frame.labels[:r.sh.frame.label_count] {
			testing.expect(t, !strings.has_prefix(label.text, "Theme:"), label.text)
		}
		press_release(r.sh, 100, c.y, 100, c.y)
		if c.section >= 0 {testing.expect_value(t, r.sh.active, c.section)}
		testing.expect_value(t, r.sh.theme.dark, dark)
	}
	shell_build(r.sh, 1380, 160)
	testing.expect_value(t, toggles(r.sh), 1)
	shell_build(r.sh, 1380, 840)
	testing.expect_value(t, toggles(r.sh), 1)
	press_release(r.sh, 100, 812, 100, 812)
	testing.expect_value(t, r.sh.theme.dark, !dark)
}

// The Theme targets of the committed frame.
@(private = "file")
toggles :: proc(sh: ^Shell) -> (n: int) {
	for command in ui.window_commands(&sh.scene) {
		if command.kind == .Target && u8(u64(command.id) >> 56) == KIND_THEME {n += 1}
	}
	return
}


// A captured content target belongs to the committed section, even across
// failed frames and a return to the original section.
@(private = "file")
cross_section_cases :: proc(t: ^testing.T) -> int {
	gap_cases := 0
	for scenario in 0 ..< 5 {
		a := context.allocator
		r := rig_alloc(t, a)
		if r == nil {return gap_cases}
		defer free(r, a)
		if !rig_open(t, r, 2) {return gap_cases}
		defer rig_close(r)
		shell_build(r.sh, 1380, 840)
		shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
		shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
		if !expect_count(t, &r.probe, .Hidden, 1) {return gap_cases}
		hidden, got := expect_seen(t, &r.probe, 0)
		if !got {return gap_cases}
		testing.expect_value(t, hidden.section, 0)
		testing.expect_value(t, r.sh.pressed, ui.NO_ID)
		shell_shown(r.sh)
		if !expect_count(t, &r.probe, .Shown, 0) {return gap_cases}
		if scenario == 3 {
			// A press in the gap, before the next section is committed, must not
			// capture the old content target.
			testing.expect(t, !r.sh.content_valid)
			shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
			shell_build(r.sh, 1380, 840)
			testing.expect(t, r.sh.content_valid && !r.sh.dirty)
			shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
			if !expect_count(t, &r.probe, .Click, 0) {return gap_cases}
			gap_cases += 1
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
		if !expect_count(t, &r.probe, .Click, 0) {return gap_cases}
		if scenario == 2 {
			press_release(r.sh, 260, 115, 260, 115)
			if !expect_count(t, &r.probe, .Click, 0) {return gap_cases}
			shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
			r.probe.break_build = false
			shell_build(r.sh, 1380, 840)
			shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
			if !expect_count(t, &r.probe, .Click, 0) {return gap_cases}
		}
		if scenario == 1 {
			press_release(r.sh, 260, 115, 260, 115)
			if !expect_count(t, &r.probe, .Click, 1) {return gap_cases}
			clicked, has := expect_last(t, &r.probe)
			if !has {return gap_cases}
			testing.expect_value(t, clicked.section, 1)
			shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
			r.sh.dirty = true
			shell_build(r.sh, 1380, 840)
			shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
			if !expect_count(t, &r.probe, .Click, 2) {return gap_cases}
			press_release(r.sh, 100, 60, 100, 60)
			testing.expect_value(t, r.sh.active, 0)
		}
	}
	return gap_cases
}

@(test)
target_gone_while_pressed :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r) {return}
	defer rig_close(r)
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
	if !expect_count(t, &r.probe, .Click, 0) {return}
}

@(test)
keys :: proc(t: ^testing.T) {
	list_reveal_reports_movement(t)
	a := context.allocator
	for code in ([3]u16{window.KEY_R, window.KEY_W, window.KEY_Q}) {
		letter, ok := shortcut_letter({key_code = code, modifiers = {.Command}}, true)
		testing.expect_value(t, letter, rune(0))
		testing.expect(t, !ok)
	}
	for e in ([]window.Key{
		{key_code = window.KEY_RETURN},
		{key_code = window.KEY_ESCAPE},
		{key_code = window.KEY_LEFT},
		{key_code = window.KEY_RIGHT},
		{key_code = window.KEY_DOWN},
		{key_code = window.KEY_3, modifiers = {.Command}},
		{key_code = window.KEY_A, modifiers = {.Command, .Shift}, is_repeat = true},
		{key_code = window.KEY_Q, modifiers = {.Command}, kind = .Up},
		{key_code = window.KEY_Q, modifiers = {.Command}, kind = .Flags_Changed},
	}) {
		for redraw in ([2]bool{false, true}) {
			r := rig_alloc(t, a)
			if r == nil {return}
			defer free(r, a)
			if !rig_open(t, r, 2) {return}
			defer rig_close(r)
			r.probe.redraw = redraw
			testing.expect_value(t, r.sh.active, 0)
			testing.expect_value(t, r.hub.refresh, appmodel.Sections{})
			testing.expect(t, !r.sh.intents.quit)
			delivered := e.kind == .Down
			testing.expect_value(t, shell_key(r.sh, e), delivered && redraw)
			testing.expect_value(t, r.sh.active, 0)
			testing.expect_value(t, r.hub.refresh, appmodel.Sections{})
			testing.expect(t, !r.sh.intents.quit)
			count := 1 if delivered else 0
			if !expect_count(t, &r.probe, .Key, count) {return}
			seen, counted := seen_count(&r.probe)
			if !testing.expect(t, counted, HISTORY_LOST) {return}
			testing.expect_value(t, seen, count)
			if delivered {
				got, present := expect_last(t, &r.probe)
				if !present {return}
				testing.expect_value(t, got.section, 0)
				testing.expect_value(t, got.key, e.key_code)
				testing.expect_value(t, got.modifiers, e.modifiers)
				testing.expect_value(t, got.repeat, e.is_repeat)
			}
		}
	}
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r, 2) {return}
	defer rig_close(r)
	key :: proc(code: u16, command: bool, kind: window.Key_Kind = .Down) -> window.Key {
		return {kind = kind, key_code = code, modifiers = command ? window.Modifiers{.Command} : window.Modifiers{}}
	}
	testing.expect(t, shell_key(r.sh, key(window.KEY_2, true)))
	testing.expect_value(t, r.sh.active, 1)
	// Leaving a screen hides it.
	if !expect_count(t, &r.probe, .Hidden, 1) {return}
	hidden, got := expect_seen(t, &r.probe, 0)
	if !got {return}
	testing.expect_value(t, hidden.section, 0)
	testing.expect(t, shell_key(r.sh, key(window.KEY_1, true)))
	testing.expect_value(t, r.sh.active, 0)
	testing.expect(t, shell_key(r.sh, key(window.KEY_R, true)))
	testing.expect_value(t, r.hub.refresh, appmodel.Sections{0, 1})
	testing.expect(t, shell_key(r.sh, key(window.KEY_W, true)))
	testing.expect(t, shell_key(r.sh, key(window.KEY_Q, true)))
	testing.expect(t, r.sh.intents.quit)
	before, counted := seen_count(&r.probe)
	if !testing.expect(t, counted, HISTORY_LOST) {return}
	testing.expect(t, !shell_key(r.sh, key(window.KEY_UP, false, .Up)))
	after, still := seen_count(&r.probe)
	if !testing.expect(t, still, HISTORY_LOST) {return}
	testing.expect_value(t, after, before)
	shell_key(r.sh, key(window.KEY_UP, false))
	up, has_up := expect_last(t, &r.probe)
	if !has_up {return}
	testing.expect_value(t, up.kind, Event_Kind.Key)
	testing.expect_value(t, up.key, u16(window.KEY_UP))
	// Command and a digit without a screen reaches the screen.
	shell_key(r.sh, key(window.KEY_3, true))
	digit, has_digit := expect_last(t, &r.probe)
	if !has_digit {return}
	testing.expect_value(t, digit.key, u16(window.KEY_3))
}

// ---- menu and turns -----------------------------------------------------------

@(test)
menu_rows :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	r.probe.menu_rows = 7
	r.probe.badge = 2
	if !rig_open(t, r, 2) {return}
	defer rig_close(r)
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
		view := view_of(sh, 0)
		view_menu_changed(&view) // the probe's menu comes from no publication
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, f.updates, 1)
		testing.expect_value(t, strings.to_string(f.title), "Noko")
		testing.expect_value(t, strings.to_string(f.rows), "1:Open Noko:on;|2:Refresh:on;3:Quit Noko:on;|")
		probe.menu_rows = 2
		view_menu_changed(&view)
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, f.updates, 2)
		// Row 102 is the first row of the second screen.
		if !queue(t, f, 102) {return}
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, sh.active, 1)
		last, got := expect_last(t, probe)
		if !got {return}
		testing.expect_value(t, last.kind, Event_Kind.Open_Key)
		testing.expect_value(t, last.open, u64(20))
		testing.expect_value(t, last.section, 1)
		// An id outside the published rows does nothing.
		seen, counted := seen_count(probe)
		if !testing.expect(t, counted, HISTORY_LOST) {return}
		if !queue(t, f, 140) {return}
		_ = shell_turn({phase = .Live}, sh)
		after, still := seen_count(probe)
		if !testing.expect(t, still, HISTORY_LOST) {return}
		testing.expect_value(t, after, seen)
	}
	result := shell_run(r.sh)
	testing.expect_value(t, result.failure, window.Failure.None)
	testing.expect(t, r.desk.ran && r.desk.detached)
}

@(private = "file")
publish_number :: proc(hub: ^appmodel.Hub, section: int) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	if _, made := appmodel.draft_new(&draft, int); !made {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	appmodel.hub_publish(hub, section, snapshot, draft)
	return true
}

// The menu providers run after a contributor changed and never otherwise.
@(test)
menu_is_built_on_change :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	r.probe.menu_rows = 2
	if !rig_open(t, r, 2) {return}
	defer rig_close(r)
	r.sh.screens[1].menu = nil // section 1 contributes nothing
	r.desk.t = t
	r.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
		hub := sh.model.hub
		testing.expect_value(t, probe.menu_calls, 1) // on attach
		for _ in 0 ..< 100 {_ = shell_turn({phase = .Live}, sh)}
		testing.expect_value(t, probe.menu_calls, 1)

		// Data of a section without a menu builds nothing.
		if !testing.expect(t, publish_number(hub, 1)) {return}
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, probe.menu_calls, 1)

		// A contributing publication builds; the same values are not sent.
		if !testing.expect(t, publish_number(hub, 0)) {return}
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, probe.menu_calls, 2)
		testing.expect_value(t, f.updates, 0)

		probe.badge = 5
		if !testing.expect(t, publish_number(hub, 0)) {return}
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, probe.menu_calls, 3)
		testing.expect_value(t, f.updates, 1)
		testing.expect_value(t, strings.to_string(f.title), "Noko 5")

		// A refused update is sent again without a build.
		f.refuse_updates = 1
		probe.badge = 6
		if !testing.expect(t, publish_number(hub, 0)) {return}
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, f.updates, 2)
		testing.expect_value(t, strings.to_string(f.title), "Noko 5")
		_ = shell_turn({phase = .Live}, sh)
		_ = shell_turn({phase = .Live}, sh)
		testing.expect_value(t, probe.menu_calls, 4)
		testing.expect_value(t, f.updates, 3)
		testing.expect_value(t, strings.to_string(f.title), "Noko 6")

		// An id still means the row of the last menu the desktop accepted.
		f.refuse_updates = max(int)
		probe.menu_rows = 0
		if !testing.expect(t, publish_number(hub, 0)) {return}
		_ = shell_turn({phase = .Live}, sh) // built and refused
		if !queue(t, f, 100) {return}
		_ = shell_turn({phase = .Live}, sh)
		opened := false
		if !testing.expect(t, !probe.lost, HISTORY_LOST) {return}
		for seen in probe.seen {
			if seen.kind == .Open_Key {opened = seen.open == 10}
		}
		testing.expect(t, opened)
	}
	testing.expect_value(t, shell_run(r.sh).failure, window.Failure.None)
}

@(private = "file")
diag_of :: proc(result: ^window.Result) -> string {
	return string(result.diag[:result.diag_len])
}

@(test)
pump_failure_is_reported :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r) {return}
	defer rig_close(r)
	r.desk.t = t
	r.desk.fail_pumps = 1
	r.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
		testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Quit)
	}
	// The resident result is empty; the desktop failure is not lost.
	result := shell_run(r.sh)
	testing.expect_value(t, result.failure, window.Failure.Loop_Exited)
	testing.expect_value(t, diag_of(&result), "status item pump: Not_Owner")
	testing.expect(t, r.desk.detached)
}

// The open request cannot prepare a painter.
@(private = "file")
open_without_memory :: proc(t: ^testing.T, sh: ^Shell) {
	held := sh.allocator
	sh.allocator = mem.nil_allocator()
	request := shell_turn({phase = .Idle}, sh)
	sh.allocator = held
	testing.expect_value(t, request.action, window.Resident_Action.Wait)
}

@(test)
painter_failure_is_reported :: proc(t: ^testing.T) {
	{
		a := context.allocator
		r := rig_alloc(t, a)
		if r == nil {return}
		defer free(r, a)
		if !rig_open(t, r) {return}
		defer rig_close(r)
		r.desk.t = t
		r.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
			open_without_memory(t, sh)
			// No automatic reopen.
			testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Wait)
			if !queue(t, f, ID_QUIT) {return}
			testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Quit)
		}
		result := shell_run(r.sh)
		testing.expect_value(t, result.failure, window.Failure.Allocation)
		testing.expect_value(t, diag_of(&result), "painter: Allocation")
	}

	// A later open that works and ends cleanly succeeds.
	a := context.allocator
	other := rig_alloc(t, a)
	if other == nil {return}
	defer free(other, a)
	if !rig_open(t, other) {return}
	defer rig_close(other)
	other.desk.t = t
	other.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
		open_without_memory(t, sh)
		if !queue(t, f, ID_OPEN) {return}
		testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Open)
		_ = shell_turn({phase = .Live}, sh)
		_ = shell_turn({phase = .Ended}, sh)
		if !queue(t, f, ID_QUIT) {return}
		testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Quit)
	}
	recovered := shell_run(other.sh)
	testing.expect_value(t, recovered.failure, window.Failure.None)
	testing.expect_value(t, diag_of(&recovered), "")
}

@(test)
turn_reopens :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r) {return}
	defer rig_close(r)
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
		if !queue(t, f, ID_OPEN) {return}
		second := shell_turn({phase = .Idle}, sh)
		testing.expect_value(t, second.action, window.Resident_Action.Open)
		testing.expect(t, sh.painter.state != nil)
		if !queue(t, f, ID_OPEN) {return}
		focus := shell_turn({phase = .Live}, sh)
		testing.expect_value(t, focus.action, window.Resident_Action.Wait)
		if !queue(t, f, ID_QUIT) {return}
		quit := shell_turn({phase = .Live}, sh)
		testing.expect_value(t, quit.action, window.Resident_Action.Quit)
		_ = shell_turn({phase = .Ended}, sh)
	}
	testing.expect_value(t, shell_run(r.sh).failure, window.Failure.None)
	testing.expect(t, r.desk.detached)
}

@(test)
failure_does_not_loop :: proc(t: ^testing.T) {
	{
		a := context.allocator
		r := rig_alloc(t, a)
		if r == nil {return}
		defer free(r, a)
		if !rig_open(t, r) {return}
		defer rig_close(r)
		r.desk.t = t
		r.desk.script = proc(t: ^testing.T, f: ^Fake_Desk, sh: ^Shell) {
			testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Open)
			_ = shell_turn({phase = .Ended, result = {failure = .Draw_Rejected}}, sh)
			for _ in 0 ..< 3 {
				testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Wait)
			}
			testing.expect(t, strings.contains(strings.to_string(f.rows), "4:The window stopped: Draw_Rejected:off;1:Open Noko:on;"))
			if !queue(t, f, ID_OPEN) {return}
			testing.expect_value(t, shell_turn({phase = .Idle}, sh).action, window.Resident_Action.Open)
			_ = shell_turn({phase = .Live}, sh)
			testing.expect(t, !strings.contains(strings.to_string(f.rows), "The window stopped"))
		}
		// The last window that failed is what shell_run reports.
		result := shell_run(r.sh)
		testing.expect_value(t, result.failure, window.Failure.Draw_Rejected)
	}

	a := context.allocator
	other := rig_alloc(t, a)
	if other == nil {return}
	defer free(other, a)
	if !rig_open(t, other) {return}
	other.desk.refuse_attach = true
	testing.expect_value(t, shell_run(other.sh).failure, window.Failure.Init_Rejected)
	testing.expect(t, !other.desk.ran)
	rig_close(other)
}

@(test)
build_failure_keeps_scene :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r) {return}
	defer rig_close(r)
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
	shown, counted := count_kind(&r.probe, .Shown)
	if !testing.expect(t, counted, HISTORY_LOST) {return}
	r.probe.break_build = true
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	shell_shown(r.sh)
	if !expect_count(t, &r.probe, .Shown, shown) {return}
	testing.expect(t, !view_presented(&view))
	r.probe.break_build = false
	shell_build(r.sh, 1380, 840)
	testing.expect(t, !view_presented(&view))
	shell_shown(r.sh)
	testing.expect(t, view_presented(&view))

	// The same section fails to build: its old targets take no click and show
	// nothing.
	shown, counted = count_kind(&r.probe, .Shown)
	if !testing.expect(t, counted, HISTORY_LOST) {return}
	r.probe.break_build = true
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	press_release(r.sh, 260, 115, 260, 115)
	shell_shown(r.sh)
	if !expect_count(t, &r.probe, .Click, 0) {return}
	if !expect_count(t, &r.probe, .Shown, shown) {return}

	// A press held across a failure and the recovery is gone.
	r.probe.break_build = false
	shell_build(r.sh, 1380, 840)
	shell_pointer(r.sh, {kind = .Down, x = 260, y = 115})
	testing.expect(t, r.sh.pressed != ui.NO_ID)
	r.probe.break_build = true
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	testing.expect_value(t, r.sh.pressed, ui.NO_ID)
	r.probe.break_build = false
	shell_build(r.sh, 1380, 840)
	shell_pointer(r.sh, {kind = .Up, x = 260, y = 115})
	if !expect_count(t, &r.probe, .Click, 0) {return}
	press_release(r.sh, 260, 115, 260, 115)
	if !expect_count(t, &r.probe, .Click, 1) {return}
}

// A read of a section that ends without a snapshot: Failed with a problem, or
// Unchanged, which clears it.
@(private = "file")
read_without_data :: proc(hub: ^appmodel.Hub, section: int, status: appmodel.Read_Status) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	problem: appmodel.Problem
	appmodel.problem_set(&problem, "broken")
	appmodel.read_complete(hub, section, snapshot, draft, status, problem)
	return true
}

// Data and health of a section that is not shown are delivered and reach the
// menu, but nothing is built, though the handler asks for a redraw.
@(test)
other_data_is_not_drawn :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r, 2) {return}
	defer rig_close(r)
	r.probe.redraw, r.probe.menu_rows = true, 1
	shell_build(r.sh, 1380, 840)
	builds, generation, labels := r.probe.builds, r.sh.generation, r.sh.frame.label_count
	menus := r.probe.menu_calls

	if !testing.expect(t, publish_number(r.hub, 1)) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	if !expect_count(t, &r.probe, .Data, 1) {return}
	delivered, ok := expect_last(t, &r.probe)
	if !ok {return}
	testing.expect_value(t, delivered.section, 1)
	testing.expect(t, r.probe.menu_calls > menus)
	testing.expect(t, !r.sh.dirty)
	if !testing.expect(t, read_without_data(r.hub, 1, .Failed)) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	if !expect_count(t, &r.probe, .Data, 2) {return}
	testing.expect(t, !r.sh.dirty)
	shell_build(r.sh, 1380, 840)
	testing.expect_value(t, r.probe.builds, builds)
	testing.expect_value(t, r.sh.generation, generation)
	testing.expect_value(t, r.sh.frame.label_count, labels)

	// The data of the shown section is drawn.
	if !testing.expect(t, publish_number(r.hub, 0)) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	testing.expect(t, r.sh.dirty)
	shell_build(r.sh, 1380, 840)

	// A screen that reads the other source is drawn for its data, failure and
	// recovery.
	r.sh.screens[0].uses = "b"
	if !testing.expect(t, publish_number(r.hub, 1)) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	testing.expect(t, r.sh.dirty)
	shell_build(r.sh, 1380, 840)
	// The failure above still holds, so the recovery comes first.
	for status in ([?]appmodel.Read_Status{.Unchanged, .Failed}) {
		if !testing.expect(t, read_without_data(r.hub, 1, status)) {return}
		_ = shell_turn({phase = .Live}, r.sh)
		testing.expectf(t, r.sh.dirty, "%v", status)
		shell_build(r.sh, 1380, 840)
	}
	// Switching to the updated section draws it.
	shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	testing.expect(t, r.sh.dirty)
}

// The queued action, run and finished with code 0.
@(private = "file")
finish_next :: proc(t: ^testing.T, hub: ^appmodel.Hub) -> bool {
	action, ok := appmodel.hub_begin_action(hub)
	if !testing.expect(t, ok) {return false}
	appmodel.hub_finish_action(hub, action, 0)
	return true
}

// A result for another section draws a frame only when the shown screen was
// refused a post that this room now admits.
@(test)
outcome_draws_only_for_refusal :: proc(t: ^testing.T) {
	a := context.allocator
	r := rig_alloc(t, a)
	if r == nil {return}
	defer free(r, a)
	if !rig_open(t, r, 2) {return}
	defer rig_close(r)
	shell_build(r.sh, 1380, 840)

	r.probe.redraw = true
	_, posted := appmodel.hub_post(r.hub, 1, 0, 0)
	if !testing.expect(t, posted) || !finish_next(t, r.hub) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	if !expect_count(t, &r.probe, .Outcome, 1) {return}
	testing.expect(t, !r.sh.dirty)
	r.probe.redraw = false

	r.hub.room = 1
	shown, hidden := view_of(r.sh, 0), view_of(r.sh, 1)
	// The shown screen was refused: one frame, once.
	_, posted = appmodel.hub_post(r.hub, 1, 0, 0)
	if !testing.expect(t, posted) {return}
	_, posted = view_post(&shown, 1, 2)
	testing.expect(t, !posted)
	if !finish_next(t, r.hub) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	testing.expect(t, r.sh.dirty)
	shell_build(r.sh, 1380, 840)
	shell_shown(r.sh)
	_, posted = appmodel.hub_post(r.hub, 1, 0, 0)
	if !testing.expect(t, posted) || !finish_next(t, r.hub) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	testing.expect(t, !r.sh.dirty)

	// A frame shown after the refusal asked again, so it is forgotten.
	_, posted = appmodel.hub_post(r.hub, 1, 0, 0)
	if !testing.expect(t, posted) {return}
	_, posted = view_post(&shown, 1, 2)
	testing.expect(t, !posted)
	r.sh.dirty = true
	shell_build(r.sh, 1380, 840)
	shell_shown(r.sh)
	if !finish_next(t, r.hub) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	testing.expect(t, !r.sh.dirty)

	// The refusal of a screen that is not shown draws nothing.
	_, posted = appmodel.hub_post(r.hub, 1, 0, 0)
	if !testing.expect(t, posted) {return}
	_, posted = view_post(&hidden, 1, 2)
	testing.expect(t, !posted)
	if !finish_next(t, r.hub) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	testing.expect(t, !r.sh.dirty)

	// The shown screen's own result is drawn.
	_, posted = view_post(&shown, 1, 2)
	if !testing.expect(t, posted) || !finish_next(t, r.hub) {return}
	_ = shell_turn({phase = .Live}, r.sh)
	testing.expect(t, r.sh.dirty)
}

// Revealing a row says whether the view moved. 10 rows of 30 in a list 100
// high: the last row ends at 300, so the view starts at 200 for it.
@(private = "file")
list_reveal_reports_movement :: proc(t: ^testing.T) {
	l: List
	area := ui.Rect{0, 0, 200, 100}
	testing.expect(t, !list_reveal(&l, area, 10, 30, 0))
	testing.expect(t, list_reveal(&l, area, 10, 30, 9))
	testing.expect_value(t, l.offset, i64(200 * 64))
	testing.expect(t, !list_reveal(&l, area, 10, 30, 9))
	testing.expect(t, list_reveal(&l, area, 10, 30, 0))
	testing.expect_value(t, l.offset, i64(0))
}
