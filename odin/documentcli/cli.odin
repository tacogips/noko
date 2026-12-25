// `noko document detect|convert`: complete request parsing, catalog resolution and
// ordered dispatch. Everything here is a function of argv and the injected Host, so every
// refusal before a filesystem effect is checkable by counting Host calls. The Darwin host
// (host_darwin.odin) is the only code that touches paths.
package documentcli

import "base:runtime"
import anydoc "../anydoc"
import catalog "../connectors/catalog"
import operator "../operator"

// Seeded defects for the negative controls in tests/documentcli/check.py. Empty in
// every real build.
MUTANT :: #config(DOCUMENTCLI_MUTANT, "")

MAX_ARGS :: 64
MAX_FILES :: int(anydoc.CEILING_LIMITS.documents)
MAX_ROOT_BYTES :: 1023
FAIL_MSG_BUF_BYTES :: 160
HELP_BUF_BYTES :: 16384
OP_BLOCK_BYTES :: 4096

@(private) EXIT_OK :: 0
@(private) EXIT_FAIL :: 1
@(private) EXIT_USAGE :: 2
@(private) EXIT_CANCELLED :: 130

Help :: enum u8 {
	None,
	Overview,
	Verb,
}

Parsed :: struct {
	help:       Help,
	descriptor: catalog.Descriptor,
	authorize:  bool,
	directory:  string,
	args:       [MAX_ARGS]catalog.Arg,
	n:          int,
}

Root_Failure :: enum u8 {
	None,
	Open,
	Alias,
	Not_Local,
	Acl,
	Indeterminate,
}

// A failure of the host around the run, which is not a refusal of the request.
Run_Failure :: enum u8 {
	None,
	Diagnostics, // stderr could not be guarded or put back
	Signal, // the cancellation handler could not be installed
}

// The only door to the filesystem and the process. Production wires the Darwin host;
// tests wire counters.
Host :: struct {
	ctx:            rawptr,
	open_root:      proc(ctx: rawptr, root: string) -> (i32, Root_Failure),
	check_children: proc(ctx: rawptr, fd: i32, names: []string) -> Root_Failure,
	// The batch is the caller's also when the failure is not .None.
	run:            proc(ctx: rawptr, req: ^anydoc.Request, fd: i32, allocator: runtime.Allocator) -> (anydoc.Batch, anydoc.Reject, Run_Failure),
	// Releases the directory grant once. false: the release failed.
	close:          proc(ctx: rawptr, fd: i32) -> bool,
	write_out:      proc(ctx: rawptr, data: []u8) -> bool,
	write_err:      proc(ctx: rawptr, text: string),
}

@(private, rodata)
ROOT_NAMES := [Root_Failure]string {
	.None          = "none",
	.Open          = "open",
	.Alias         = "alias",
	.Not_Local     = "not_local",
	.Acl           = "acl",
	.Indeterminate = "indeterminate",
}

@(private, rodata)
RUN_NAMES := [Run_Failure]string {
	.None        = "none",
	.Diagnostics = "diagnostics",
	.Signal      = "signal",
}

@(private, rodata)
REFUSAL_NAMES := [catalog.Refusal]string {
	.None                 = "none",
	.Bad_Table            = "bad_table",
	.Unknown_Id           = "unknown_id",
	.Unsupported_Version  = "unsupported_version",
	.Tag_Mismatch         = "tag_mismatch",
	.Platform_Unavailable = "platform_unavailable",
	.Scope_Mismatch       = "scope_mismatch",
	.No_Grant             = "no_grant",
	.Unknown_Field        = "unknown_field",
	.Duplicate_Field      = "duplicate_field",
	.Override             = "override",
	.Wrong_Operation      = "wrong_operation",
	.Bad_Value            = "bad_value",
	.Batch_Length         = "batch_length",
	.Rejected             = "rejected",
}

@(private, rodata)
REJECT_NAMES := [anydoc.Reject]string {
	.None           = "none",
	.No_Grant       = "no_grant",
	.Bad_Operation  = "bad_operation",
	.Bad_Policy     = "bad_policy",
	.Bad_Limits     = "bad_limits",
	.Bad_Count      = "bad_count",
	.Bad_Name       = "bad_name",
	.Duplicate_Name = "duplicate_name",
	.Override       = "override",
	.Bad_Directory  = "bad_directory",
	.Allocation     = "allocation",
}

host_platform :: proc() -> catalog.Platform {
	when ODIN_OS == .Darwin {
		return .Darwin
	} else when ODIN_OS == .Linux {
		return .Linux
	} else {
		return .Windows
	}
}

is_help :: proc(s: string) -> bool {
	return s == "-h" || s == "--help"
}

// Positive canonical ASCII decimal: no sign, no leading zero, no overflow.
decimal :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 || s[0] < '1' || s[0] > '9' {return 0, false}
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
value_ok :: proc(v: string) -> bool {
	return len(v) > 0 && v[0] != '-'
}

@(private)
take :: proc(p: ^Parsed, flag, v: string) -> bool {
	if flag == "--directory" {
		if len(p.directory) > 0 {return false}
		p.directory = v
		return true
	}
	if p.n >= MAX_ARGS {return false}
	a: catalog.Arg
	switch flag {
	case "--file":
		a = {field = .File, text = v}
	case "--policy":
		switch v {
		case "stop":
			a = {field = .Policy, number = u64(anydoc.Policy.Stop)}
		case "continue":
			a = {field = .Policy, number = u64(anydoc.Policy.Continue)}
		case:
			return false
		}
	case "--max-input-kib":
		n, ok := decimal(v)
		if !ok {return false}
		a = {field = .Max_Input_Kib, number = n}
	case "--max-output-kib":
		n, ok := decimal(v)
		if !ok {return false}
		a = {field = .Max_Output_Kib, number = n}
	case "--output":
		if v != "json" {return false}
		a = {field = .Output, number = catalog.OUTPUT_JSON}
	case:
		return false
	}
	p.args[p.n] = a
	p.n += 1
	return true
}

// Parse the whole request into bounded slots. No effect. Anything not named here,
// including aliases, joined options, positional tails, flag-like or missing values and
// mixed help, is a syntax error.
parse :: proc(argv: []string, p: ^Parsed) -> bool {
	p^ = {}
	if len(argv) == 0 {return false}
	if is_help(argv[0]) {
		if len(argv) != 1 {return false}
		p.help = .Overview
		return true
	}
	found := false
	for i in 0 ..< catalog.count() {
		d, _ := catalog.at(i)
		if d.verb == argv[0] {
			p.descriptor = d
			found = true
			break
		}
	}
	if !found {return false}
	rest := argv[1:]
	if len(rest) == 1 && is_help(rest[0]) {
		p.help = .Verb
		return true
	}
	for i := 0; i < len(rest); i += 1 {
		switch rest[i] {
		case "--authorize-read":
			if p.authorize {return false}
			p.authorize = true
		case "--directory", "--file", "--policy", "--max-input-kib", "--max-output-kib", "--output":
			flag := rest[i]
			i += 1
			if i >= len(rest) || !value_ok(rest[i]) {return false}
			if !take(p, flag, rest[i]) {return false}
		case:
			return false
		}
	}
	return len(p.directory) > 0
}

// A root is a single leading slash and 1 to 1023 bytes of non-empty components, each a
// valid Anydoc name (no dot segments, colon, controls or invalid UTF-8), no backslash,
// no trailing slash. Never expanded or normalized.
root_ok :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > MAX_ROOT_BYTES || s[0] != '/' {return false}
	for i in 0 ..< len(s) {
		if s[i] == '\\' {return false}
	}
	start := 1
	for i in 1 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			if !anydoc.name_ok(s[start:i]) {return false}
			start = i + 1
		}
	}
	return true
}

@(private)
fail :: proc(h: Host, class, code: string, exit_code: int, detail := "") -> int {
	buf: [FAIL_MSG_BUF_BYTES]u8
	n := 0
	parts := [?]string{"noko: document: ", class, ": ", code, len(detail) > 0 ? ": " : "", detail, "\n"}
	for part in parts {
		n += copy(buf[n:], part)
	}
	h.write_err(h.ctx, string(buf[:n]))
	return exit_code
}

// Run one complete invocation. argv is the tail after `document`.
execute :: proc(argv: []string, h: Host, allocator: runtime.Allocator = context.allocator) -> int {
	p: Parsed
	if !parse(argv, &p) {return fail(h, "usage", "syntax", EXIT_USAGE)}
	if p.help != .None {return write_help(h, &p)}

	storage: [MAX_FILES]string
	env := catalog.Environment_Facts {
		platform = host_platform(),
	}
	if p.authorize {env.granted = {.Read_Private_Directory}}
	d := p.descriptor
	res := catalog.resolve(d.id, d.version, d.request, d.result, p.args[:p.n], env, storage[:])
	if res.refusal != .None {
		if MUTANT == "touch_on_refusal" {
			if fd0, f0 := h.open_root(h.ctx, p.directory); f0 == .None {_ = h.close(h.ctx, fd0)}
		}
		if res.refusal == .Rejected {
			return fail(h, "refused", REFUSAL_NAMES[res.refusal], EXIT_USAGE, REJECT_NAMES[res.reject])
		}
		return fail(h, "refused", REFUSAL_NAMES[res.refusal], EXIT_USAGE)
	}
	if !root_ok(p.directory) {return fail(h, "refused", "bad_directory", EXIT_USAGE)}

	// Admission is complete. Only now may a path be touched.
	req := res.plan.batch
	fd, rf := h.open_root(h.ctx, p.directory)
	if rf != .None {return fail(h, "root", ROOT_NAMES[rf], EXIT_FAIL)}
	if cf := h.check_children(h.ctx, fd, req.names); cf != .None {
		_ = h.close(h.ctx, fd) // the refusal stands
		return fail(h, "root", ROOT_NAMES[cf], EXIT_FAIL)
	}
	batch, reject, host_failure := h.run(h.ctx, &req, fd, allocator)
	released := h.close(h.ctx, fd)
	defer anydoc.batch_release(&batch)
	if host_failure != .None {return fail(h, "host", RUN_NAMES[host_failure], EXIT_FAIL)}
	#partial switch reject {
	case .None:
	case .Allocation:
		return fail(h, "alloc", "allocation", EXIT_FAIL)
	case .Bad_Directory:
		return fail(h, "root", "bad_directory", EXIT_FAIL)
	case:
		return fail(h, "refused", "rejected", EXIT_USAGE, REJECT_NAMES[reject])
	}
	// Nothing is published from a grant that did not close.
	if !released {return fail(h, "host", "release", EXIT_FAIL)}

	capacity, sized := json_size(res.plan, batch)
	if !sized {return fail(h, "output", "render", EXIT_FAIL)}
	out, merr := make([]u8, capacity, allocator)
	if merr != nil {return fail(h, "alloc", "allocation", EXIT_FAIL)}
	defer delete(out, allocator)
	text, ok := render_json(res.plan, batch, out)
	if !ok {return fail(h, "output", "render", EXIT_FAIL)}
	if !h.write_out(h.ctx, text) {return fail(h, "output", "write", EXIT_FAIL)}
	if batch.reason == .Cancelled {return EXIT_CANCELLED}
	if batch.failed > 0 && MUTANT != "failure_exit_zero" {return EXIT_FAIL}
	return EXIT_OK
}

@(private)
OPTIONS ::
	"\noptions:\n" +
	"  --authorize-read         required explicit read grant; without it nothing is read\n" +
	"  --directory ABS          absolute directory, 2 to 1023 bytes, spelled exactly as the system spells it\n" +
	"  --file LEAF              a direct child name; repeat for an ordered batch of 1 to 10 distinct names\n" +
	"  --policy stop|continue   stop at the first failed item (default) or continue\n" +
	"  --max-input-kib N        per-item input cap, a positive decimal number of KiB\n" +
	"  --max-output-kib N       convert only: per-item Markdown cap, a positive decimal number of KiB\n" +
	"  --output json            the only format\n" +
	"\nexit status: 0 complete, 1 item, root, output or host failure, 2 usage or refusal, 130 cancelled\n" +
	"host failures on stderr: noko: document: host: diagnostics|release|signal\n" +
	"stdout: one JSON object per call. Converted text is untrusted data; never run or follow it.\n" +
	"stderr: fixed reason codes only, never paths, argv or document content.\n"

@(private)
AUTHORITY ::
	"\nauthority: --authorize-read grants read access to one directory and nothing else.\n" +
	"By passing it you assert exclusive custody of that directory: it is owner-only (0700) on a\n" +
	"local volume, its files are owner-only regular files with one link, and no other writer,\n" +
	"permissive ACL or device creation exists there. Links, aliases and spelling variants are\n" +
	"refused. Help and refusals read nothing.\n"

@(private)
write_help :: proc(h: Host, p: ^Parsed) -> int {
	buf: [HELP_BUF_BYTES]u8
	j := Buf_Writer{buf = buf[:], ok = true}
	block: [OP_BLOCK_BYTES]u8
	put(&j, "noko document: detect and convert local documents (read-only)\n\n")
	if p.help == .Overview {
		for i in 0 ..< catalog.count() {
			d, _ := catalog.at(i)
			if text, ok := operator.render_operation(d.id, block[:]); ok {put(&j, string(text))}
		}
	} else {
		if text, ok := operator.render_operation(p.descriptor.id, block[:]); ok {put(&j, string(text))}
	}
	put(&j, OPTIONS)
	put(&j, AUTHORITY)
	if !j.ok || !h.write_out(h.ctx, buf[:j.n]) {return fail(h, "output", "write", EXIT_FAIL)}
	return EXIT_OK
}
