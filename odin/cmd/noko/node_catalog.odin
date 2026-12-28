// `noko node list|search`: argv, formatting and checked writes.
package main

import flowrun "../../flowrun"
import nc "../../nodecatalog"
import nl "../../nodecatalog/local"
import pdfcli "../../pdfcli"
import pkgcli "../../pkgcli"
import reg "../../pkgregistry"
import policy "../../cachepolicy"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

NODE_USAGE :: "noko node: usage: noko node list|search [query] [--scope auto|user|project] [--registry ID] [--refresh] [--output text|table|json]\n"

Node_Output :: enum u8 {Text, Table, Json}

Node_Args :: struct {
	request: nc.Request,
	output:  Node_Output,
	authorize_registry: bool,
}

// At most one query and each option once, in separate or attached form.
node_parse :: proc(action: nc.Action, tail: []string) -> (parsed: Node_Args, ok: bool) {
	parsed.request.action = action
	seen: bit_set[enum {Query, Scope, Registry, Refresh, Authorize, Output}]
	for i := 0; i < len(tail); i += 1 {
		arg := tail[i]
		if len(arg) < 2 || arg[0] != '-' {
			if .Query in seen {
				return parsed, false
			}
			seen += {.Query}
			parsed.request.query = arg
			continue
		}
		if arg == "--authorize-registry" {
			if .Authorize in seen {return parsed, false}
			seen += {.Authorize}
			parsed.authorize_registry = true
			continue
		}
		if arg == "--refresh" {
			if .Refresh in seen {
				return parsed, false
			}
			seen += {.Refresh}
			parsed.request.refresh = true
			continue
		}
		name, value := arg, ""
		if equals := strings.index_byte(arg, '='); equals >= 0 {
			name, value = arg[:equals], arg[equals + 1:]
		} else {
			if i + 1 >= len(tail) || strings.has_prefix(tail[i + 1], "-") {
				return parsed, false
			}
			i += 1
			value = tail[i]
		}
		if value == "" {
			return parsed, false
		}
		switch name {
		case "--scope":
			if .Scope in seen {
				return parsed, false
			}
			seen += {.Scope}
			switch value {
			case "auto":    parsed.request.scope = .Auto
			case "user":    parsed.request.scope = .User
			case "project": parsed.request.scope = .Project
			case:           return parsed, false
			}
		case "--registry":
			if .Registry in seen {
				return parsed, false
			}
			seen += {.Registry}
			parsed.request.registry = value
			parsed.request.has_registry = true
		case "--output":
			if .Output in seen {
				return parsed, false
			}
			seen += {.Output}
			switch value {
			case "text":  parsed.output = .Text
			case "table": parsed.output = .Table
			case "json":  parsed.output = .Json
			case:         return parsed, false
			}
		case:
			return parsed, false
		}
	}
	return parsed, true
}

// Writes the whole report into b. Row and ID bounds keep it under 4 MiB. The
// writes drop a failed growth, so only b's allocator knows whether it is whole.
node_render :: proc(b: ^strings.Builder, rows: []nc.Row, output: Node_Output) {
	switch output {
	case .Text:
		for row in rows {
			strings.write_string(b, row.id)
			strings.write_byte(b, '\n')
		}
	case .Table:
		node_table_row(b, "ACTION ID", "TYPE")
		for row in rows {
			node_table_row(b, row.id, "action")
		}
	case .Json:
		strings.write_string(b, `{"nodes":[`)
		for row, i in rows {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			// Valid IDs hold no control characters.
			strings.write_byte(b, '"')
			for j in 0 ..< len(row.id) {
				if row.id[j] == '"' || row.id[j] == '\\' {
					strings.write_byte(b, '\\')
				}
				strings.write_byte(b, row.id[j])
			}
			strings.write_byte(b, '"')
		}
		strings.write_string(b, "]}\n")
	}
}

node_table_row :: proc(b: ^strings.Builder, id, kind: string) {
	strings.write_string(b, id)
	for _ in utf8.rune_count_in_string(id) ..< 40 {
		strings.write_byte(b, ' ')
	}
	strings.write_byte(b, ' ')
	strings.write_string(b, kind)
	strings.write_byte(b, '\n')
}

// Stable messages without paths or file content.
node_message :: proc(err: nc.Error) -> string {
	switch err {
	case .None:                    return "noko node: internal state\n"
	case .Out_Of_Memory:           return "noko node: out of memory\n"
	case .Limit:                   return "noko node: a source exceeds a size limit\n"
	case .Invalid_Id:              return "noko node: a source declares an invalid ID\n"
	case .Home_Unavailable:        return "noko node: HOME must be an absolute path\n"
	case .Unsafe_Path:             return "noko node: a source path is a link or special file\n"
	case .Io:                      return "noko node: reading a source failed\n"
	case .Invalid_Workflow:        return "noko node: invalid local workflow declaration\n"
	case .Invalid_Store:           return "noko node: the installed plugin store is unsafe or invalid\n"
	case .Invalid_Record:          return "noko node: invalid installed plugin record\n"
	case .Refresh_Unsupported:     return "noko node: registry refresh is not supported offline\n"
	case .Invalid_Registry_Config: return "noko node: invalid package registry configuration\n"
	case .Unknown_Registry:        return "noko node: package registry not found\n"
	case .Registry_Unavailable:    return "noko node: package registry has no readable local source\n"
	case .Invalid_Package:         return "noko node: invalid package in an unpacked registry\n"
	case .Invalid_Registry_Index:  return "noko node: invalid package registry index\n"
	}
	return "noko node: failed\n"
}

// Where a report is built and where it goes. The zero value is the context
// allocator and stdout; the tests fault the one and record the other.
Node_IO :: struct {
	builder: mem.Allocator, // lifetime: the caller's, for the whole call
	sink:    proc(stream: pdfcli.Stream, data: string) -> bool,
}

// Renders into one buffer and sends it once, or nothing of a report that could
// not be built. An empty report is a success that sends nothing.
node_emit :: proc(rows: []nc.Row, output: Node_Output, io: Node_IO) -> int {
	// The latch outlives the builder, which allocates through it.
	latch := policy.Latch{backing = io.builder if io.builder.procedure != nil else context.allocator}
	b := strings.builder_make(policy.latch_allocator(&latch))
	defer strings.builder_destroy(&b)
	node_render(&b, rows, output)
	if latch.failed {
		_ = pdfcli.write_all(.Err, node_message(.Out_Of_Memory))
		return 1
	}
	report := strings.to_string(b)
	sink := io.sink if io.sink != nil else pdfcli.write_all
	if len(report) > 0 && !sink(.Out, report) {
		return node_write_failed()
	}
	return 0
}

node_write_failed :: proc() -> int {
	_ = pdfcli.write_all(.Err, "noko node: writing the result failed\n")
	return 1
}

node_catalog_main :: proc(action: string, tail: []string) -> int {
	flowrun.native_ignore_sigpipe()
	// Help wins over every other argument.
	for arg in tail {
		if arg == "-h" || arg == "--help" {
			help := strings.concatenate({"Usage: noko node ", action, " [arguments]\nOptions: --scope --registry --refresh --output\n"})
			defer delete(help)
			return pdfcli.write_all(.Out, help) ? 0 : node_write_failed()
		}
	}
	cwd_buf: [4096]u8
	roots: nl.Roots
	if cwd := posix.getcwd(raw_data(cwd_buf[:]), len(cwd_buf)); cwd != nil {
		roots.cwd = string(cwd)
	}
	roots.home = string(posix.getenv("HOME"))
	watch := registry_watch(tail)
	defer registry_unwatch(watch)
	return node_catalog_at(action, tail, roots, service = registry_service(&registry_interrupt))
}

// Everything after help: parse, load below `roots`, report.
node_catalog_at :: proc(action: string, tail: []string, roots: nl.Roots, io := Node_IO{}, service := reg.Service{}) -> int {
	parsed, ok := node_parse(action == "list" ? nc.Action.List : nc.Action.Search, tail)
	if !ok || (parsed.authorize_registry && (!parsed.request.refresh || !parsed.request.has_registry)) {
		_ = pdfcli.write_all(.Err, NODE_USAGE)
		return 2
	}
	collector: nc.Collector
	defer nc.destroy(&collector)
	transaction: pkgcli.Refresh
	binding: nl.Cache_Binding
	defer pkgcli.refresh_close(&transaction)
	if parsed.authorize_registry {
		local := parsed.request
		local.refresh = false
		if !nc.begin(&collector, local) {
			_ = pdfcli.write_all(.Err, node_message(collector.error))
			return 1
		}
		nc.destroy(&collector)
		if err := nl.preflight_registry(roots, local.registry); err != .None {
			_ = pdfcli.write_all(.Err, node_message(err))
			return 1
		}
		if problem := pkgcli.refresh_begin(&transaction, {roots.cwd}, roots.home, local.registry,
		                                  service, nl.MAX_FILE_BYTES, node_index_preflight); problem != "" {
			_ = pdfcli.write_all(.Err, strings.concatenate({"noko node: ", problem, "\n"}, context.temp_allocator))
			return 1
		}
		parsed.request = local
		binding = {&transaction, node_cache_directory, node_index_binding}
	}
	if !nl.load(&collector, parsed.request, roots, cache = binding) {
		_ = pdfcli.write_all(.Err, node_message(collector.error))
		return 1
	}
	if parsed.authorize_registry && !pkgcli.refresh_current(&transaction) {
		_ = pdfcli.write_all(.Err, "noko node: registry evidence changed while reading\n")
		return 1
	}
	return node_emit(collector.rows[:], parsed.output, io)
}

node_index_preflight :: proc(id: string, bytes: []byte) -> string {
	return "" if nl.preflight_index(id, bytes) == .None else "invalid node registry index"
}

node_cache_directory :: proc(ctx: rawptr, directory: posix.stat_t) -> bool {
	return pkgcli.refresh_directory_matches((^pkgcli.Refresh)(ctx), u64(u32(directory.st_dev)), u64(directory.st_ino))
}

node_index_binding :: proc(ctx: rawptr, directory, file: posix.stat_t, bytes: string) -> bool {
	return pkgcli.refresh_matches((^pkgcli.Refresh)(ctx), u64(u32(directory.st_dev)), u64(directory.st_ino),
	                              u64(u32(file.st_dev)), u64(file.st_ino), bytes)
}
