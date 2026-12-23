package modelcatalog

import "core:strings"
import pv "../providers"

// The historical execution backend wire name. Canonical driver IDs differ
// for three API backends only.
wire_backend :: proc "contextless" (d: pv.Driver) -> string {
	#partial switch d {
	case .OpenAI: return "open-ai"
	case .OpenRouter: return "open-router"
	case .TypeSafe: return "type-safe"
	}
	return pv.driver_id(d)
}

// Historical capitalization.
source_name :: proc "contextless" (s: Source) -> string {
	switch s {
	case .Default: return "Default"
	case .Manifest: return "Manifest"
	case .Reported: return "Reported"
	case .Custom: return "Custom"
	}
	return ""
}

@(private)
write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\b': strings.write_string(b, "\\b")
		case '\t': strings.write_string(b, "\\t")
		case '\n': strings.write_string(b, "\\n")
		case '\f': strings.write_string(b, "\\f")
		case '\r': strings.write_string(b, "\\r")
		case:
			if c < 0x20 {
				hex := "0123456789abcdef"
				strings.write_string(b, "\\u00")
				strings.write_byte(b, hex[c >> 4])
				strings.write_byte(b, hex[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
write_json_efforts :: proc(b: ^strings.Builder, e: ^Entry) {
	strings.write_byte(b, '[')
	for i in 0 ..< e.effort_count {
		if i > 0 {strings.write_byte(b, ',')}
		write_json_string(b, e.efforts[i])
	}
	strings.write_byte(b, ']')
}

@(private)
write_json_options :: proc(b: ^strings.Builder, e: ^Entry) {
	strings.write_byte(b, '{')
	for option, i in e.options {
		if i > 0 {strings.write_byte(b, ',')}
		write_json_string(b, option.name)
		strings.write_byte(b, ':')
		write_json_string(b, option.value)
	}
	strings.write_byte(b, '}')
}

@(private)
write_json_sources :: proc(b: ^strings.Builder, e: ^Entry) {
	strings.write_byte(b, '[')
	first := true
	for s in Source {
		if s not_in e.sources {continue}
		if !first {strings.write_byte(b, ',')}
		first = false
		write_json_string(b, source_name(s))
	}
	strings.write_byte(b, ']')
}

// One compact object in declaration order. This is the bare show form and the
// byte string that breaks ties inside one source.
entry_json :: proc(b: ^strings.Builder, e: ^Entry) {
	strings.write_string(b, `{"id":`)
	write_json_string(b, e.id)
	strings.write_string(b, `,"label":`)
	write_json_string(b, e.label)
	strings.write_string(b, `,"backend":`)
	write_json_string(b, wire_backend(e.backend))
	strings.write_string(b, `,"reasoning_efforts":`)
	write_json_efforts(b, e)
	strings.write_string(b, `,"options":`)
	write_json_options(b, e)
	strings.write_string(b, `,"sources":`)
	write_json_sources(b, e)
	strings.write_byte(b, '}')
}

// The list document. Object keys are sorted.
list_json :: proc(b: ^strings.Builder, entries: []Entry) {
	strings.write_string(b, `{"models":[`)
	for &e, i in entries {
		if i > 0 {strings.write_byte(b, ',')}
		strings.write_string(b, `{"backend":`)
		write_json_string(b, wire_backend(e.backend))
		strings.write_string(b, `,"id":`)
		write_json_string(b, e.id)
		strings.write_string(b, `,"label":`)
		write_json_string(b, e.label)
		strings.write_string(b, `,"options":`)
		write_json_options(b, &e)
		strings.write_string(b, `,"reasoning_efforts":`)
		write_json_efforts(b, &e)
		strings.write_string(b, `,"sources":`)
		write_json_sources(b, &e)
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}\n")
}

show_json :: proc(b: ^strings.Builder, e: ^Entry) {
	entry_json(b, e)
	strings.write_byte(b, '\n')
}

@(private)
write_line :: proc(b: ^strings.Builder, indent: string, name, value: string) {
	strings.write_string(b, indent)
	strings.write_string(b, name)
	strings.write_string(b, value)
	strings.write_byte(b, '\n')
}

// Sorted keys as `id: value` lines. Container headings are printed even when
// empty.
entry_text :: proc(b: ^strings.Builder, e: ^Entry) {
	write_line(b, "", "backend: ", wire_backend(e.backend))
	write_line(b, "", "id: ", e.id)
	write_line(b, "", "label: ", e.label)
	write_line(b, "", "options:", "")
	for option in e.options {
		strings.write_string(b, "  ")
		strings.write_string(b, option.name)
		write_line(b, "", ": ", option.value)
	}
	write_line(b, "", "reasoning_efforts:", "")
	for i in 0 ..< e.effort_count {write_line(b, "  ", e.efforts[i], "")}
	write_line(b, "", "sources:", "")
	for s in Source {
		if s in e.sources {write_line(b, "  ", source_name(s), "")}
	}
}

// A blank line follows each list object only. An empty list prints nothing.
list_text :: proc(b: ^strings.Builder, entries: []Entry) {
	for &e in entries {
		entry_text(b, &e)
		strings.write_byte(b, '\n')
	}
}
