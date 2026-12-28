// HTML to readable text in one forward pass. State is a few counters and fixed
// arrays, never one frame per open element, so depth costs nothing and the
// work is linear in the input.
package connector_web

import "core:encoding/entity"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_TAGS :: 400_000
@(private)
MAX_OUTPUT :: 2 * 1024 * 1024
@(private)
MAX_LINKS :: 50
@(private)
MAX_LEVELS :: 16 // lists and tables
@(private)
MAX_REGIONS :: 64
@(private)
MAX_REGION_NAMES :: 8
@(private)
MIN_REGION :: 80
@(private)
MAX_NAME :: 32

Extract :: struct {
	text:                                        string,
	title, description, published_at, canonical: Maybe(string),
	links:                                       []string,
	truncated:                                   bool,
	work:                                        int,
}

@(private)
Name :: struct {
	b: [MAX_NAME]u8, // lower case
	n: int,
}

@(private)
name_text :: proc "contextless" (n: ^Name) -> string {
	return string(n.b[:n.n])
}

// The attributes the pass reads. Values are raw slices of the input.
@(private)
Attribute :: enum u8 {
	Hidden,
	Aria_Hidden,
	Style,
	Role,
	Href,
	Alt,
	Start,
	Property,
	Name,
	Itemprop,
	Content,
	Rel,
	Type,
}

@(private)
ATTRIBUTE_NAMES := [Attribute]string {
	.Hidden = "hidden", .Aria_Hidden = "aria-hidden", .Style = "style", .Role = "role", .Href = "href", .Alt = "alt",
	.Start = "start", .Property = "property", .Name = "name", .Itemprop = "itemprop", .Content = "content", .Rel = "rel",
	.Type = "type",
}

@(private)
Tag :: struct {
	name:           Name,
	closing, self:  bool,
	has:            bit_set[Attribute],
	value:          [Attribute]string,
}

@(private)
List :: struct {
	ordered, item: bool,
	next:          int,
}

@(private)
Table :: struct {
	layout, row, cell, header: bool,
	cells, rows:               int,
}

@(private)
Region_Name :: struct {
	name:       Name,
	count, top: int,
}

@(private)
Region :: struct {
	slot, level, prev:          int,
	article, open:              bool,
	start, end, seen_at, seen: int,
}

@(private)
Link :: enum u8 {
	None,
	Wanted, // no visible text yet
	Open,
}

@(private)
Html :: struct {
	input:                string,
	out:                  [dynamic]u8,
	failed, full:         bool,
	truncated:            bool,
	work, tags, visible:  int,
	// The pending separator before the next visible character.
	breaks:               int,
	space, glue:          bool,
	bar:                  string, // of a table cell, written before its first content
	line_start:           bool,
	quote, quote_low:     int,
	lists:                [MAX_LEVELS]List,
	depth:                int,
	marker:               [32]u8,
	marker_n:             int,
	heading:              int,
	heading_mark:         bool,
	pre:                  int,
	pre_first:            bool,
	code:                 int,
	code_open:            bool,
	link:                 Link,
	visible_only:         bool,
	href:                 string, // raw attribute value
	url:                  [MAX_URL]u8,
	url_n:                int,
	links:                [dynamic]string,
	tables:               [MAX_LEVELS]Table,
	table_n, table_over:  int,
	names:                [MAX_REGION_NAMES]Region_Name,
	name_n:               int,
	regions:              [MAX_REGIONS]Region,
	region_n:             int,
	skip:                 Name,
	skip_count:           int,
	base:                 [MAX_URL]u8,
	base_n:               int,
	based:                bool,
	title:                string,
	titled:               bool,
	og_title, described:  string,
	dates:                [3]string,
	ld_date, canonical:   string,
	allocator:            mem.Allocator,
}

@(private)
raw :: proc(h: ^Html, s: string) {
	if h.full || h.failed || len(s) == 0 {return}
	if len(h.out) + len(s) > MAX_OUTPUT {
		h.full, h.truncated = true, true
		return
	}
	if _, err := append(&h.out, s); err != nil {h.failed = true}
	h.line_start = s[len(s) - 1] == '\n'
}

@(private)
quote_prefix :: proc(h: ^Html, n: int) {
	for _ in 0 ..< min(n, 8) {raw(h, "> ")}
}

@(private)
indent :: proc(h: ^Html, n: int) {
	for _ in 0 ..< n {raw(h, "  ")}
}

@(private)
line_prefix :: proc(h: ^Html) {
	quote_prefix(h, h.quote)
	level := min(h.depth, MAX_LEVELS)
	if h.marker_n > 0 {
		indent(h, max(level - 1, 0))
		raw(h, string(h.marker[:h.marker_n]))
		h.marker_n = 0
	} else if level > 0 && h.lists[level - 1].item {
		indent(h, level)
	}
}

// Writes the pending newlines and line prefix, or else one space.
@(private)
flush :: proc(h: ^Html) {
	switch {
	case len(h.out) == 0:
		line_prefix(h)
	case h.breaks > 0 || h.line_start:
		if !h.line_start {raw(h, "\n")}
		if h.breaks > 1 {
			for _ in 0 ..< min(h.quote_low, h.quote, 8) {raw(h, ">")}
			raw(h, "\n")
		}
		line_prefix(h)
	case:
		if h.space && !h.glue && h.bar == "" {raw(h, " ")}
		if h.marker_n > 0 {
			raw(h, string(h.marker[:h.marker_n]))
			h.marker_n = 0
		}
	}
	h.breaks, h.space, h.glue = 0, false, false
	h.quote_low = h.quote
	if h.bar != "" {
		raw(h, h.bar)
		h.bar = ""
	}
}

@(private)
data_cell :: proc(h: ^Html) -> bool {
	if h.table_n == 0 {return false}
	t := &h.tables[h.table_n - 1]
	return !t.layout && t.cell
}

@(private)
close_code :: proc(h: ^Html) {
	if h.code_open {
		raw(h, "`")
		h.code_open = false
	}
}

@(private)
add_link :: proc(h: ^Html, url: string) {
	for l in h.links {
		if l == url {return}
	}
	if len(h.links) >= MAX_LINKS {
		h.truncated = true
		return
	}
	copy_, err := strings.clone(url, h.allocator)
	if err != nil {
		h.failed = true
		return
	}
	if _, aerr := append(&h.links, copy_); aerr != nil {h.failed = true}
}

@(private)
close_link :: proc(h: ^Html) {
	if h.link == .Open {
		url := string(h.url[:h.url_n])
		raw(h, "](")
		raw(h, url)
		raw(h, ")")
		if !h.full {add_link(h, url)}
	}
	h.link = .None
}

@(private)
request_break :: proc(h: ^Html, n: int) {
	if h.pre > 0 {
		if !h.line_start {raw(h, "\n")}
		return
	}
	if h.heading > 0 || data_cell(h) {
		h.space = true
		return
	}
	close_code(h)
	// A block break after some text closes the link there.
	if h.link == .Open {close_link(h)}
	h.breaks = max(h.breaks, n)
}

@(private)
base_text :: proc(h: ^Html) -> string {
	return string(h.base[:h.base_n])
}

// A raw attribute value with its entities decoded and cleaned, into out.
// over is set when it did not fit.
@(private)
decode_value :: proc(h: ^Html, value: string, out: []u8) -> (s: string, over: bool) {
	n := 0
	for i := 0; i < len(value); {
		piece: [8]u8
		size, used := 0, 1
		c := value[i]
		if c == '&' {
			b, w, j := entity.unescape_entity(value[i:])
			// In an attribute, a name without ";" before "=" or a letter stays as written.
			kept := j > 1 && value[i + 1] != '#' && value[i + j - 1] != ';' && i + j < len(value) && is_name_tail(value[i + j])
			if j > 0 && !kept {
				piece, size, used = b, w, j
			} else {
				piece[0], size = '&', 1
			}
		} else {
			piece[0], size = c, 1
		}
		if n + size > len(out) {return string(out[:n]), true}
		n += copy(out[n:], piece[:size])
		i += used
		h.work += used
	}
	return string(out[:n]), false
}

@(private)
is_name_tail :: proc "contextless" (c: u8) -> bool {
	return c == '=' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

// One visible rune.
@(private)
emit :: proc(h: ^Html, piece: string) {
	if h.full {return}
	flush(h)
	if h.heading_mark {
		h.heading_mark = false
		marks := "###### "
		raw(h, marks[6 - h.heading:])
	}
	if h.link == .Wanted {
		h.link = .None
		buf: [MAX_URL]u8 = ---
		href, over := decode_value(h, h.href, buf[:])
		if over {
			h.truncated = true
		} else {
			url, st := join_into(h.url[:], base_text(h), href)
			switch st {
			case .Ok:
				h.url_n = len(url)
				h.link = .Open
				raw(h, "[")
			case .Too_Long:
				h.truncated = true
			case .Refused:
			}
		}
	}
	if h.code > 0 && !h.code_open && h.pre == 0 {
		h.code_open = true
		raw(h, "`")
	}
	if piece == "|" && data_cell(h) {raw(h, "\\")}
	raw(h, piece)
	h.visible += 1
}

// One decoded rune of page text.
@(private)
put_rune :: proc(h: ^Html, r: rune) {
	r := r
	if r == '\r' {r = '\n'}
	if !allowed_rune(r) && r != '\f' {return}
	bytes, n := utf8.encode_rune(r)
	piece := string(bytes[:n])
	if h.pre > 0 {
		if r == '\n' {
			if h.pre_first {
				h.pre_first = false
				return
			}
			if h.line_start {
				for _ in 0 ..< min(h.quote, 8) {raw(h, ">")}
			}
			raw(h, "\n")
			return
		}
		h.pre_first = false
		if h.line_start {
			line_prefix(h)
			h.line_start = false
		}
		raw(h, piece)
		if r != ' ' && r != '\t' {h.visible += 1}
		return
	}
	if r == ' ' || r == '\t' || r == '\n' || r == '\f' {
		h.space = true
		return
	}
	emit(h, piece)
}

@(private)
put_string :: proc(h: ^Html, s: string) {
	for r in s {put_rune(h, r)}
}

// Text between tags; entities follow the HTML5 rules.
@(private)
put_text :: proc(h: ^Html, s: string) {
	for i := 0; i < len(s) && !h.full && !h.failed; {
		if s[i] == '&' {
			b, w, j := entity.unescape_entity(s[i:])
			if j > 0 {
				for r in string(b[:w]) {put_rune(h, r)}
				i += j
				h.work += j
				continue
			}
		}
		r, size := utf8.decode_rune_in_string(s[i:])
		put_rune(h, r)
		i += size
		h.work += size
	}
}

@(private)
one_of :: proc(s: string, list: ..string) -> bool {
	for l in list {
		if s == l {return true}
	}
	return false
}

@(private)
is_void :: proc(name: string) -> bool {
	return one_of(name, "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr", "param", "keygen")
}

@(private)
is_block :: proc(name: string) -> bool {
	return one_of(name, "p", "h1", "h2", "h3", "h4", "h5", "h6", "table", "pre", "blockquote", "hr", "article", "main", "ul", "ol", "dl",
		"div", "section", "header", "footer", "nav", "aside", "figure", "figcaption", "form", "fieldset", "details", "summary",
		"address", "li", "dt", "dd", "tr")
}

@(private)
is_raw :: proc(name: string) -> bool {
	return one_of(name, "script", "style", "iframe", "noembed", "noframes", "xmp", "textarea", "title")
}

@(private)
is_name_start :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// Parses the tag at s[0] == '<'. size is 0 when the tag is unfinished.
@(private)
read_tag :: proc(s: string, tag: ^Tag) -> (size: int) {
	tag^ = {}
	i := 1
	if i < len(s) && s[i] == '/' {
		tag.closing = true
		i += 1
	}
	for i < len(s) && !is_space(s[i]) && s[i] != '/' && s[i] != '>' {
		if tag.name.n < MAX_NAME {
			c := s[i]
			tag.name.b[tag.name.n] = c >= 'A' && c <= 'Z' ? c + 32 : c
			tag.name.n += 1
		}
		i += 1
	}
	for i < len(s) {
		c := s[i]
		if c == '>' {return i + 1}
		if is_space(c) || c == '/' {
			tag.self = c == '/'
			i += 1
			continue
		}
		tag.self = false
		start := i
		i += 1 // a leading "=" belongs to the name
		for i < len(s) && !is_space(s[i]) && s[i] != '/' && s[i] != '>' && s[i] != '=' {i += 1}
		name := s[start:i]
		for i < len(s) && is_space(s[i]) {i += 1}
		value := ""
		if i < len(s) && s[i] == '=' {
			i += 1
			for i < len(s) && is_space(s[i]) {i += 1}
			if i < len(s) && (s[i] == '"' || s[i] == '\'') {
				end := strings.index_byte(s[i + 1:], s[i])
				if end < 0 {return 0}
				value = s[i + 1:i + 1 + end]
				i += end + 2
			} else {
				from := i
				for i < len(s) && !is_space(s[i]) && s[i] != '>' {i += 1}
				value = s[from:i]
			}
		}
		for a in Attribute {
			// The first of two equal attributes wins.
			if a not_in tag.has && len(name) == len(ATTRIBUTE_NAMES[a]) && strings.equal_fold(name, ATTRIBUTE_NAMES[a]) {
				tag.has += {a}
				tag.value[a] = value
				break
			}
		}
	}
	return 0
}

// display:none or visibility:hidden, ignoring spaces and case.
@(private)
style_hides :: proc(style: string) -> bool {
	buf: [32]u8
	n := 0
	for i in 0 ..= len(style) {
		if i == len(style) || style[i] == ';' {
			d := string(buf[:n])
			if strings.has_prefix(d, "display:none") || strings.has_prefix(d, "visibility:hidden") {return true}
			n = 0
			continue
		}
		c := style[i]
		if is_space(c) || n == len(buf) {continue}
		buf[n] = c >= 'A' && c <= 'Z' ? c + 32 : c
		n += 1
	}
	return false
}

@(private)
is_hidden :: proc(t: ^Tag) -> bool {
	return .Hidden in t.has || (.Aria_Hidden in t.has && strings.equal_fold(t.value[.Aria_Hidden], "true")) ||
	       (.Style in t.has && style_hides(t.value[.Style]))
}

// The end of a raw element: (content length, bytes consumed).
@(private)
raw_content :: proc(s, name: string) -> (content, size: int) {
	for i := 0; i < len(s); {
		at := strings.index_byte(s[i:], '<')
		if at < 0 {break}
		i += at
		rest := s[i + 1:]
		if len(rest) > len(name) && rest[0] == '/' && strings.equal_fold(rest[1:1 + len(name)], name) {
			after := 2 + len(name)
			if i + after == len(s) {return i, len(s)}
			c := s[i + after]
			if is_space(c) || c == '/' || c == '>' {
				end := strings.index_byte(s[i + after:], '>')
				if end < 0 {return i, len(s)}
				return i, i + after + end + 1
			}
		}
		i += 1
	}
	return len(s), len(s)
}

// The first "datePublished": "..." of a linked data script, found by text.
@(private)
linked_date :: proc(script: string) -> string {
	KEY :: "\"datePublished\""
	s := script
	for {
		at := strings.index(s, KEY)
		if at < 0 {return ""}
		s = s[at + len(KEY):]
		i := 0
		for i < len(s) && is_space(s[i]) {i += 1}
		if i >= len(s) || s[i] != ':' {continue}
		i += 1
		for i < len(s) && is_space(s[i]) {i += 1}
		if i >= len(s) || s[i] != '"' {continue}
		i += 1
		end := strings.index_byte(s[i:], '"')
		if end < 0 {return ""}
		return s[i:i + end]
	}
}

@(private)
name_slot :: proc(h: ^Html, name: ^Name) -> int {
	for i in 0 ..< h.name_n {
		if name_text(&h.names[i].name) == name_text(name) {return i}
	}
	return -1
}

@(private)
open_region :: proc(h: ^Html, t: ^Tag) {
	name := name_text(&t.name)
	is_region := name == "article" || name == "main" || (.Role in t.has && strings.equal_fold(t.value[.Role], "main"))
	slot := name_slot(h, &t.name)
	if slot < 0 {
		if !is_region || h.name_n == MAX_REGION_NAMES {return}
		slot = h.name_n
		h.names[slot] = {name = t.name, top = -1}
		h.name_n += 1
	}
	s := &h.names[slot]
	s.count += 1
	h.work += 1
	if !is_region || h.region_n == MAX_REGIONS {return}
	h.regions[h.region_n] = {
		slot = slot, level = s.count, prev = s.top, article = name == "article", open = true,
		start = len(h.out), seen_at = h.visible,
	}
	s.top = h.region_n
	h.region_n += 1
}

@(private)
end_region :: proc(h: ^Html, index: int) {
	r := &h.regions[index]
	r.open, r.end, r.seen = false, len(h.out), h.visible - r.seen_at
}

@(private)
close_region :: proc(h: ^Html, t: ^Tag) {
	slot := name_slot(h, &t.name)
	if slot < 0 {return}
	s := &h.names[slot]
	if s.count == 0 {return}
	if s.top >= 0 && h.regions[s.top].level == s.count {
		end_region(h, s.top)
		s.top = h.regions[s.top].prev
	}
	s.count -= 1
	h.work += 1
}

// A heading, list, pre, hr or table inside a cell makes the tables around it
// layout tables from here on.
@(private)
structural :: proc(h: ^Html) {
	for i in 0 ..< h.table_n {
		if h.tables[i].cell {
			h.tables[i].layout = true
			h.bar = ""
		}
		h.work += 1
	}
}

@(private)
end_cell :: proc(h: ^Html) {
	if h.table_n == 0 {return}
	t := &h.tables[h.table_n - 1]
	if !t.cell {return}
	// An empty cell still has its bar.
	if h.bar != "" {flush(h)}
	close_code(h)
	close_link(h)
	t.cell = false
	h.space = false
}

@(private)
end_row :: proc(h: ^Html) {
	if h.table_n == 0 {return}
	end_cell(h)
	t := &h.tables[h.table_n - 1]
	if !t.row {return}
	t.row = false
	if t.layout {
		request_break(h, 1)
		return
	}
	if t.cells == 0 {return}
	raw(h, " |")
	if t.rows == 0 && t.header {
		raw(h, "\n")
		line_prefix(h)
		for _ in 0 ..< t.cells {
			raw(h, "| --- ")
			h.work += 1
		}
		raw(h, "|")
	}
	t.rows += 1
	h.breaks = max(h.breaks, 1)
}

@(private)
start_row :: proc(h: ^Html) {
	end_row(h)
	t := &h.tables[h.table_n - 1]
	t.row, t.cells = true, 0
	request_break(h, 1)
}

@(private)
start_cell :: proc(h: ^Html, header: bool) {
	if h.table_n == 0 {return}
	end_cell(h)
	t := &h.tables[h.table_n - 1]
	if !t.row {start_row(h)}
	if t.layout {
		request_break(h, 1)
	} else {
		if t.cells == 0 {
			request_break(h, 1)
			h.bar = "| "
		} else {
			h.bar = " | "
		}
		h.space = false
		if header && t.rows == 0 {t.header = true}
	}
	t.cell = true
	// Past the size of one line of bars the table cannot be read anyway.
	t.cells = min(t.cells + 1, 1000)
}

@(private)
end_heading :: proc(h: ^Html) {
	if h.heading == 0 {return}
	h.heading, h.heading_mark = 0, false
	request_break(h, 2)
}

@(private)
start_pre :: proc(h: ^Html) {
	if h.pre > 0 {
		h.pre += 1
		return
	}
	request_break(h, 2)
	flush(h)
	raw(h, "```")
	raw(h, "\n")
	h.pre, h.pre_first = 1, true
}

@(private)
end_pre :: proc(h: ^Html) {
	if h.pre == 0 {return}
	h.pre -= 1
	if h.pre > 0 {return}
	if !h.line_start {raw(h, "\n")}
	line_prefix(h)
	raw(h, "```")
	h.breaks, h.space = 2, false
}

@(private)
list_number :: proc(h: ^Html, n: int) {
	digits: [20]u8
	at := len(digits)
	v := n
	for {
		at -= 1
		digits[at] = u8('0' + v % 10)
		v /= 10
		if v == 0 {break}
	}
	h.marker_n = copy(h.marker[:], digits[at:])
	h.marker_n += copy(h.marker[h.marker_n:], ". ")
}

@(private)
start_element :: proc(h: ^Html, t: ^Tag) {
	name := name_text(&t.name)
	open_region(h, t)
	switch name {
	case "h1", "h2", "h3", "h4", "h5", "h6":
		structural(h)
		end_heading(h)
		request_break(h, 2)
		h.heading, h.heading_mark = int(name[1] - '0'), true
	case "p", "article", "main", "dl":
		request_break(h, 2)
	case "div", "section", "header", "footer", "nav", "aside", "figure", "figcaption", "form", "fieldset", "details", "summary",
	     "address", "dt", "dd", "caption":
		request_break(h, 1)
	case "br":
		if h.pre > 0 {
			put_rune(h, '\n')
		} else if h.heading > 0 || data_cell(h) {
			h.space = true
		} else {
			breaks := min(h.breaks + 1, 2)
			request_break(h, 1)
			h.breaks = max(h.breaks, breaks)
		}
	case "blockquote":
		request_break(h, 2)
		h.quote += 1
	case "hr":
		structural(h)
		request_break(h, 2)
		for r in "---" {
			bytes, n := utf8.encode_rune(r)
			emit(h, string(bytes[:n]))
		}
		request_break(h, 2)
	case "ul", "ol":
		structural(h)
		request_break(h, h.depth == 0 ? 2 : 1)
		if h.depth < MAX_LEVELS {
			first := 1
			if .Start in t.has {
				v := t.value[.Start]
				if n, ok := number(v); ok {first = n}
			}
			h.lists[h.depth] = {ordered = name == "ol", next = first}
		}
		h.depth += 1
	case "li":
		request_break(h, 1)
		level := min(h.depth, MAX_LEVELS)
		if level > 0 && h.lists[level - 1].ordered {
			list_number(h, h.lists[level - 1].next)
			h.lists[level - 1].next += 1
		} else {
			h.marker_n = copy(h.marker[:], "- ")
		}
		if level > 0 {h.lists[level - 1].item = true}
	case "table":
		structural(h)
		request_break(h, 2)
		if h.table_n < MAX_LEVELS {
			h.tables[h.table_n] = {}
			h.table_n += 1
		} else {
			h.table_over += 1
		}
	case "tr":
		if h.table_n > 0 {start_row(h)}
	case "td", "th":
		start_cell(h, name == "th")
	case "pre":
		structural(h)
		start_pre(h)
	case "code":
		if h.pre == 0 {h.code += 1}
	case "a":
		close_code(h)
		close_link(h)
		if !h.visible_only && .Href in t.has {h.link, h.href = .Wanted, t.value[.Href]}
	case "img":
		if .Alt in t.has {
			buf: [MAX_FIELD]u8 = ---
			alt, _ := decode_value(h, t.value[.Alt], buf[:])
			alt = strings.trim(alt, " \t\r\n\f")
			if alt != "" {
				put_string(h, "[image: ")
				put_string(h, alt)
				put_string(h, "]")
			}
		}
	}
}

@(private)
end_element :: proc(h: ^Html, t: ^Tag) {
	name := name_text(&t.name)
	switch name {
	case "h1", "h2", "h3", "h4", "h5", "h6":
		end_heading(h)
	case "p", "article", "main", "dl":
		request_break(h, 2)
	case "div", "section", "header", "footer", "nav", "aside", "figure", "figcaption", "form", "fieldset", "details", "summary",
	     "address", "dt", "dd", "caption":
		request_break(h, 1)
	case "blockquote":
		if h.quote > 0 {
			request_break(h, 2)
			h.quote -= 1
			h.quote_low = min(h.quote_low, h.quote)
		}
	case "ul", "ol":
		if h.depth > 0 {
			h.depth -= 1
			h.marker_n = 0
			request_break(h, h.depth == 0 ? 2 : 1)
		}
	case "li":
		request_break(h, 1)
		level := min(h.depth, MAX_LEVELS)
		if level > 0 {h.lists[level - 1].item = false}
		h.marker_n = 0
	case "table":
		if h.table_over > 0 {
			h.table_over -= 1
		} else if h.table_n > 0 {
			end_row(h)
			h.table_n -= 1
			request_break(h, 2)
		}
	case "tr":
		end_row(h)
	case "td", "th":
		end_cell(h)
	case "pre":
		end_pre(h)
	case "code":
		if h.pre == 0 && h.code > 0 {
			h.code -= 1
			if h.code == 0 {close_code(h)}
		}
	case "a":
		close_code(h)
		close_link(h)
	}
	// After the element's own break, so that the region ends at its text.
	close_region(h, t)
}

@(private)
metadata :: proc(h: ^Html, t: ^Tag) {
	switch name_text(&t.name) {
	case "base":
		if !h.based && .Href in t.has {
			h.based = true
			value: [MAX_URL]u8 = ---
			href, over := decode_value(h, t.value[.Href], value[:])
			if over {return}
			joined: [MAX_URL]u8 = ---
			if url, st := join_into(joined[:], base_text(h), href); st == .Ok {h.base_n = copy(h.base[:], url)}
		}
	case "link":
		if h.canonical == "" && .Rel in t.has && .Href in t.has && len(t.value[.Rel]) <= 256 {
			rel := t.value[.Rel]
			for part in strings.fields_iterator(&rel) {
				if strings.equal_fold(part, "canonical") {h.canonical = t.value[.Href]}
			}
		}
	case "meta":
		if .Content not_in t.has {return}
		content := t.value[.Content]
		for a in ([]Attribute{.Property, .Name, .Itemprop}) {
			if a not_in t.has {continue}
			key := t.value[a]
			switch {
			case strings.equal_fold(key, "og:title"):
				if h.og_title == "" {h.og_title = content}
			case strings.equal_fold(key, "description"), strings.equal_fold(key, "og:description"):
				if h.described == "" {h.described = content}
			case strings.equal_fold(key, "article:published_time"):
				if h.dates[0] == "" {h.dates[0] = content}
			case strings.equal_fold(key, "datePublished"):
				if h.dates[1] == "" {h.dates[1] = content}
			case strings.equal_fold(key, "date"):
				if h.dates[2] == "" {h.dates[2] = content}
			}
		}
	}
}

// The tokenizer. Each byte is consumed once.
@(private)
pass :: proc(h: ^Html) {
	s := h.input
	tag: Tag
	for i := 0; i < len(s) && !h.full && !h.failed; {
		if s[i] != '<' {
			end := strings.index_byte(s[i:], '<')
			if end < 0 {end = len(s) - i}
			if h.skip_count == 0 {
				put_text(h, s[i:i + end])
			} else {
				h.work += end
			}
			i += end
			continue
		}
		rest := s[i:]
		if len(rest) > 1 && (rest[1] == '!' || rest[1] == '?') {
			size := 0
			if strings.has_prefix(rest, "<!--") {
				end := strings.index(rest[2:], "-->")
				size = end < 0 ? len(rest) : 2 + end + 3
			} else {
				end := strings.index_byte(rest, '>')
				size = end < 0 ? len(rest) : end + 1
			}
			h.work += size
			i += size
			continue
		}
		if !(len(rest) > 1 && is_name_start(rest[1])) && !(len(rest) > 2 && rest[1] == '/' && is_name_start(rest[2])) {
			if h.skip_count == 0 {put_rune(h, '<')}
			h.work += 1
			i += 1
			continue
		}
		size := read_tag(rest, &tag)
		if size == 0 {
			h.work += len(rest)
			break // an unfinished tag ends the input
		}
		i += size
		h.work += size
		h.tags += 1
		if h.tags > MAX_TAGS {
			h.truncated = true
			break
		}
		name := name_text(&tag.name)

		if !tag.closing && is_raw(name) {
			content, used := raw_content(s[i:], name)
			body := s[i:i + content]
			i += used
			h.work += used
			if h.skip_count > 0 {continue}
			if name == "title" && !h.titled {
				h.titled, h.title = true, body
			} else if name == "script" && h.ld_date == "" && .Type in tag.has && strings.contains(tag.value[.Type], "ld+json") {
				h.ld_date = linked_date(body)
				h.work += len(body)
			}
			when MUTANT == "script_kept" {
				if name == "script" {put_string(h, body)}
			}
			continue
		}

		if h.skip_count > 0 {
			skipped := name_text(&h.skip)
			// A hidden paragraph also ends at the next block.
			if skipped == "p" && !tag.closing && is_block(name) {
				h.skip_count = 0
			} else {
				if name == skipped {
					if tag.closing {
						h.skip_count -= 1
					} else if !(tag.self && name == "svg") {
						h.skip_count += 1
					}
				}
				continue
			}
		}

		if tag.closing {
			end_element(h, &tag)
			continue
		}
		if one_of(name, "noscript", "svg", "template", "select", "object") || is_hidden(&tag) {
			if !is_void(name) && !(tag.self && name == "svg") {
				h.skip, h.skip_count = tag.name, 1
			}
			continue
		}
		metadata(h, &tag)
		start_element(h, &tag)
	}
}

@(private)
field :: proc(h: ^Html, value: string) -> (Maybe(string), Status) {
	if value == "" {return nil, .Ok}
	buf: [MAX_FIELD]u8 = ---
	decoded, _ := decode_value(h, value, buf[:])
	cleaned, st := clean_text(decoded)
	if st != .Ok {return nil, st}
	defer delete(cleaned)
	short, _ := cut(cleaned, MAX_FIELD, MAX_FIELD)
	out := collapse(short, h.allocator)
	if out == "" {return nil, .Ok}
	return out, .Ok
}

@(private)
address_field :: proc(h: ^Html, value: string) -> (Maybe(string), Status) {
	if value == "" {return nil, .Ok}
	buf: [MAX_URL]u8 = ---
	href, over := decode_value(h, value, buf[:])
	if over {return nil, .Ok}
	url, ok := join_url(base_text(h), href, h.allocator)
	if !ok {return nil, .Ok}
	return url, .Ok
}

@(private)
chosen_range :: proc(h: ^Html) -> (from, to: int) {
	best: ^Region
	for i in 0 ..< h.region_n {
		if h.regions[i].open {end_region(h, i)}
		r := &h.regions[i]
		if r.seen < MIN_REGION {continue}
		if best == nil || (r.article && !best.article) || (r.article == best.article && r.seen > best.seen) {best = r}
	}
	if best == nil {return 0, len(h.out)}
	return best.start, best.end
}

// Strings of the result are allocated with allocator, which should be an arena.
html_to_text :: proc(input, base: string, max_chars: int, allocator := context.allocator, visible_only := false) -> (e: Extract, st: Status) {
	h, err := new(Html)
	if err != nil {return {}, .Memory}
	defer free(h)
	h.input, h.allocator, h.visible_only = input, allocator, visible_only
	h.base_n = copy(h.base[:], base)
	h.links.allocator = allocator
	h.out.allocator = context.allocator
	defer delete(h.out)
	pass(h)
	// Close what is still open, as at the end of the document.
	for h.pre > 0 {end_pre(h)}
	for h.table_n > 0 {
		end_row(h)
		h.table_n -= 1
	}
	close_code(h)
	close_link(h)

	from, to := chosen_range(h)
	chosen := string(h.out[from:to])
	chosen = strings.trim_right(strings.trim_left(chosen, "\n"), " \t\n")
	short, was_cut := cut(chosen, max_chars, max(int))
	text, cerr := strings.clone(short, allocator)
	if cerr != nil {return {}, .Memory}
	e.text = text
	e.truncated = h.truncated || was_cut
	e.links = h.links[:]

	title := h.title != "" ? h.title : h.og_title
	if e.title, st = field(h, title); st != .Ok {return {}, st}
	if e.title == nil && h.title != "" {
		if e.title, st = field(h, h.og_title); st != .Ok {return {}, st}
	}
	if e.description, st = field(h, h.described); st != .Ok {return {}, st}
	date := h.ld_date
	for d in ([]string{h.dates[2], h.dates[1], h.dates[0]}) {
		if d != "" {date = d}
	}
	if e.published_at, st = field(h, date); st != .Ok {return {}, st}
	if d, ok := e.published_at.?; ok {
		if t, parsed := parse_date(d); parsed {e.published_at = format_time(t, allocator)}
	}
	if e.canonical, st = address_field(h, h.canonical); st != .Ok {return {}, st}
	e.work = h.work
	if h.failed {return {}, .Memory}
	return e, .Ok
}
