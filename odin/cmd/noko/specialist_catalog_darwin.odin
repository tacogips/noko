package main

// Host of `noko specialist catalog` and `catalog-refresh`: argv, directory
// acquisition, output and exit codes. See
// docs/migration/noko-specialist-catalog.md.

import pdfcli "../../pdfcli"
import sc "../../specialistcatalog"
import "core:strings"
import "core:sys/posix"

@(private = "file")
Specialist_Catalog_Args :: struct {
	refresh:                 bool,
	working_dir, state_root: string,
}

@(private = "file")
specialist_catalog_parse :: proc(tail: []string) -> (out: Specialist_Catalog_Args, ok: bool) {
	if len(tail) == 0 || (tail[0] != "catalog" && tail[0] != "catalog-refresh") {return {}, false}
	out.refresh = tail[0] == "catalog-refresh"
	i := 1
	for i < len(tail) {
		if i + 1 >= len(tail) {return {}, false}
		value := tail[i + 1]
		if strings.trim_space(value) == "" || strings.has_prefix(value, "--") {return {}, false}
		switch tail[i] {
		case "--working-dir":
			if out.working_dir != "" {return {}, false}
			out.working_dir = value
		case "--state-root":
			if out.state_root != "" {return {}, false}
			out.state_root = value
		case:
			return {}, false
		}
		i += 2
	}
	return out, true
}

@(private = "file")
specialist_catalog_reason :: proc(status: sc.Status) -> string {
	switch status {
	case .Ok: return ""
	case .Busy: return "noko: specialist catalog busy\n"
	case .Stale: return "noko: specialist catalog stale, previous snapshot kept\n"
	case .Uninitialized: return "noko: specialist catalog is not initialized\n"
	case .Unsafe_Path: return "noko: specialist catalog path refused\n"
	case .Unsafe_Destination: return "noko: specialist catalog destination refused\n"
	case .Catalog_Refused: return "noko: specialist catalog store refused\n"
	case .Recovery_Required: return "noko: specialist catalog store requires recovery\n"
	case .Too_Large: return "noko: specialist catalog reply too large\n"
	case .Cancelled: return "noko: specialist catalog cancelled\n"
	case .Write_Failed: return "noko: specialist catalog write failed, previous snapshot kept\n"
	case .Replaced_Unsynced: return "noko: specialist catalog replaced but durability is unconfirmed\n"
	case .Out_Of_Memory: return "noko: specialist catalog out of memory\n"
	}
	return "noko: specialist catalog refused\n"
}

specialist_catalog_main :: proc(tail: []string) -> int {
	parsed, ok := specialist_catalog_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, "noko: usage: noko specialist (catalog | catalog-refresh) [--working-dir PATH] [--state-root PATH]\n")
		return 2
	}
	buffer: [CATALOG_PATH_MAX + 1]u8
	if posix.getcwd(raw_data(buffer[:]), len(buffer)) == nil {
		_ = pdfcli.write_all(.Err, specialist_catalog_reason(.Unsafe_Path))
		return 1
	}
	cwd := string(cstring(&buffer[0]))
	working := parsed.working_dir
	if working == "" {working = "."}
	request := sc.Request{open_directory = catalog_directory}
	resolved: bool
	request.working_dir, resolved = sc.resolve_path(cwd, working, context.allocator)
	defer delete(request.working_dir)
	if resolved && parsed.state_root != "" {
		request.state_root, resolved = sc.resolve_path(request.working_dir, parsed.state_root, context.allocator)
	}
	defer delete(request.state_root)
	if !resolved {
		_ = pdfcli.write_all(.Err, specialist_catalog_reason(.Unsafe_Path))
		return 1
	}
	response: sc.Response
	status: sc.Status
	if parsed.refresh {
		response, status = sc.refresh(request, context.allocator)
	} else {
		response, status = sc.list(request, context.allocator)
	}
	defer sc.release(&response)
	if status != .Ok {
		_ = pdfcli.write_all(.Err, specialist_catalog_reason(status))
		return 1
	}
	if !pdfcli.write_all(.Out, string(response.bytes)) {
		if parsed.refresh {
			_ = pdfcli.write_all(.Err, "noko: specialist catalog replaced but writing the result failed\n")
		} else {
			_ = pdfcli.write_all(.Err, "noko: writing the result failed\n")
		}
		return 1
	}
	return 0
}
