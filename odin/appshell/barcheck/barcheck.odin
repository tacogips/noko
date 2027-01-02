#+build darwin
// What the tests of every screen with a confirmation ask of a short or narrow
// window: a question that is not on screen whole cannot be answered. Only tests
// import this.
package barcheck

import appmodel "../../appmodel"
import appshell ".."
import decide "../decide"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

// The centre of the left button, from the left and the top of the bar.
@(private)
YES_X :: 1146.0
@(private)
YES_Y :: 28.0

// The same in a window 840 points high, from the top of the window, and the two
// buttons of a window 580 points wide: 36 points are left for a question beside
// them. The right button, Keep, then covers x 424 to 564 and Yes would cover
// 276 to 416.
@(private)
BAR_Y :: 812.0
NARROW_RIGHT_X :: 494.0
NARROW_YES_X :: 346.0

// What the bar says instead of Yes.
@(private)
ADVICE :: "Enlarge the window to confirm."

// The most targets a bar may hold here.
MOST_BAR_TARGETS :: 8

@(private)
bar_top :: proc(sh: ^appshell.Shell) -> f32 {
	return appshell.bar_area({0, 0, 0, f32(sh.height)}).top
}

// The kinds of the screen's targets that reach the bar of the frame on screen,
// one for each target, the sidebar's left out. False when they do not fit out.
bar_targets :: proc(sh: ^appshell.Shell, out: []u8) -> (n: int, fits: bool) {
	top := bar_top(sh)
	for command in ui.window_commands(&sh.scene) {
		if command.kind != .Target || command.clip.empty || command.clip.b.x0 <= 0 {continue}
		if min(command.rect.top + command.rect.height, command.clip.b.y1) <= top {continue}
		if n == len(out) {return n, false}
		out[n] = u8(u64(command.id) >> 56)
		n += 1
	}
	return n, true
}

// True when seen and wanted name the same kinds the same number of times: each
// wanted kind takes one target of its own.
one_each :: proc(seen, wanted: []u8) -> bool {
	if len(seen) != len(wanted) || len(seen) > MOST_BAR_TARGETS {return false}
	taken: [MOST_BAR_TARGETS]bool
	for kind in wanted {
		found := false
		for other, i in seen {
			if other == kind && !taken[i] {
				taken[i], found = true, true
				break
			}
		}
		if !found {return false}
	}
	return true
}

// True when the screen's labels that reach the bar are exactly texts, once each,
// and the screen's targets that reach it are one for each kind of answers. The
// sidebar is the shell's own and is left out. texts holds at most 8 different
// strings.
alone :: proc(sh: ^appshell.Shell, texts: []string, answers: []u8) -> bool {
	top := bar_top(sh)
	seen: [8]bool
	if len(texts) > len(seen) {return false}
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.clip.left <= 0 || label.clip.top + label.clip.height <= top {continue}
		found := false
		for text, i in texts {
			if label.text == text && !seen[i] {
				seen[i], found = true, true
				break
			}
		}
		if !found {return false}
	}
	for present in seen[:len(texts)] {
		if !present {return false}
	}
	kinds: [MOST_BAR_TARGETS]u8
	n, fits := bar_targets(sh, kinds[:])
	return fits && one_each(kinds[:n], answers)
}

// A frame of this size. False when it could not be captured.
draw :: proc(sh: ^appshell.Shell, height: f64, width: f64 = 1380) -> bool {
	pixels, err := appshell.shell_capture(sh, width, height, 1)
	paint.release(&pixels)
	return err == .None
}

// A frame 580 points wide. False when it could not be captured.
narrow :: proc(sh: ^appshell.Shell) -> bool {
	return draw(sh, 840, 580)
}

click :: proc(sh: ^appshell.Shell, x, y: f64) {
	appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
}

// Draws narrow and presses Keep there. False when the frame failed.
keep_narrow :: proc(sh: ^appshell.Shell) -> bool {
	if !narrow(sh) {return false}
	click(sh, NARROW_RIGHT_X, BAR_Y)
	return true
}

@(private)
drawn :: proc(sh: ^appshell.Shell, text: string) -> bool {
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text == text {return true}
	}
	return false
}

@(private)
answer_keys :: proc(sh: ^appshell.Shell) {
	click(sh, YES_X, BAR_Y)
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_RETURN})
}

// Call with a confirmation Ready and drawn in a 1380 by 840 window. Nothing is
// posted while the question is not on screen whole: not by a click or Return on
// a frame that was not replaced yet, and not in a narrow window, where Yes is
// left out. The confirmation stays Ready throughout: phase is the screen's own,
// borrowed for this call and read before a wide frame could arm and show it
// again. It ends drawn wide with the question back. "" when all of that holds,
// else the first thing that does not.
hidden :: proc(sh: ^appshell.Shell, hub: ^appmodel.Hub, phase: ^decide.Confirm_Phase, yes: string) -> string {
	if phase^ != .Ready {return "no confirmation is Ready"}
	// The old Yes is still in the scene.
	sh.dirty = true
	answer_keys(sh)
	if hub.queued != 0 {return "a stale frame posted an answer"}
	if !narrow(sh) {return "580 points: no frame"}
	if !drawn(sh, ADVICE) {return "580 points: no advice"}
	if drawn(sh, yes) {return "580 points: Yes without a whole question"}
	click(sh, NARROW_YES_X, BAR_Y)
	answer_keys(sh)
	if hub.queued != 0 {return "580 points: an answer was posted"}
	if phase^ != .Ready {return "580 points: the confirmation did not stay Ready"}
	if !draw(sh, 840) {return "1380 points: no frame"}
	if !drawn(sh, yes) {return "1380 points: Yes did not return"}
	return ""
}

// Call with a confirmation Ready in a 1380 by 840 window. At 115 and at 73
// points the question and both answers are alone in the bar. At 40 points no
// question is whole: no Yes, subject^ (the screen's drawn prompt) is 0, and
// neither a click where Yes would be nor Return posts. The window ends at 840
// with the question drawn and shown again. "" when all of that holds, else the
// first thing that does not.
low_windows :: proc(
	sh: ^appshell.Shell,
	hub: ^appmodel.Hub,
	subject: ^u64,
	question, yes, keep: string,
	answers: []u8,
) -> string {
	if !draw(sh, 115) {return "115 points: no frame"}
	if subject^ == 0 || !alone(sh, {question, yes, keep}, answers) {return "115 points: the bar is not alone"}
	if !draw(sh, 73) {return "73 points: no frame"}
	if subject^ == 0 || !alone(sh, {question, yes, keep}, answers) {return "73 points: the bar is not alone"}
	if !draw(sh, 40) {return "40 points: no frame"}
	if subject^ != 0 {return "40 points: a prompt counts as drawn"}
	if drawn(sh, yes) {return "40 points: Yes without a whole question"}
	appshell.shell_pointer(sh, {kind = .Down, x = YES_X, y = YES_Y})
	appshell.shell_pointer(sh, {kind = .Up, x = YES_X, y = YES_Y})
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_RETURN})
	if hub.queued != 0 {return "40 points: an answer was posted"}
	if !draw(sh, 840) {return "840 points: no frame"}
	if subject^ == 0 || !alone(sh, {question, yes, keep}, answers) {return "840 points: the question did not return"}
	return ""
}
