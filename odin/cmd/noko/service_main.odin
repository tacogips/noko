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
	if len(args) > 0 && args[0] == "child" {return service_child_main(args[1:])}
	if len(args) > 0 && args[0] == "serve" {return service_serve_main(args[1:])}
	// Managed loopback grants. Its own exact parser owns every later word.
	if len(args) > 0 && args[0] == "key" {return service_key_main(args[1:])}
	if len(args) > 0 && args[0] == "effects" {return service_effects_main(args[1:])}
	// Bare --help has the frozen discover/serve usage contract on stderr.
	if len(args) == 2 && (args[0] == "--help" || args[0] == "-h") && args[1] == "--effects" {
		return service_effects_root_help()
	}
	if len(args) == 0 || args[0] != "discover" {return service_usage()}
	profile := ""
	id := ""
	exec_only := false
	scope_names: [SERVICE_SCOPE_ARGS_MAX]string
	scope_count := 0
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
				// Names are decoded below by the owner, the same decoder GraphQL uses.
				if scope_count >= len(scope_names) {return service_usage()}
				scope_names[scope_count] = value
				scope_count += 1
			}
			i += 2
		case:
			return service_usage()
		}
	}
	ceiling, ok := sm.profile_ceiling(profile)
	if !ok {return service_usage()}
	// Parsing only. Whether a named scope is granted is decided once, by discover.
	req, rerr := sm.request_from_names(scope_names[:scope_count], id, exec_only)
	if rerr != .None {return service_usage()}
	requested, has_requested := req.requested, req.has_requested

	if seen_root {
		return service_discover_root(root, profile, ceiling, id, exec_only, requested, has_requested)
	}

	platform: catalog.Platform = .Darwin when ODIN_OS == .Darwin else (.Windows when ODIN_OS == .Windows else .Linux)
	cat, err := sm.compile(sm.Input{platform = platform})
	if err != .None {return service_refuse("compile")}
	defer sm.close(&cat)
	rows, derr := sm.discover(&cat, ceiling, req)
	if derr != .None {return service_refuse(service_error_name(derr))}
	defer delete(rows)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	sapi.render_discover_json(&b, &cat, rows, profile, requested if has_requested else ceiling)
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}

// More --scope operands than there are scopes cannot be valid, so the buffer is a
// fixed bound and an overflow is a usage error.
SERVICE_SCOPE_ARGS_MAX :: 16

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
