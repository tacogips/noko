#+build darwin
// What the tests of every screen with a confirmation ask of a short window: the
// question and its two answers stand alone in the bar. Only tests import this.
package barcheck

import appmodel "../../appmodel"
import appshell ".."
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

// The centre of the left button, from the left and the top of the bar.
@(private)
YES_X :: 1146.0
@(private)
YES_Y :: 28.0

// True when the screen's labels that reach the bar are exactly texts, once each,
// and every target of the screen that reaches it answers the prompt (its kind is
// in answers). The sidebar is the shell's own and is left out. texts holds at
// most 8 different strings.
alone :: proc(sh: ^appshell.Shell, texts: []string, answers: []u8) -> bool {
	top := appshell.bar_area({0, 0, 0, f32(sh.height)}).top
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
	for command in ui.window_commands(&sh.scene) {
		if command.kind != .Target || command.clip.empty || command.clip.b.x0 <= 0 {continue}
		if min(command.rect.top + command.rect.height, command.clip.b.y1) <= top {continue}
		kind := u8(u64(command.id) >> 56)
		found := false
		for answer in answers {
			if kind == answer {found = true}
		}
		if !found {return false}
	}
	return true
}

@(private)
draw :: proc(sh: ^appshell.Shell, height: f64) -> bool {
	pixels, err := appshell.shell_capture(sh, 1380, height, 1)
	paint.release(&pixels)
	return err == .None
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
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text == yes {return "40 points: Yes without a whole question"}
	}
	appshell.shell_pointer(sh, {kind = .Down, x = YES_X, y = YES_Y})
	appshell.shell_pointer(sh, {kind = .Up, x = YES_X, y = YES_Y})
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_RETURN})
	if hub.queued != 0 {return "40 points: an answer was posted"}
	if !draw(sh, 840) {return "840 points: no frame"}
	if subject^ == 0 || !alone(sh, {question, yes, keep}, answers) {return "840 points: the question did not return"}
	return ""
}
