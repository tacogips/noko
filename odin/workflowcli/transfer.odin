// The batch rule and the output of the direct import and export commands. Pure.
// See docs/migration/noko-operator-gaps.md.
package workflowcli

import "core:mem"
import "core:strings"

// Facts of one entry, read under the writer lock.
Import_Facts :: struct {
	repeated, present, live, user_owned, claimed: bool,
}

// The zero value refuses.
Import_Outcome :: enum u8 {
	Repeated,
	Ownership,
	Deleted,
	Exists,
	Create,
	Overwrite,
}

import_outcome :: proc "contextless" (f: Import_Facts, overwrite: bool) -> Import_Outcome {
	if f.repeated {
		return .Repeated
	}
	if !f.present {
		return .Create
	}
	if !f.user_owned || f.claimed {
		return .Ownership
	}
	if !f.live {
		return .Deleted
	}
	if !overwrite {
		return .Exists
	}
	return .Overwrite
}

import_publishes :: proc "contextless" (o: Import_Outcome) -> bool {
	return o == .Create || o == .Overwrite
}

// The first refusal, or admitted. A repeated ID anywhere is reported before any
// other refusal, as in Rust. An empty batch is not admitted and has at = -1.
import_plan :: proc "contextless" (facts: []Import_Facts, overwrite: bool) -> (outcome: Import_Outcome, at: int, admitted: bool) {
	if len(facts) == 0 {
		return .Repeated, -1, false
	}
	for f, i in facts {
		if import_outcome(f, overwrite) == .Repeated {
			return .Repeated, i, false
		}
	}
	for f, i in facts {
		o := import_outcome(f, overwrite)
		if !import_publishes(o) {
			return o, i, false
		}
	}
	return import_outcome(facts[len(facts) - 1], overwrite), len(facts) - 1, true
}

Import_Name :: enum u8 {
	Ignored,
	Json,
	Unsupported,
}

// ".json" alone has no extension.
import_name :: proc "contextless" (name: string) -> Import_Name {
	dot := -1
	for i := len(name) - 1; i > 0; i -= 1 {
		if name[i] == '.' {
			dot = i
			break
		}
	}
	if dot < 0 {
		return .Ignored
	}
	extension := name[dot + 1:]
	if equal_fold_ascii(extension, "json") {
		return .Json
	}
	if equal_fold_ascii(extension, "yaml") || equal_fold_ascii(extension, "yml") || equal_fold_ascii(extension, "toml") {
		return .Unsupported
	}
	return .Ignored
}

@(private)
equal_fold_ascii :: proc "contextless" (text, lower: string) -> bool {
	if len(text) != len(lower) {
		return false
	}
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if c != lower[i] {
			return false
		}
	}
	return true
}

Imported :: struct {
	id, digest: string,
	revision:   i64,
}

format_imported :: proc(items: []Imported, output: Output, a: mem.Allocator) -> (result: string, ok: bool) #optional_ok {
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	write_imported(&out, items, output)
	return latched_text(strings.to_string(out), latch.failed)
}

@(private)
write_imported :: proc(out: ^strings.Builder, items: []Imported, output: Output) {
	if output != .Json {
		for item in items {
			strings.write_string(out, item.id)
			strings.write_byte(out, '\n')
		}
		return
	}
	strings.write_string(out, `{"count":`)
	strings.write_int(out, len(items))
	strings.write_string(out, `,"imported":[`)
	for item, i in items {
		if i > 0 {
			strings.write_byte(out, ',')
		}
		strings.write_string(out, `{"digest":`)
		write_string(out, item.digest)
		strings.write_string(out, `,"id":`)
		write_string(out, item.id)
		strings.write_string(out, `,"revision":`)
		strings.write_i64(out, item.revision)
		strings.write_byte(out, '}')
	}
	strings.write_string(out, "]}\n")
}

// The reply after an export wrote path, a file or a bundle directory.
format_exported_path :: proc(id, path: string, directory: bool, output: Output, a: mem.Allocator) -> (result: string, ok: bool) #optional_ok {
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	if output != .Json {
		strings.write_string(&out, path)
		strings.write_byte(&out, '\n')
		return latched_text(strings.to_string(out), latch.failed)
	}
	if directory {
		strings.write_string(&out, `{"dir":`)
		write_string(&out, path)
		strings.write_string(&out, `,"files":["workflow.json"],"id":`)
	} else {
		strings.write_string(&out, `{"file":`)
		write_string(&out, path)
		strings.write_string(&out, `,"id":`)
	}
	write_string(&out, id)
	strings.write_string(&out, "}\n")
	return latched_text(strings.to_string(out), latch.failed)
}

// The definition exactly as show prints it, without the final newline. scratch
// should be an arena. ok is false for a source that is not JSON and when a refused
// allocation left the text short.
render_definition :: proc(source: string, compact: bool, scratch, a: mem.Allocator) -> (text: string, ok: bool) {
	definition := read_document(source, scratch) or_return
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	write_value(&out, definition, !compact, 0)
	return latched_text(strings.to_string(out), latch.failed)
}

// The reply of an export to stdout.
format_exported :: proc(id, source: string, output: Output, compact: bool, scratch, a: mem.Allocator) -> (result: string, ok: bool) {
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	if output != .Json {
		text := render_definition(source, compact, scratch, scratch) or_return
		strings.write_string(&out, text)
		strings.write_byte(&out, '\n')
		return latched_text(strings.to_string(out), latch.failed)
	}
	text := render_definition(source, true, scratch, scratch) or_return
	strings.write_string(&out, `{"definition":`)
	strings.write_string(&out, text)
	strings.write_string(&out, `,"id":`)
	write_string(&out, id)
	strings.write_string(&out, "}\n")
	return latched_text(strings.to_string(out), latch.failed)
}
