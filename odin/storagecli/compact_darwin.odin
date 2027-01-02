#+build darwin
package storagecli

// Host execution of `noko storage compact`: environment, rendering and exit
// mapping. The report is buffered and written only after complete success.
// Exit 0 is success, 1 is any failure and 2 is a usage error.
// See docs/migration/noko-storage-compaction.md.

import "core:encoding/json"
import "core:strings"
import "core:sys/posix"
import sc "../storagecompact"
import local "../storagecompact/local"

@(private = "file")
Plan_Row :: struct {
	path:              string,
	bytes:             u64,
	reclaimable_bytes: u64,
	page_count:        u64,
	freelist_count:    u64,
}

@(private = "file")
Applied_Row :: struct {
	path:         string,
	bytes_before: u64,
	bytes_after:  u64,
}

@(private = "file")
Plan_Report :: struct {
	applied: bool,
	stores:  []Plan_Row,
}

@(private = "file")
Applied_Report :: struct {
	applied: bool,
	stores:  []Applied_Row,
}

// The returned bytes belong to the caller.
@(private = "file")
render_json :: proc(o: ^local.Outcome, applied: bool, allocator := context.allocator) -> (data: []u8, ok: bool) {
	err: json.Marshal_Error
	if applied {
		rows, rows_err := make([]Applied_Row, len(o.rows), allocator)
		if rows_err != nil {return}
		defer delete(rows, allocator)
		for row, i in o.rows {rows[i] = {row.path, row.estimate.bytes, row.bytes_after}}
		data, err = json.marshal(Applied_Report{true, rows}, allocator = allocator)
	} else {
		rows, rows_err := make([]Plan_Row, len(o.rows), allocator)
		if rows_err != nil {return}
		defer delete(rows, allocator)
		for row, i in o.rows {
			e := row.estimate
			rows[i] = {row.path, e.bytes, e.reclaimable_bytes, e.page_count, e.freelist_count}
		}
		data, err = json.marshal(Plan_Report{false, rows}, allocator = allocator)
	}
	return data, err == nil
}

@(private = "file")
render_text :: proc(b: ^strings.Builder, o: ^local.Outcome, applied: bool) {
	strings.write_string(b, "Compaction applied\n" if applied else "Compaction plan\n")
	for row in o.rows {
		strings.write_string(b, row.path)
		strings.write_string(b, ": ")
		strings.write_u64(b, row.estimate.bytes)
		if applied {
			strings.write_string(b, " -> ")
			strings.write_u64(b, row.bytes_after)
			strings.write_string(b, " bytes\n")
		} else {
			strings.write_string(b, " bytes, ")
			strings.write_u64(b, row.estimate.reclaimable_bytes)
			strings.write_string(b, " reclaimable\n")
		}
	}
}

// Stage, cause, row and completed count. No path or database content. An
// issued but unconfirmed row has unknown effects and nothing is rolled back.
@(private = "file")
compact_failure :: proc(s: Streams, o: ^local.Outcome, stage: string, why: sc.Refusal) -> int {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "noko: error: storage compact: ")
	strings.write_string(&b, stage)
	strings.write_string(&b, ": ")
	strings.write_string(&b, sc.refusal_name(why))
	strings.write_string(&b, ", row ")
	strings.write_int(&b, o.row)
	strings.write_string(&b, ", completed ")
	strings.write_int(&b, o.run.completed)
	if o.run.issued > o.run.completed {
		strings.write_string(&b, ", effects of this row are uncertain")
	}
	strings.write_string(&b, "\n")
	_ = write_text(s.err_fd, strings.to_string(b))
	return 1
}

@(private = "file")
environment :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return string(value) if value != nil else ""
}

run_compact :: proc(args: []string, s: Streams, allocator := context.allocator) -> int {
	a, usage := parse_compact(args)
	#partial switch usage {
	case .Bad:
		_ = write_text(s.err_fd, COMPACT_USAGE_ERROR)
		return 2
	case .Help_Verb:
		return help_out(s, COMPACT_HELP, "")
	}
	context.allocator = allocator
	if !ignore_broken_pipe() {
		_ = write_text(s.err_fd, WRITE_ERROR)
		return 1
	}
	cwd_buffer: [4096]u8
	cwd := posix.getcwd(raw_data(cwd_buffer[:]), len(cwd_buffer))
	request := local.Request{
		home            = environment("HOME"),
		cwd             = string(cwd) if cwd != nil else "",
		xdg_config_home = environment("XDG_CONFIG_HOME"),
		memory_root     = a.memory_root,
		kv_root         = a.kv_root,
		cache_root      = a.cache_root,
		apply           = a.apply,
		allow_live      = a.allow_live,
		line_safe       = a.output == .Text,
	}
	o := local.run(request, allocator)
	defer local.outcome_destroy(&o)
	if o.run.refusal != .None {
		return compact_failure(s, &o, local.stage_name(o.stage), o.run.refusal)
	}

	written := false
	switch a.output {
	case .Json:
		data, ok := render_json(&o, a.apply, allocator)
		defer delete(data, allocator)
		written = ok && write_all(s.out_fd, data) && write_text(s.out_fd, "\n")
	case .Text:
		b := strings.builder_make(allocator)
		defer strings.builder_destroy(&b)
		render_text(&b, &o, a.apply)
		written = write_text(s.out_fd, strings.to_string(b))
	}
	if !written {return compact_failure(s, &o, "report", .Output)}
	return 0
}
