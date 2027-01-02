#+build darwin
// The frame builder. Every call is safe at a limit: the item is left out and
// counted, so a draw never fails because of data.
//
// Labels lie above every rectangle (scene_paint draws all quads, then all
// text). Do not put a panel over text; give it its own area.
package appshell

import "core:mem"
import "core:unicode/utf8"

import paint "../../vendor/emaki/odin/gekko/scene_paint"
import txt "../../vendor/emaki/odin/gekko/text"
import ui "../../vendor/emaki/odin/gekko/ui"

MAX_QUADS :: 1024
MAX_LABELS :: 512
MAX_TEXT :: 64 * 1024

@(private)
MAX_LABEL_BYTES :: 1024
@(private)
MAX_CLIPS :: 32
@(private)
ELLIPSIS :: "…"

Style :: enum u8 {
	Title,
	Body,
	Strong,
	Small,
}

@(private)
style_size :: proc "contextless" (style: Style) -> f32 {
	switch style {
	case .Title: return 20
	case .Body: return 13
	case .Strong: return 14
	case .Small: return 11
	}
	return 13
}

// Heap allocated inside the shell; labels borrow text.
Frame :: struct {
	scene:        ^ui.Window, // the builder of the current frame
	viewport:     ui.Rect,
	labels:       [MAX_LABELS]paint.Label,
	label_count:  int,
	text:         [MAX_TEXT]u8,
	text_used:    int,
	clips:        [MAX_CLIPS]ui.Rect, // the effective clip of each level
	depth:        int,
	targets:      [MAX_QUADS]u64,
	target_count: int,
	quads:        int,
	dropped:      int, // items left out at a limit
	fonts:        [Style]txt.Font,
	allocator:    mem.Allocator,
}

@(private)
frame_init :: proc(f: ^Frame, a: mem.Allocator) -> bool {
	f.allocator = a
	for style in Style {
		if txt.font_init(&f.fonts[style], "", f64(style_size(style)), a) != .None {
			frame_destroy(f)
			return false
		}
	}
	return true
}

@(private)
frame_destroy :: proc(f: ^Frame) {
	for style in Style {
		txt.font_destroy(&f.fonts[style])
	}
}

@(private)
frame_reset :: proc(f: ^Frame, scene: ^ui.Window, viewport: ui.Rect) {
	f.scene = scene
	f.viewport = viewport
	f.label_count, f.text_used, f.depth, f.target_count, f.quads, f.dropped = 0, 0, 0, 0, 0, 0
}

@(private)
current_clip :: proc(f: ^Frame) -> ui.Rect {
	return f.clips[f.depth - 1] if f.depth > 0 else f.viewport
}

// Negative extents become empty; a rect that is not finite is refused.
@(private)
clean :: proc(r: ui.Rect) -> (ui.Rect, bool) {
	out := ui.Rect{r.left, r.top, max(r.width, 0), max(r.height, 0)}
	return out, ui.rect_valid(out)
}

@(private)
intersect :: proc(a, b: ui.Rect) -> ui.Rect {
	x0 := max(a.left, b.left)
	y0 := max(a.top, b.top)
	x1 := min(a.left + a.width, b.left + b.width)
	y1 := min(a.top + a.height, b.top + b.height)
	return {x0, y0, max(x1 - x0, 0), max(y1 - y0, 0)}
}

@(private)
visible :: proc(f: ^Frame, r: ui.Rect) -> bool {
	c := intersect(current_clip(f), r)
	return c.width > 0 && c.height > 0
}

frame_push_clip :: proc(f: ^Frame, r: ui.Rect) -> bool {
	if f.depth >= MAX_CLIPS {
		f.dropped += 1
		return false
	}
	rect, ok := clean(r)
	if !ok {
		f.dropped += 1
		return false
	}
	if ui.push_clip(f.scene, rect) != .None {
		f.dropped += 1
		return false
	}
	f.clips[f.depth] = intersect(current_clip(f), rect)
	f.depth += 1
	return true
}

frame_pop_clip :: proc(f: ^Frame) {
	if f.depth == 0 {return}
	f.depth -= 1
	_ = ui.pop_clip(f.scene)
}

// False: left out (nothing visible, or counted at a limit).
@(private)
admit_quad :: proc(f: ^Frame, r: ui.Rect) -> (ui.Rect, bool) {
	rect, ok := clean(r)
	if !ok {
		f.dropped += 1
		return {}, false
	}
	if !visible(f, rect) {return {}, false}
	if f.quads >= MAX_QUADS {
		f.dropped += 1
		return {}, false
	}
	return rect, true
}

frame_rect :: proc(f: ^Frame, r: ui.Rect, color: ui.Color) {
	rect, ok := admit_quad(f, r)
	if !ok {return}
	if ui.add_decoration(f.scene, rect, .Ordinary, color) == .None {f.quads += 1}
}

@(private)
target_id :: proc "contextless" (t: Target) -> u64 {
	return u64(t.kind) << 56 | (t.key & MAX_TARGET_KEY)
}

@(private)
target_of :: proc "contextless" (id: u64) -> Target {
	return {kind = u8(id >> 56), key = id & MAX_TARGET_KEY}
}

// A clickable rectangle. False when it was not added: hidden, a repeated
// target, a key or kind out of range, or a limit.
frame_target :: proc(f: ^Frame, r: ui.Rect, t: Target, color: ui.Color) -> bool {
	if t.kind == 0 || t.key > MAX_TARGET_KEY {
		f.dropped += 1
		return false
	}
	rect, ok := admit_quad(f, r)
	if !ok {return false}
	id := target_id(t)
	for other in f.targets[:f.target_count] {
		// The scene would refuse the whole frame for a repeated id.
		if other == id {
			f.dropped += 1
			return false
		}
	}
	if ui.add_target(f.scene, ui.ID(id), rect, .Ordinary, false, color) != .None {return false}
	f.targets[f.target_count] = id
	f.target_count += 1
	f.quads += 1
	return true
}

// Copies s into out, replacing what a single line may not hold: a control or
// line separator becomes a space, a byte that is not UTF-8 becomes '?'. Cuts at
// a character boundary.
@(private)
sanitize :: proc(out: []u8, s: string) -> int {
	n := 0
	i := 0
	for i < len(s) {
		r, w := utf8.decode_rune_in_string(s[i:])
		piece := s[i:i + max(w, 1)]
		switch {
		case r == utf8.RUNE_ERROR && w <= 1:
			piece = "?"
		case r < 0x20 || r == 0x7F || r == 0x85 || r == 0x2028 || r == 0x2029:
			piece = " "
		}
		if n + len(piece) > len(out) {break}
		n += copy(out[n:], piece)
		i += max(w, 1)
	}
	return n
}

// Cuts text to the width and puts an ellipsis where it cuts. buf receives the
// result. False when nothing fits.
@(private)
fit_text :: proc(f: ^Frame, buf: []u8, text: string, style: Style, width: f32) -> (string, bool) {
	font := &f.fonts[style]
	whole, err := txt.fit(text, font, f64(width), f.allocator)
	if err != .None {return "", false}
	if whole.whole && !whole.over {return text, true}
	mark, merr := txt.font_measure(font, ELLIPSIS)
	if merr != .None || mark.advance > f64(width) {return "", false}
	end := 0
	room := f64(width) - mark.advance
	if room > 0 {
		cut, cerr := txt.fit(text, font, room, f.allocator)
		if cerr != .None {return "", false}
		if !cut.over {end = cut.end}
	}
	for {
		n := copy(buf, text[:end])
		n += copy(buf[n:], ELLIPSIS)
		m, e := txt.font_measure(font, string(buf[:n]))
		if e != .None {return "", false}
		if m.advance <= f64(width) || end == 0 {return string(buf[:n]), true}
		// A prefix shaped with the mark can be wider than its parts.
		_, size := utf8.decode_last_rune_in_string(text[:end])
		end -= size
	}
}

// One line of text whose pen starts at x on baseline, at most width wide. The
// text is copied. Its clip is the clip stack, not width.
frame_label :: proc(f: ^Frame, text: string, style: Style, x, baseline, width: f32, color: ui.Color) {
	if !(width > 0) || text == "" {return}
	size := style_size(style)
	box, ok := clean({x, baseline - size, width, size * 1.4})
	if !ok {
		f.dropped += 1
		return
	}
	clip := current_clip(f)
	if !visible(f, box) {return}
	if f.label_count >= MAX_LABELS {
		f.dropped += 1
		return
	}
	line: [MAX_LABEL_BYTES]u8
	n := sanitize(line[:], text)
	shown := string(line[:n])
	cut: [MAX_LABEL_BYTES + len(ELLIPSIS)]u8
	if f32(n) * size > width {
		fitted, fits := fit_text(f, cut[:], shown, style, width)
		if !fits {
			f.dropped += 1
			return
		}
		shown = fitted
	}
	if len(shown) == 0 {return}
	if len(shown) > MAX_TEXT - f.text_used {
		f.dropped += 1
		return
	}
	start := f.text_used
	f.text_used += copy(f.text[start:], shown)
	when MUTANT == "label_unclipped" {
		clip = f.viewport
	}
	f.labels[f.label_count] = paint.Label {
		text     = string(f.text[start:f.text_used]),
		size_pt  = f64(size),
		tint     = color,
		baseline = {f64(x), f64(baseline)},
		clip     = clip,
	}
	f.label_count += 1
}
