package runhost

// Typed public calls over the durable host. They build the one private Request
// and use the existing validator, native platform and execution path. There is
// no argv, output rendering, second journal or second scheduler.
//
// Request strings are borrowed until return. out and result are caller
// storage, cleared on entry, and hold only copies and static literals. Every
// allocation uses `a` and is released before return. The returned int is the
// exit class of the report.

import fr "../flowrun"
import "core:mem"

Create_Request :: struct {
	root:        string,
	run_id:      u64,
	file:        string,
	max_steps:   u32,
	deadline_ms: u64,
	has_grant:   bool,
	grant:       fr.Grant,
}

// No file and no replacement limits. expected_revision fences the stored head.
Resume_Request :: struct {
	root:              string,
	run_id:            u64,
	has_grant:         bool,
	grant:             fr.Grant,
	expected_revision: Maybe(u64),
}

@(private)
library_admit :: proc(op: Library_Op, shape: Library_Shape, out: ^Report) -> bool {
	if library_mutates(library_route(op, shape)) {return true}
	report_error(out, "usage")
	return false
}

library_create :: proc(req: Create_Request, a: mem.Allocator, out: ^Report) -> int {
	if out == nil {return 2}
	out^ = {}
	out.verb, out.op = "run", .Run
	if !library_admit(.Run, library_create_shape(req), out) {return 2}
	fr.native_ignore_sigpipe()
	r := Request{op = .Run, verb = "run", root = req.root, run_id = req.run_id, file = req.file,
		max_steps = req.max_steps, deadline_ms = req.deadline_ms, has_grant = req.has_grant, grant = req.grant}
	return execute(r, native_platform(), a, out)
}

library_resume :: proc(req: Resume_Request, a: mem.Allocator, out: ^Report) -> int {
	if out == nil {return 2}
	out^ = {}
	out.verb, out.op = "resume", .Resume
	if !library_admit(.Resume, library_resume_shape(req), out) {return 2}
	fr.native_ignore_sigpipe()
	r := Request{op = .Resume, verb = "resume", root = req.root, run_id = req.run_id,
		max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS, has_grant = req.has_grant, grant = req.grant}
	return execute_with(r, native_platform(), a, out, guard = nil, observer = false, expected = req.expected_revision)
}

library_derive :: proc(req: Derive_Request, expected_revision: Maybe(u64), a: mem.Allocator, out: ^Report, result: ^Derive_Outcome) -> int {
	if out == nil || result == nil {return 2}
	out^, result^ = {}, {}
	out.verb, out.op = "run", .Run
	if !library_admit(.Rerun, library_derive_shape(req, expected_revision), out) {return 2}
	fr.native_ignore_sigpipe()
	return rerun_derive_fenced(req, expected_revision, native_platform(), a, out, result)
}
