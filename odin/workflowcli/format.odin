// Deterministic output. Every result is allocated with the given allocator and
// released with release_output. Object keys are written in byte order.
package workflowcli

import "core:mem"
import "core:strings"

// One listed or shown workflow. digest is lowercase hex.
Item :: struct {
	meta:   Record_Meta,
	digest: string,
}

release_output :: proc(output: string, a: mem.Allocator) {
	delete(output, a)
}

@(private)
scope_name :: proc "contextless" (scope: Package_Scope) -> string {
	switch scope {
	case .User:
		return "user"
	case .Project:
		return "project"
	case .None:
	}
	return ""
}

@(private)
kind_name :: proc "contextless" (kind: Source_Kind) -> string {
	return "user" if kind == .User else "package"
}

@(private)
write_optional :: proc(out: ^strings.Builder, value: string) {
	if value == "" {
		strings.write_string(out, "null")
		return
	}
	write_string(out, value)
}

@(private)
write_bool :: proc(out: ^strings.Builder, value: bool) {
	strings.write_string(out, "true" if value else "false")
}

@(private)
write_item :: proc(out: ^strings.Builder, item: Item) {
	m := item.meta
	scope := scope_name(m.source_scope)
	strings.write_string(out, `{"active":`)
	write_bool(out, m.active)
	strings.write_string(out, `,"digest":`)
	write_string(out, item.digest)
	strings.write_string(out, `,"id":`)
	write_string(out, m.id)
	strings.write_string(out, `,"name":`)
	write_string(out, m.id)
	strings.write_string(out, `,"package":`)
	write_optional(out, m.source_package)
	strings.write_string(out, `,"revision":`)
	strings.write_i64(out, m.revision)
	strings.write_string(out, `,"scope":`)
	write_string(out, scope if scope != "" else "user")
	strings.write_string(out, `,"source":`)
	write_string(out, kind_name(m.source_kind))
	strings.write_string(out, `,"sourceKind":`)
	write_string(out, kind_name(m.source_kind))
	strings.write_string(out, `,"sourcePackage":`)
	write_optional(out, m.source_package)
	strings.write_string(out, `,"sourceScope":`)
	write_optional(out, scope)
	strings.write_string(out, `,"sourceStoreRoot":`)
	write_optional(out, m.source_store_root)
	// The catalog stores no update time and none is invented.
	strings.write_string(out, `,"updatedAt":null}`)
}

// Items are already filtered and in catalog order.
format_list :: proc(items: []Item, output: Output, a: mem.Allocator) -> string {
	text, _ := format_list_checked(items, output, a)
	return text
}

format_list_checked :: proc(items: []Item, output: Output, a: mem.Allocator) -> (string, bool) {
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	defer strings.builder_destroy(&out)
	switch output {
	case .Text:
		for item in items {
			strings.write_string(&out, item.meta.id)
			strings.write_byte(&out, '\n')
		}
	case .Table:
		strings.write_string(&out, "NAME\tID\tSOURCE\tSCOPE\tACTIVE\n")
		for item in items {
			scope := scope_name(item.meta.source_scope)
			strings.write_string(&out, item.meta.id)
			strings.write_byte(&out, '\t')
			strings.write_string(&out, item.meta.id)
			strings.write_byte(&out, '\t')
			strings.write_string(&out, kind_name(item.meta.source_kind))
			strings.write_byte(&out, '\t')
			strings.write_string(&out, scope if scope != "" else "user")
			strings.write_byte(&out, '\t')
			write_bool(&out, item.meta.active)
			strings.write_byte(&out, '\n')
		}
	case .Json:
		strings.write_string(&out, `{"workflows":[`)
		for item, i in items {
			if i > 0 {
				strings.write_byte(&out, ',')
			}
			write_item(&out, item)
		}
		strings.write_string(&out, "]}\n")
	case .Jsonl:
		for item in items {
			write_item(&out, item)
			strings.write_byte(&out, '\n')
		}
	}
	if latch.failed {return "", false}
	text, err := strings.clone(strings.to_string(out), a)
	return text, err == nil
}

// scratch should be an arena. ok is false for a source that is not JSON and when
// a refused allocation left the text short.
format_show :: proc(item: Item, source: string, output: Output, compact: bool, scratch, a: mem.Allocator) -> (result: string, ok: bool) {
	definition := read_document(source, scratch) or_return
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	if output != .Json {
		write_value(&out, definition, !compact, 0)
		strings.write_byte(&out, '\n')
		return latched_text(strings.to_string(out), latch.failed)
	}
	m := item.meta
	strings.write_string(&out, `{"active":`)
	write_bool(&out, m.active)
	strings.write_string(&out, `,"definition":`)
	write_value(&out, definition, false, 0)
	strings.write_string(&out, `,"digest":`)
	write_string(&out, item.digest)
	strings.write_string(&out, `,"id":`)
	write_string(&out, m.id)
	// This compatibility projection carries only the root document.
	strings.write_string(&out, `,"payloads":{},"revision":`)
	strings.write_i64(&out, m.revision)
	strings.write_string(&out, `,"sourceKind":`)
	write_string(&out, kind_name(m.source_kind))
	strings.write_string(&out, `,"sourcePackage":`)
	write_optional(&out, m.source_package)
	strings.write_string(&out, `,"sourceScope":`)
	write_optional(&out, scope_name(m.source_scope))
	strings.write_string(&out, `,"sourceStoreRoot":`)
	write_optional(&out, m.source_store_root)
	strings.write_string(&out, `,"updatedAt":null}`)
	strings.write_byte(&out, '\n')
	return latched_text(strings.to_string(out), latch.failed)
}

format_updated :: proc(item: Item, output: Output, a: mem.Allocator) -> string {
	text, _ := format_updated_checked(item, output, a)
	return text
}

// The caller owns the successful result and releases it with release_output.
format_updated_checked :: proc(item: Item, output: Output, a: mem.Allocator) -> (string, bool) {
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	defer strings.builder_destroy(&out)
	if output == .Json {
		strings.write_string(&out, `{"active":`)
		write_bool(&out, item.meta.active)
		strings.write_string(&out, `,"digest":`)
		write_string(&out, item.digest)
		strings.write_string(&out, `,"id":`)
		write_string(&out, item.meta.id)
		strings.write_string(&out, `,"revision":`)
		strings.write_i64(&out, item.meta.revision)
		strings.write_string(&out, `,"workflow_id":`)
		write_string(&out, item.meta.id)
		strings.write_byte(&out, '}')
	} else {
		strings.write_string(&out, item.meta.id)
	}
	strings.write_byte(&out, '\n')
	if latch.failed {return "", false}
	text, err := strings.clone(strings.to_string(out), a)
	if err != nil {return "", false}
	return text, true
}

format_deleted :: proc(id: string, output: Output, a: mem.Allocator) -> string {
	text, _ := format_deleted_checked(id, output, a)
	return text
}

// The caller owns the successful result and releases it with release_output.
format_deleted_checked :: proc(id: string, output: Output, a: mem.Allocator) -> (string, bool) {
	latch := Latch{parent = a}
	out := strings.builder_make(latch_allocator(&latch))
	defer strings.builder_destroy(&out)
	if output == .Json {
		strings.write_string(&out, `{"deleted":true,"id":`)
		write_string(&out, id)
		strings.write_string(&out, `,"workflow_id":`)
		write_string(&out, id)
		strings.write_byte(&out, '}')
	} else {
		strings.write_string(&out, id)
	}
	strings.write_byte(&out, '\n')
	if latch.failed {return "", false}
	text, err := strings.clone(strings.to_string(out), a)
	if err != nil {return "", false}
	return text, true
}
