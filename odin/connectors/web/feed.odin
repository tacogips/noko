// RSS 0.9x, 1.0, 2.0 and Atom. A document type is refused, so no internal or
// external entity exists.
package connector_web

import "core:encoding/xml"
import "core:slice"
import "core:strings"
import "core:time"

@(private)
MAX_ENTRIES :: 1000
@(private)
MAX_ANGLES :: 200_000
@(private)
XML_LEVELS :: 64

@(private)
local :: proc(name: string) -> string {
	return name[strings.last_index_byte(name, ':') + 1:]
}

@(private)
named :: proc(doc: ^xml.Document, id: xml.Element_ID, name: string) -> bool {
	e := &doc.elements[id]
	return e.kind == .Element && strings.equal_fold(local(e.ident), name)
}

@(private)
attribute :: proc(e: ^xml.Element, key: string) -> (string, bool) {
	for a in e.attribs {
		if strings.equal_fold(a.key, key) {return a.val, true}
	}
	return "", false
}

// The text under an element. sep puts a space between elements. Text below
// XML_LEVELS is left out and reported.
@(private)
subtree_text :: proc(doc: ^xml.Document, id: xml.Element_ID, sep: bool, b: ^strings.Builder) -> (deep: bool) {
	Frame :: struct {
		id: xml.Element_ID,
		at: int,
	}
	stack: [XML_LEVELS]Frame
	stack[0] = {id, 0}
	n := 1
	for n > 0 {
		f := &stack[n - 1]
		e := &doc.elements[f.id]
		if f.at >= len(e.value) {
			n -= 1
			if sep {strings.write_byte(b, ' ')}
			continue
		}
		v := e.value[f.at]
		f.at += 1
		switch item in v {
		case string:
			strings.write_string(b, item)
		case xml.Element_ID:
			if doc.elements[item].kind != .Element {continue}
			if n == XML_LEVELS {
				deep = true
				continue
			}
			if sep {strings.write_byte(b, ' ')}
			stack[n] = {item, 0}
			n += 1
		}
	}
	return
}

@(private)
Entry :: struct {
	at:     i64,
	dated:  bool,
	record: Record,
}

@(private)
Field :: enum u8 {
	Title,
	Full,
	Summary,
	Pub_Date,
	Published,
	Date,
	Updated,
}

@(private)
field_of :: proc(name: string) -> (Field, bool) {
	l := local(name)
	switch {
	case strings.equal_fold(l, "title"):       return .Title, true
	case strings.equal_fold(l, "encoded"), strings.equal_fold(l, "content"): return .Full, true
	case strings.equal_fold(l, "description"), strings.equal_fold(l, "summary"): return .Summary, true
	case strings.equal_fold(l, "pubDate"):     return .Pub_Date, true
	case strings.equal_fold(l, "published"):   return .Published, true
	case strings.equal_fold(l, "date"):        return .Date, true
	case strings.equal_fold(l, "updated"):     return .Updated, true
	}
	return .Title, false
}

// Collapsed, cleaned and bounded text of one field, in allocator.
@(private)
plain :: proc(s: string, allocator := context.allocator) -> (string, Status) {
	cleaned, st := clean_text(s)
	if st != .Ok {return "", st}
	defer delete(cleaned)
	short, _ := cut(cleaned, MAX_FIELD, MAX_FIELD)
	return collapse(short, allocator), .Ok
}

// One entry, or ok false when it has no valid address. Strings go to allocator.
@(private)
read_entry :: proc(doc: ^xml.Document, id: xml.Element_ID, atom: bool, base: string, allocator := context.allocator) -> (entry: Entry, ok, cut_off: bool, st: Status) {
	fields: [Field]xml.Element_ID
	found: bit_set[Field]
	link_text, link_href: string
	for v in doc.elements[id].value {
		child, is_element := v.(xml.Element_ID)
		if !is_element || doc.elements[child].kind != .Element {continue}
		e := &doc.elements[child]
		if strings.equal_fold(local(e.ident), "link") {
			href, has_href := attribute(e, "href")
			rel, has_rel := attribute(e, "rel")
			if atom {
				if has_href && (!has_rel || strings.equal_fold(rel, "alternate")) && link_text == "" {link_text = href}
				if has_href && link_href == "" {link_href = href}
				continue
			}
			if has_href && link_href == "" {link_href = href}
			if link_text == "" {
				for part in e.value {
					if s, is_string := part.(string); is_string && strings.trim_space(s) != "" {
						link_text = s
						break
					}
				}
			}
			continue
		}
		f, known := field_of(e.ident)
		// The first element with any text wins.
		if known && f not_in found && len(e.value) > 0 {
			fields[f], found = child, found + {f}
		}
	}
	link := link_text != "" ? link_text : link_href
	if link == "" {return}
	url, valid := join_url(base, link, allocator)
	if !valid {return}
	entry.record.url, entry.record.identity = url, url

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	if .Title in found {
		subtree_text(doc, fields[.Title], false, &b)
		if entry.record.title, st = plain(strings.to_string(b), allocator); st != .Ok {return}
	}
	for f in ([]Field{.Pub_Date, .Published, .Date, .Updated}) {
		if f not_in found {continue}
		strings.builder_reset(&b)
		subtree_text(doc, fields[f], false, &b)
		if t, parsed := parse_date(strings.trim_space(strings.to_string(b))); parsed {
			entry.at, entry.dated = t, true
			entry.record.published_at = format_time(t, allocator)
			break
		}
	}
	entry.record.content_scope = "feed-excerpt"
	for f in ([]Field{.Full, .Summary}) {
		if f not_in found {continue}
		e := &doc.elements[fields[f]]
		kind, _ := attribute(e, "type")
		xhtml := strings.equal_fold(kind, "xhtml")
		strings.builder_reset(&b)
		deep := subtree_text(doc, fields[f], xhtml, &b)
		source := strings.to_string(b)
		cut_off |= deep
		if strings.trim_space(source) == "" {continue}
		text: string
		if xhtml {
			cleaned: string
			if cleaned, st = clean_text(source); st != .Ok {return}
			defer delete(cleaned)
			joined := collapse(cleaned)
			defer delete(joined)
			short, was_cut := cut(joined, MAX_FIELD, MAX_FIELD)
			cut_off |= was_cut
			text = strings.clone(short, allocator)
		} else {
			x: Extract
			if x, st = html_to_text(source, url, MAX_FIELD, allocator); st != .Ok {return}
			short, was_cut := cut(x.text, MAX_FIELD, MAX_FIELD)
			cut_off |= was_cut || x.truncated
			text = short
		}
		entry.record.text = text
		if f == .Full {entry.record.content_scope = "feed-content"}
		break
	}
	ok = true
	return
}

@(private)
newer_first :: proc(a, b: Entry) -> bool {
	if a.dated != b.dated {return a.dated}
	if a.at != b.at {return a.at > b.at}
	return a.record.url < b.record.url
}

@(private)
without_declaration :: proc(input: string) -> string {
	if strings.has_prefix(input, "<?xml") && len(input) > 5 && (is_space(input[5]) || input[5] == '?') {
		if end := strings.index(input, "?>"); end >= 0 {return input[end + 2:]}
	}
	return input
}

// Fills r.records and r.truncated. fetched_at must live as long as r.
read_feed :: proc(input, base, fetched_at: string, o: Options, r: ^Result, allocator := context.allocator, source_order := false) -> Status {
	text := without_declaration(input)
	angles := 0
	for i in 0 ..< len(text) {
		if text[i] == '<' {angles += 1}
	}
	if angles > MAX_ANGLES {return .Too_Large}
	// The nil handler matters: the default one prints page data.
	doc, err := xml.parse_string(text, {flags = {.Ignore_Unsupported, .Decode_SGML_Entities}}, "", nil)
	defer xml.destroy(doc)
	if err == .Allocation_Failed {return .Memory}
	if err != .None || doc == nil || doc.element_count == 0 {return .Invalid_Feed}
	if doc.doctype.ident != "" {return .Invalid_Feed}

	root := local(doc.elements[0].ident)
	atom := strings.equal_fold(root, "feed")
	rdf := strings.equal_fold(root, "rdf")
	entry_name := atom ? "entry" : "item"
	if !atom && !rdf && !strings.equal_fold(root, "rss") {return .Invalid_Feed}
	parent := xml.Element_ID(0)

	entries := make([dynamic]Entry)
	defer delete(entries)
	seen_entries := 0
	truncated := false
	// RSS keeps its items in the channel.
	parents := make([dynamic]xml.Element_ID)
	defer delete(parents)
	if atom || rdf {
		append(&parents, parent)
	} else {
		for v in doc.elements[0].value {
			if id, is_element := v.(xml.Element_ID); is_element && named(doc, id, "channel") {append(&parents, id)}
		}
	}
	for p in parents {
		for v in doc.elements[p].value {
			id, is_element := v.(xml.Element_ID)
			if !is_element || !named(doc, id, entry_name) {continue}
			if seen_entries == MAX_ENTRIES {
				truncated = true
				break
			}
			seen_entries += 1
			entry, ok, cut_off, st := read_entry(doc, id, atom, base, allocator)
			if st != .Ok {return st}
			if !ok {continue}
			truncated |= cut_off
			entry.record.fetched_at = fetched_at
			if _, aerr := append(&entries, entry); aerr != nil {return .Memory}
		}
	}

	if !source_order {slice.stable_sort_by(entries[:], newer_first)}
	since, has_since := o.since.?
	until, has_until := o.until.?
	records := make([dynamic]Record, allocator)
	urls := make(map[string]bool)
	defer delete(urls)
	chars := o.max_chars
	for &entry in entries {
		if entry.record.url in urls {continue}
		urls[entry.record.url] = true
		if (has_since || has_until) && !entry.dated {continue}
		if has_since && entry.at < time.to_unix_seconds(since) {continue}
		if has_until && entry.at >= time.to_unix_seconds(until) {continue}
		if len(records) == o.limit {
			truncated = true
			break
		}
		short, was_cut := cut(entry.record.text, chars, max(int))
		truncated |= was_cut
		entry.record.text = short
		chars -= strings.rune_count(short)
		if _, aerr := append(&records, entry.record); aerr != nil {return .Memory}
	}
	r.records = records[:]
	r.truncated = truncated
	return .Ok
}
