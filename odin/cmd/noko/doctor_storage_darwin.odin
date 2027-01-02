#+build darwin
package main

// `noko doctor storage`: argument admission, environment selection, rendering
// and exit mapping. odin/doctorstorage decides and
// odin/doctorstorage/local reads. The report is buffered before any write.

import ds "../../doctorstorage"
import dsl "../../doctorstorage/local"
import flowrun "../../flowrun"
import "core:strings"
import "core:sys/posix"

DOCTOR_STORAGE_USAGE :: "noko doctor storage [--scope user|project|all] [--working-dir PATH] [--top N] [--output text|json]"

@(private = "file")
Doc :: struct {
	out:    strings.Builder,
	used:   int, // bytes already owned by the report
	json:   bool,
	first:  bool,
	failed: bool,
}

@(private = "file")
put :: proc(d: ^Doc, s: string) {
	if d.failed {return}
	if !ds.admits(d.used + len(d.out.buf), len(s), ds.MAX_OWNED_BYTES) || strings.write_string(&d.out, s) != len(s) {
		d.failed = true
	}
}

@(private = "file")
put_string :: proc(d: ^Doc, s: string) {
	put(d, "\"")
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 0x20 && c != 0x7f && c != '"' && c != '\\' {continue}
		put(d, s[start:i])
		start = i + 1
		switch c {
		case '"': put(d, "\\\"")
		case '\\': put(d, "\\\\")
		case '\n': put(d, "\\n")
		case '\t': put(d, "\\t")
		case '\r': put(d, "\\r")
		case:
			digits := "0123456789abcdef"
			esc := [6]u8{'\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]}
			put(d, string(esc[:]))
		}
	}
	put(d, s[start:])
	put(d, "\"")
}

@(private = "file")
put_u64 :: proc(d: ^Doc, v: u64) {
	buf: [20]u8
	n, rest := len(buf), v
	for {
		n -= 1
		buf[n] = '0' + u8(rest % 10)
		rest /= 10
		if rest == 0 {break}
	}
	put(d, string(buf[n:]))
}

@(private = "file")
put_bool :: proc(d: ^Doc, v: bool) {
	put(d, "true" if v else "false")
}

// Top-level members. Text is one `key: value` line holding the same JSON value.
@(private = "file")
member :: proc(d: ^Doc, key: string) {
	if d.json {
		put(d, "{" if d.first else ",")
		put_string(d, key)
		put(d, ":")
	} else {
		if !d.first {put(d, "\n")}
		put(d, key)
		put(d, ": ")
	}
	d.first = false
}

@(private = "file")
put_diagnostics :: proc(d: ^Doc, r: ^dsl.Report) {
	names := [dsl.Component]string{
		.Bubblewrap = "bubblewrap_version",
		.Config = "config",
		.Containers = "containers",
		.Legacy = "legacy",
		.Package_Sync = "package_sync",
		.Sandbox = "sandbox_backends",
		.Storage = "storage",
	}
	put(d, "{")
	wrote := false
	for component in dsl.Component {
		counts := r.diagnostics[component]
		order: [len(ds.Reason)]ds.Reason
		n := 0
		for reason in ds.Reason {
			if counts[reason] == 0 {continue}
			at := n
			for at > 0 && ds.reason_name(reason) < ds.reason_name(order[at - 1]) {
				order[at] = order[at - 1]
				at -= 1
			}
			order[at] = reason
			n += 1
		}
		if n == 0 {continue}
		if wrote {put(d, ",")}
		wrote = true
		put_string(d, names[component])
		put(d, ":{\"reasons\":{")
		for reason, i in order[:n] {
			if i > 0 {put(d, ",")}
			put_string(d, ds.reason_name(reason))
			put(d, ":")
			put_u64(d, u64(counts[reason]))
		}
		put(d, "},\"status\":")
		put_string(d, ds.status_name(ds.status_of(counts)))
		put(d, "}")
	}
	put(d, "}")
}

@(private = "file")
render :: proc(d: ^Doc, r: ^dsl.Report, req: dsl.Request, top: u64) {
	member(d, "app_root")
	put_string(d, r.app_root)
	member(d, "bubblewrap_version")
	put(d, "{\"advice\":")
	put_string(d, ds.BUBBLEWRAP_ADVICE)
	put(d, ",\"detected\":null,\"required\":")
	put_string(d, ds.BUBBLEWRAP_REQUIRED)
	put(d, ",\"satisfied\":false}")
	member(d, "config")
	put(d, "{")
	if r.config_error != "" {
		put(d, "\"error\":")
		put_string(d, r.config_error)
		put(d, ",")
	}
	put(d, "\"path\":")
	put_string(d, r.config_path)
	put(d, ",\"state\":")
	switch r.config_state {
	case .Absent_Defaults: put(d, "\"absent_defaults\",\"valid\":true}")
	case .Invalid: put(d, "\"invalid\",\"valid\":false}")
	case .Unavailable: put(d, "\"unavailable\",\"valid\":false}")
	}
	member(d, "containers")
	put(d, "[]")
	member(d, "diagnostics")
	put_diagnostics(d, r)
	member(d, "home")
	put_string(d, req.home)
	member(d, "legacy_riela_present")
	put_bool(d, r.legacy_present)
	member(d, "legacy_riela_symlink")
	put_bool(d, r.legacy_symlink)
	member(d, "package_sync")
	put(d, "[")
	for store, i in r.packages {
		if i > 0 {put(d, ",")}
		put(d, "{\"error\":")
		put_string(d, store.error)
		put(d, ",\"hint\":")
		put_string(d, ds.UNSYNCED_HINT)
		put(d, ",\"scope\":")
		put_string(d, "user" if store.scope == .User else "project")
		put(d, ",\"store_root\":")
		put_string(d, store.store_root)
		put(d, ",\"synced\":false}")
	}
	put(d, "]")
	member(d, "sandbox_backends")
	put(d, "{\"bubblewrap\":false,\"container\":false,\"sandbox_exec\":false}")
	member(d, "storage")
	put(d, "{\"bytes\":")
	put_u64(d, r.total)
	put(d, ",\"scope\":")
	put_string(d, ds.scope_name(req.scope))
	put(d, ",\"stores\":[")
	for row, i in r.rows[:ds.visible_count(top, len(r.rows))] {
		if i > 0 {put(d, ",")}
		put(d, "{\"bytes\":")
		put_u64(d, row.bytes)
		put(d, ",\"path\":")
		put_string(d, row.path)
		put(d, "}")
	}
	put(d, "]}")
	member(d, "tools")
	put(d, "{")
	for tool, i in dsl.TOOL_NAMES {
		if i > 0 {put(d, ",")}
		put_string(d, tool)
		put(d, ":")
		put_bool(d, r.tools[i])
	}
	put(d, "}")
	member(d, "working_dir")
	put_string(d, req.working_dir)
	put(d, "}\n" if d.json else "\n")
}

@(private = "file")
usage :: proc() -> int {
	_ = write_stderr("noko: error: usage: " + DOCTOR_STORAGE_USAGE + "\n")
	return 2
}

@(private = "file")
failed :: proc(why: string) -> int {
	_ = write_stderr("noko: error: doctor storage: ")
	_ = write_stderr(why)
	_ = write_stderr("\n")
	return 1
}

doctor_storage_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	OPTIONS := [4]string{"--scope", "--working-dir", "--top", "--output"}
	values := [4]string{"user", "", "20", "text"}
	given: [4]bool
	help := false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--help" || arg == "-h" {
			help = true
			continue
		}
		name, value := arg, ""
		eq := strings.index_byte(arg, '=')
		if eq >= 0 {name, value = arg[:eq], arg[eq + 1:]}
		option := -1
		for candidate, k in OPTIONS {
			if name == candidate {option = k}
		}
		if option < 0 {return usage()}
		if eq < 0 {
			i += 1
			if i >= len(args) || len(args[i]) == 0 || args[i][0] == '-' {return usage()}
			value = args[i]
		}
		if len(value) == 0 {return usage()}
		values[option] = value
		given[option] = true
	}
	if help {
		if !write_stdout("Usage: " + DOCTOR_STORAGE_USAGE + "\n") {return failed("writing the result failed")}
		return 0
	}
	scope, scope_ok := ds.scope_of(values[0])
	top, top_ok := ds.parse_top(values[2])
	if !scope_ok || !top_ok || (values[3] != "text" && values[3] != "json") {return usage()}

	cwd_buf: [4096]u8
	cwd := posix.getcwd(raw_data(cwd_buf[:]), size_of(cwd_buf))
	home := posix.getenv("HOME")
	if cwd == nil || home == nil {return failed(ds.refusal_name(.Base_Path))}
	xdg := posix.getenv("XDG_CONFIG_HOME")
	req := dsl.Request{
		scope = scope,
		home = string(home),
		working_dir = values[1] if given[1] else string(cwd),
		cwd = string(cwd),
		xdg_config_home = string(xdg) if xdg != nil else "",
		has_xdg = xdg != nil,
		path_env = string(posix.getenv("PATH")),
	}
	report, refusal := dsl.observe(req, context.allocator)
	if refusal != .None {return failed(ds.refusal_name(refusal))}
	defer dsl.report_destroy(&report, context.allocator)

	d := Doc{out = strings.builder_make(), used = report.owned_bytes, json = values[3] == "json", first = true}
	defer strings.builder_destroy(&d.out)
	render(&d, &report, req, top)
	if d.failed {return failed(ds.refusal_name(.Capacity))}
	if !write_stdout(strings.to_string(d.out)) {return failed("writing the result failed")}
	return 0
}
