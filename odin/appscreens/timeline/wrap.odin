#+build darwin
// Output text as lines of the detail pane.
package timeline_screen

import "core:mem"
import "core:strings"
import "core:unicode"

import markdown "markdown"

COLUMNS :: 80
@(private)
BREAK_WINDOW :: 20 // a space this close to the end is where a line is cut

@(private)
columns_of :: proc(r: rune) -> int {
	if unicode.is_combining(r) {return 0}
	if r < 0x20 || r == 0x7F {return 1} // a tab counts 1
	return unicode.normalized_east_asian_width(r)
}

@(private)
width_of :: proc(text: string) -> (n: int) {
	for r in text {n += columns_of(r)}
	return
}

// Writes the line when out has room for it and returns the next count.
@(private)
emit :: proc(out: []string, count: int, line: string) -> int {
	if count < len(out) {out[count] = line}
	return count + 1
}

// The lines of one segment without a line break.
@(private)
cut_segment :: proc(segment: string, out: []string, count: int, literal := false) -> int {
	n := count
	start, column := 0, 0
	space, space_column := -1, 0
	for r, i in segment {
		w := columns_of(r)
		if w > 0 && column + w > COLUMNS && i > start {
			if !literal && r == ' ' {
				n = emit(out, n, segment[start:i])
				start, column, space = i + 1, 0, -1
				continue
			}
			if space >= 0 && space_column >= COLUMNS - BREAK_WINDOW {
				n = emit(out, n, segment[start:space])
				start = space + 1
				column = width_of(segment[start:i])
			} else {
				n = emit(out, n, segment[start:i])
				start, column = i, 0
			}
			space = -1
		}
		if !literal && r == ' ' {space, space_column = i, column}
		column += w
	}
	// An empty segment is still a line.
	if start < len(segment) || n == count {n = emit(out, n, segment[min(start, len(segment)):])}
	return n
}

@(private)
cut_lines :: proc(text: string, out: []string) -> (count: int) {
	if text == "" {return 0}
	rest := text[:len(text) - 1] if text[len(text) - 1] == '\n' else text
	for {
		end := strings.index_byte(rest, '\n')
		segment := rest if end < 0 else rest[:end]
		if len(segment) > 0 && segment[len(segment) - 1] == '\r' {segment = segment[:len(segment) - 1]}
		count = cut_segment(segment, out, count)
		if end < 0 {return}
		rest = rest[end + 1:]
	}
}

// Cuts text into lines of at most COLUMNS columns. The lines borrow text.
wrap :: proc(text: string, a: mem.Allocator) -> ([]string, bool) {
	// The first pass counts, so that the slice has its exact size.
	lines, err := make([]string, cut_lines(text, nil), a)
	if err != nil {return nil, false}
	cut_lines(text, lines)
	return lines, true
}

// Reuses the plain wrap and never drops a byte at a code row boundary.
// dst and rows belong to the snapshot allocator. Text only shrinks during
// scanning, so each remaining source segment fits in the remaining storage.
@(private)
cut_markdown :: proc(text: string, dst: []u8, out: []string, styles: []markdown.Style) -> (count: int) {
	if text == "" {return 0}
	rest := text[:len(text) - 1] if text[len(text) - 1] == '\n' else text
	fence: markdown.Fence
	used := 0
	for {
		end := strings.index_byte(rest, '\n')
		segment := rest if end < 0 else rest[:end]
		if len(segment) > 0 && segment[len(segment) - 1] == '\r' {segment = segment[:len(segment) - 1]}
		if line, style, show := markdown.scan(&fence, segment, dst[used:]); show {
			used += len(line)
			next := cut_segment(line, out, count, style.block == .Code)
			if len(styles) > 0 {
				styles[count] = style
				style.marker_n, style.bullet = 0, false
				for i in count + 1 ..< next {styles[i] = style}
			}
			count = next
		}
		if end < 0 {return}
		rest = rest[end + 1:]
	}
}

// Rows borrow the rendered bytes, which are also owned by the draft arena.
@(private)
wrap_markdown :: proc(text: string, a: mem.Allocator) -> ([]string, []markdown.Style, bool) {
	dst, derr := make([]u8, len(text), a)
	if derr != nil {return nil, nil, false}
	count := cut_markdown(text, dst, nil, nil)
	lines, lerr := make([]string, count, a)
	if lerr != nil {return nil, nil, false}
	styles, serr := make([]markdown.Style, count, a)
	if serr != nil {return nil, nil, false}
	cut_markdown(text, dst, lines, styles)
	return lines, styles, true
}
