#+build darwin
// The confirmation shared by every screen. A person can only say Yes to a
// question that is on screen whole.
package appshell

import txt "../../vendor/emaki/odin/gekko/text"
import ui "../../vendor/emaki/odin/gekko/ui"

// The height of the action bar at the foot of a screen.
BAR_HEIGHT :: f32(56)

@(private)
PROMPT_BUTTON :: f32(140)
@(private)
PROMPT_REVEAL :: "Enlarge the window to confirm."

Prompt :: struct {
	question:        string, // whole: the caller's formatting must not cut it
	yes, keep:       string,
	yes_to, keep_to: Target,
}

// Where the action bar of a screen lies: the foot of its area.
bar_area :: proc "contextless" (area: ui.Rect) -> ui.Rect {
	return {area.left, area.top + max(area.height - BAR_HEIGHT, 0), area.width, BAR_HEIGHT}
}

// Clips the frame to the part of area above the bar. A screen draws everything
// but its bar inside: labels lie above every rectangle, so a label left under
// the bar would be printed across the question. False: draw no body. Pair a
// true result with frame_pop_clip.
frame_push_above_bar :: proc(f: ^Frame, area: ui.Rect) -> bool {
	return frame_push_clip(f, {area.left, area.top, area.width, max(area.height - BAR_HEIGHT, 0)})
}

// Draws the confirmation in the bar of bar_area: the question on up to two
// lines, then Yes and Keep at the right, Keep outermost. True only when the
// whole question, both whole button titles and both targets are on screen.
// Without room for the question or a button, Yes is left out and the bar says
// how to get it back; Keep stays. In a window cut from below the advice moves up
// so that it stays on screen, and the question above it while both fit.
frame_confirm :: proc(f: ^Frame, theme: ^Theme, bar: ui.Rect, p: Prompt) -> bool {
	right := ui.Rect{bar.left + bar.width - 16 - PROMPT_BUTTON, bar.top + 12, PROMPT_BUTTON, 32}
	left := ui.Rect{right.left - 8 - PROMPT_BUTTON, right.top, PROMPT_BUTTON, 32}
	x := bar.left + 24

	clean_text: [MAX_LABEL_BYTES]u8
	question := string(clean_text[:sanitize(clean_text[:], p.question)])
	first, second, fits := prompt_lines(f, question, left.left - x - 16)
	// Sanitizing never grows the text, so only a longer question is cut.
	fits = fits && len(p.question) <= MAX_LABEL_BYTES && inside_clip(f, left) && inside_clip(f, right)
	if !fits {
		width := right.left - x - 8
		draw_refusal(f, theme, bar, question, x, width)
		_ = prompt_button(f, right, p.keep_to, p.keep, theme.subtle, theme.ink)
		return false
	}
	asked: bool
	if second == "" {
		asked = whole_label(f, first, .Strong, x, bar.top + 33, left.left - x - 16, theme.ink)
	} else {
		one := whole_label(f, first, .Strong, x, bar.top + 24, left.left - x - 16, theme.ink)
		two := whole_label(f, second, .Strong, x, bar.top + 42, left.left - x - 16, theme.ink)
		asked = one && two
	}
	// Keep first: without it there is no way back by pointer, so no Yes either.
	kept := prompt_button(f, right, p.keep_to, p.keep, theme.subtle, theme.ink)
	if !asked || !kept {return false}
	return prompt_button(f, left, p.yes_to, p.yes, theme.coral, theme.ink_inverse)
}

// The question and the advice, inside the height that is left of the bar. A
// label of size s on baseline b spans b - s to b + 0.4 s.
@(private)
draw_refusal :: proc(f: ^Frame, theme: ^Theme, bar: ui.Rect, question: string, x, width: f32) {
	c := current_clip(f)
	left := min(c.top + c.height, bar.top + bar.height) - bar.top
	advice := min(f32(43), left - 0.4 * style_size(.Small))
	// The lowest baseline of the question that ends above the advice.
	over := advice - style_size(.Small) - 0.4 * style_size(.Strong)
	ask := min(f32(24), over)
	if ask >= style_size(.Strong) {
		frame_label(f, question, .Strong, x, bar.top + ask, width, theme.ink)
	}
	frame_label(f, PROMPT_REVEAL, .Small, x, bar.top + advice, width, theme.ink_secondary)
}

// A button of a screen that is there only whole: its rectangle and its complete
// title, pad from the left edge, inside the clip. False: it has no target, so a
// person can not press what they can not read.
frame_button :: proc(f: ^Frame, r: ui.Rect, t: Target, title: string, pad: f32, fill, ink: ui.Color) -> bool {
	if !inside_clip(f, r) {return false}
	if !whole_label(f, title, .Strong, r.left + pad, r.top + r.height / 2 + 5, r.width - pad - 2, ink) {return false}
	return frame_target(f, r, t, fill)
}

// The title is admitted before the target, so a button is never clickable
// without its whole title.
@(private)
prompt_button :: proc(f: ^Frame, r: ui.Rect, t: Target, title: string, fill, ink: ui.Color) -> bool {
	if !whole_label(f, title, .Strong, r.left + 16, r.top + 21, r.width - 24, ink) {return false}
	return frame_target(f, r, t, fill) && inside_clip(f, r)
}

@(private)
inside_clip :: proc(f: ^Frame, r: ui.Rect) -> bool {
	c := current_clip(f)
	return r.left >= c.left && r.top >= c.top && r.left + r.width <= c.left + c.width && r.top + r.height <= c.top + c.height
}

// frame_label, but true only when every character of text is inside the clip.
// text is already sanitized.
@(private)
whole_label :: proc(f: ^Frame, text: string, style: Style, x, baseline, width: f32, color: ui.Color) -> bool {
	if !(width > 0) || text == "" {return false}
	measured, err := txt.font_measure(&f.fonts[style], text)
	if err != .None || !(measured.advance <= f64(width)) {return false}
	size := style_size(style)
	if !inside_clip(f, {x, baseline - size, f32(measured.advance), size * 1.4}) {return false}
	before := f.label_count
	frame_label(f, text, style, x, baseline, width, color)
	return f.label_count > before && f.labels[before].text == text
}

// The question on at most two lines of this width. False when two do not hold it.
@(private)
prompt_lines :: proc(f: ^Frame, text: string, width: f32) -> (first, second: string, ok: bool) {
	if !(width > 0) || text == "" {return}
	font := &f.fonts[Style.Strong]
	cut, err := txt.fit(text, font, f64(width), f.allocator)
	if err != .None || cut.over {return}
	if cut.whole {return text, "", true}
	end, next := cut.end, cut.end
	if cut.space > 0 {end, next = cut.space, cut.after}
	first, second = text[:end], text[next:]
	if second == "" {return first, "", true}
	rest, rest_err := txt.font_measure(font, second)
	if rest_err != .None || !(rest.advance <= f64(width)) {return "", "", false}
	return first, second, true
}
