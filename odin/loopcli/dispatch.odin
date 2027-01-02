package loopcli

// The production dispatch boundary. Parsing and help finish before the source
// is touched. Nothing is returned for stdout unless the publication succeeded.

import "base:runtime"
import "core:mem"

// Large enough for eight full sessions in the widest output.
OUTPUT_CAP :: 256 * 1024

DIAG_USAGE :: "noko loop: usage error\n"
DIAG_READ :: "noko loop: read unavailable\n"
DIAG_PENDING :: "gate decisions pending\n"

// The confirmed reader. close is called exactly once after a successful open.
Source :: struct {
	ctx:     rawptr,
	open:    proc(ctx: rawptr, root: string) -> bool,
	load:    proc(ctx: rawptr, grant: Grant, out: ^Facts) -> bool,
	confirm: proc(ctx: rawptr) -> bool,
	close:   proc(ctx: rawptr) -> bool,
}

// n bytes of the caller buffer go to stdout. diag goes to stderr.
Outcome :: struct {
	code, n: int,
	diag:    string,
}

dispatch :: proc(args: []string, checks: Host_Checks, source: Source, out: []u8, allocator: runtime.Allocator) -> Outcome {
	req: Request
	help := ""
	switch parse(args, checks, &req) {
	case .Usage: return {code = 2, diag = DIAG_USAGE}
	case .Family_Help: help = FAMILY_HELP
	case .Help: help = verb_help(req.verb)
	case .Request: return execute(&req, source, out, allocator)
	}
	if len(help) > len(out) { return {code = 1, diag = DIAG_READ} }
	copy(out, help)
	return {n = len(help)}
}

@(private)
execute :: proc(req: ^Request, source: Source, out: []u8, allocator: runtime.Allocator) -> (result: Outcome) {
	result = {code = 1, diag = DIAG_READ}
	publication, publication_error := new(Publication, allocator)
	if publication_error != nil { return }
	defer {
		mem.zero_explicit(publication, size_of(Publication))
		free(publication, allocator)
	}
	facts, facts_error := new(Facts, allocator)
	if facts_error != nil { return }
	defer {
		mem.zero_explicit(facts, size_of(Facts))
		free(facts, allocator)
	}
	published := false
	defer if !published && len(out) > 0 { mem.zero_explicit(raw_data(out), len(out)) }

	if !source.open(source.ctx, req.root) { return }
	open := true
	defer if open { _ = source.close(source.ctx) }

	if !pub_begin(publication, req.grants[:req.n]) { return }
	// Every granted run is read, even past the limit or outside a filter.
	for grant in req.grants[:req.n] {
		facts^ = {}
		if !source.load(source.ctx, grant, facts) || !pub_admit(publication, grant.id, facts) { return }
	}
	n, code, rendered := render(publication, req, out)
	if !rendered { return }
	if !pub_fence(publication, source.confirm(source.ctx)) { return }
	open = false
	closed := source.close(source.ctx)
	if !pub_settle(publication, closed) || !pub_publish(publication) { return }
	published = true
	return {code = code, n = n, diag = DIAG_PENDING if code == 1 else ""}
}
