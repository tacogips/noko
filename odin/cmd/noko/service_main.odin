package main

import catalog "../../connectors/catalog"
import pdfcli "../../pdfcli"
import sapi "../../serviceapi"
import sm "../../servicemanifest"
import "core:strings"

// `noko service discover` lists the shipped connector declarations and their
// availability. It reads nothing from disk, executes nothing and writes nothing.
// Exit 2 is usage, exit 1 is refusal. Argument errors precede any catalog work.
service_main :: proc(args: []string) -> int {
	if len(args) > 0 && args[0] == "serve" {return service_serve_main(args[1:])}
	if len(args) == 0 || args[0] != "discover" {return service_usage()}
	profile := ""
	id := ""
	exec_only := false
	requested: sm.Scopes
	has_requested := false
	seen_profile, seen_id, seen_root := false, false, false
	root := ""
	i := 1
	for i < len(args) {
		switch args[i] {
		case "--executable-only":
			if exec_only {return service_usage()}
			exec_only = true
			i += 1
		case "--profile", "--id", "--scope", "--root":
			if i + 1 >= len(args) {return service_usage()}
			value := args[i + 1]
			if len(value) == 0 || strings.has_prefix(value, "--") {return service_usage()}
			switch args[i] {
			case "--profile":
				if seen_profile {return service_usage()}
				seen_profile = true
				profile = value
			case "--root":
				if seen_root || !service_root_clean_ok(value) {return service_usage()}
				seen_root = true
				root = value
			case "--id":
				if seen_id {return service_usage()}
				seen_id = true
				id = value
			case "--scope":
				s, ok := sm.parse_scope(value)
				if !ok || s in requested {return service_usage()}
				requested += {s}
				has_requested = true
			}
			i += 2
		case:
			return service_usage()
		}
	}
	ceiling, ok := sm.profile_ceiling(profile)
	if !ok {return service_usage()}

	if seen_root {
		return service_discover_root(root, profile, ceiling, id, exec_only, requested, has_requested)
	}

	platform: catalog.Platform = .Darwin when ODIN_OS == .Darwin else (.Windows when ODIN_OS == .Windows else .Linux)
	cat, err := sm.compile(sm.Input{platform = platform})
	if err != .None {return service_refuse("compile")}
	defer sm.close(&cat)
	rows, derr := sm.discover(&cat, ceiling, sm.Request{requested = requested, has_requested = has_requested, id = id, executable_only = exec_only})
	if derr != .None {return service_refuse(service_error_name(derr))}
	defer delete(rows)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	render_discovery(&b, &cat, rows, profile, ceiling, requested if has_requested else ceiling)
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}

service_usage :: proc() -> int {
	_ = pdfcli.write_all(.Err, "usage: noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]\n")
	_ = pdfcli.write_all(.Err, SERVICE_SERVE_USAGE)
	return 2
}

service_refuse :: proc(code: string) -> int {
	_ = pdfcli.write_all(.Err, "noko: refused: ")
	_ = pdfcli.write_all(.Err, code)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

// An absolute root with no empty, `.` or `..` component and no trailing slash. Checked
// before any file is touched.
service_root_clean_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > SERVICE_ROOT_MAX || path[0] != '/' {return false}
	if path[len(path) - 1] == '/' {return false}
	for b in transmute([]u8)path {
		if b == 0 {return false}
	}
	rest := path[1:]
	for len(rest) > 0 {
		end := strings.index_byte(rest, '/')
		part := rest if end < 0 else rest[:end]
		if part == "" || part == "." || part == ".." {return false}
		if end < 0 {break}
		rest = rest[end + 1:]
	}
	return true
}

// Discovery over the private root through the shared loader and the serviceapi plain
// JSON renderer.
@(private = "file")
service_discover_root :: proc(root, profile: string, ceiling: sm.Scopes, id: string, exec_only: bool, requested: sm.Scopes, has_requested: bool) -> int {
	svc: sm.Service
	if code := service_serve_load(root, &svc); code != "" {return service_refuse(code)}
	defer sm.close_service(&svc)
	rows, derr := sm.discover(&svc.catalog, ceiling, sm.Request{requested = requested, has_requested = has_requested, id = id, executable_only = exec_only})
	if derr != .None {return service_refuse(service_error_name(derr))}
	defer delete(rows)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	sapi.render_discover_json(&b, &svc.catalog, rows, profile, requested if has_requested else ceiling)
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}

service_error_name :: proc(e: sm.Error) -> string {
	#partial switch e {
	case .Denied: return "denied"
	case .Not_Granted: return "scope_not_granted"
	case .Unknown_Id: return "unknown_id"
	}
	return "internal"
}

@(private = "file")
write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for ch in transmute([]u8)s {
		switch ch {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case:
			if ch < 0x20 {
				hex := "0123456789abcdef"
				strings.write_string(b, `\u00`)
				strings.write_byte(b, hex[ch >> 4])
				strings.write_byte(b, hex[ch & 15])
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
write_hex :: proc(b: ^strings.Builder, d: sm.Digest) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for x in d {
		strings.write_byte(b, hex[x >> 4])
		strings.write_byte(b, hex[x & 15])
	}
	strings.write_byte(b, '"')
}

@(private = "file")
write_scopes :: proc(b: ^strings.Builder, s: sm.Scopes) {
	strings.write_byte(b, '[')
	first := true
	for sc in sm.Scope {
		if sc not_in s {continue}
		if !first {strings.write_byte(b, ',')}
		first = false
		write_json_string(b, sm.scope_name(sc))
	}
	strings.write_byte(b, ']')
}

@(private = "file")
write_u64 :: proc(b: ^strings.Builder, v: u64) {
	buf: [20]u8
	n := len(buf)
	x := v
	if x == 0 {
		n -= 1
		buf[n] = '0'
	}
	for x > 0 {
		n -= 1
		buf[n] = u8('0' + x % 10)
		x /= 10
	}
	strings.write_string(b, string(buf[n:]))
}

// Stable JSON in ID order. Argument values and paths never appear.
render_discovery :: proc(b: ^strings.Builder, c: ^sm.Catalog, rows: []int, profile: string, ceiling, effective: sm.Scopes) {
	strings.write_string(b, `{"revision":`)
	write_hex(b, c.revision)
	strings.write_string(b, `,"profile":`)
	write_json_string(b, profile)
	strings.write_string(b, `,"scopes":`)
	write_scopes(b, effective)
	strings.write_string(b, `,"rows":[`)
	for ri, n in rows {
		r := c.rows[ri]
		if n > 0 {strings.write_byte(b, ',')}
		strings.write_string(b, `{"id":`)
		write_json_string(b, r.id)
		strings.write_string(b, `,"version":`)
		write_u64(b, u64(r.version))
		strings.write_string(b, `,"kind":`)
		write_json_string(b, r.kind)
		strings.write_string(b, `,"origin":`)
		write_json_string(b, r.origin == .Builtin ? "builtin" : "external")
		strings.write_string(b, `,"originDigest":`)
		write_hex(b, r.origin_digest)
		strings.write_string(b, `,"digest":`)
		write_hex(b, r.digest)
		strings.write_string(b, `,"requiredScopes":`)
		write_scopes(b, r.required)
		strings.write_string(b, `,"input":`)
		write_json_string(b, r.input)
		strings.write_string(b, `,"output":`)
		write_json_string(b, r.output)
		strings.write_string(b, `,"availability":`)
		write_json_string(b, r.availability == .Executable ? "executable" : "declared")
		strings.write_string(b, `,"reason":`)
		write_json_string(b, sm.availability_reason(r.availability))
		strings.write_string(b, `,"arguments":[`)
		for a, k in r.args {
			if k > 0 {strings.write_byte(b, ',')}
			strings.write_string(b, `{"name":`)
			write_json_string(b, a.name)
			strings.write_string(b, `,"type":`)
			write_json_string(b, a.kind == .Flag ? "flag" : (a.kind == .Text ? "text" : "number"))
			strings.write_string(b, `,"required":`)
			strings.write_string(b, a.required ? "true" : "false")
			strings.write_string(b, `,"repeatable":`)
			strings.write_string(b, a.repeatable ? "true" : "false")
			if a.kind == .Number || a.max > 0 {
				strings.write_string(b, `,"min":`)
				write_u64(b, a.min)
				strings.write_string(b, `,"max":`)
				write_u64(b, a.max)
			}
			if len(a.choices) > 0 {
				strings.write_string(b, `,"choices":[`)
				for ch, m in a.choices {
					if m > 0 {strings.write_byte(b, ',')}
					write_json_string(b, ch)
				}
				strings.write_byte(b, ']')
			}
			strings.write_byte(b, '}')
		}
		strings.write_string(b, `]}`)
	}
	strings.write_string(b, "]}\n")
}
