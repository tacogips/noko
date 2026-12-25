package workflowconvert

// Text and JSON reports. They carry no prompt text.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import cli "../workflowcli"

@(private)
MAX_SHOWN :: 256
// A path is cut only at the longest path the host accepts.
@(private)
MAX_SHOWN_PATH :: 4096

// A user value on one line: cut on a rune boundary, controls replaced.
@(private)
write_safe :: proc(out: ^strings.Builder, value: string, limit := MAX_SHOWN) {
	shown := value
	if len(shown) > limit {
		end := limit
		for end > 0 && !utf8.rune_start(shown[end]) {
			end -= 1
		}
		shown = shown[:end]
	}
	for i in 0 ..< len(shown) {
		c := shown[i]
		strings.write_byte(out, '?' if c < 0x20 || c == 0x7f else c)
	}
}

@(private)
shown_id :: proc(id: string) -> string {
	return id if id != "" else "(unknown)"
}

@(private)
write_lines :: proc(out: ^strings.Builder, label: string, findings: []Finding) {
	for finding in findings {
		strings.write_string(out, "  ")
		strings.write_string(out, label)
		strings.write_byte(out, ' ')
		strings.write_string(out, code_name(finding.code))
		strings.write_string(out, ": ")
		write_safe(out, finding.where_)
		if finding.field != "" {
			strings.write_string(out, ", ")
			write_safe(out, finding.field)
		}
		if finding.detail != "" {
			strings.write_string(out, ": ")
			write_safe(out, finding.detail)
		}
		strings.write_byte(out, '\n')
	}
}

// false when memory ran out. The string belongs to a.
format_text :: proc(sources: []Source, results: []Result, written: bool, a: mem.Allocator) -> (string, bool) {
	watched := Watched{backing = a}
	context.allocator = mem.Allocator{watched_proc, &watched}
	out := strings.builder_make(context.allocator)
	for result in results {
		switch {
		case len(result.refusals) > 0:
			strings.write_string(&out, "refused ")
			write_safe(&out, shown_id(result.id))
			strings.write_string(&out, " (")
			write_safe(&out, sources[result.source].name, MAX_SHOWN_PATH)
			strings.write_byte(&out, ')')
		case written:
			strings.write_string(&out, "converted ")
			write_safe(&out, shown_id(result.id))
			strings.write_string(&out, " -> ")
			write_safe(&out, result.file, MAX_SHOWN_PATH)
		case:
			strings.write_string(&out, "convertible ")
			write_safe(&out, shown_id(result.id))
		}
		strings.write_byte(&out, '\n')
		write_lines(&out, "note", result.notes[:])
		write_lines(&out, "refused", result.refusals[:])
	}
	if watched.failed {
		return "", false
	}
	// lifetime: the builder's buffer belongs to a.
	return strings.to_string(out), true
}

@(private)
write_findings :: proc(out: ^strings.Builder, findings: []Finding) {
	strings.write_byte(out, '[')
	for finding, i in findings {
		if i > 0 {
			strings.write_byte(out, ',')
		}
		strings.write_string(out, `{"code":`)
		cli.write_string(out, code_name(finding.code))
		strings.write_string(out, `,"detail":`)
		cli.write_string(out, finding.detail)
		strings.write_string(out, `,"field":`)
		cli.write_string(out, finding.field)
		strings.write_string(out, `,"where":`)
		cli.write_string(out, finding.where_)
		strings.write_byte(out, '}')
	}
	strings.write_byte(out, ']')
}

// One compact line. false when memory ran out. The string belongs to a.
format_json :: proc(sources: []Source, results: []Result, a: mem.Allocator) -> (string, bool) {
	watched := Watched{backing = a}
	context.allocator = mem.Allocator{watched_proc, &watched}
	out := strings.builder_make(context.allocator)
	strings.write_string(&out, `{"converted":[`)
	first := true
	for result in results {
		if len(result.refusals) > 0 {
			continue
		}
		if !first {
			strings.write_byte(&out, ',')
		}
		first = false
		strings.write_string(&out, `{"file":`)
		if result.file == "" {
			strings.write_string(&out, "null")
		} else {
			cli.write_string(&out, result.file)
		}
		strings.write_string(&out, `,"id":`)
		cli.write_string(&out, result.id)
		strings.write_string(&out, `,"notes":`)
		write_findings(&out, result.notes[:])
		strings.write_string(&out, `,"source":`)
		cli.write_string(&out, sources[result.source].name)
		strings.write_byte(&out, '}')
	}
	strings.write_string(&out, `],"refused":[`)
	first = true
	for result in results {
		if len(result.refusals) == 0 {
			continue
		}
		if !first {
			strings.write_byte(&out, ',')
		}
		first = false
		strings.write_string(&out, `{"id":`)
		cli.write_string(&out, result.id)
		strings.write_string(&out, `,"notes":`)
		write_findings(&out, result.notes[:])
		strings.write_string(&out, `,"reasons":`)
		write_findings(&out, result.refusals[:])
		strings.write_string(&out, `,"source":`)
		cli.write_string(&out, sources[result.source].name)
		strings.write_byte(&out, '}')
	}
	strings.write_string(&out, "]}\n")
	if watched.failed {
		return "", false
	}
	// lifetime: the builder's buffer belongs to a.
	return strings.to_string(out), true
}
