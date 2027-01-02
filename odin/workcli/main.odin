// `noko work`: the local board operator host. It parses argv, checks static
// admission before any IO, then hands one request to the Darwin host. All
// results are rendered into one bounded buffer and written once; a failed or
// short write is a nonzero exit and is never replayed.
package workcli

import wp "../workplan"

WRITE_FAILED :: "noko work: error: writing the result failed\n"
OUTPUT_LIMIT :: "noko work: error: the result exceeds the output limit\n"

// Pure up to the store: returns the exit code and whether the buffer belongs
// on standard error (usage failures) or standard output.
execute :: proc(args: []string, out: ^Buffer) -> (code: int, to_err: bool) {
	if len(args) > 0 {
		if dop, is_deliverable := wp.deliverable_parse(args[0]); is_deliverable {
			return execute_deliverable(dop, args, out)
		}
	}
	p, why := parse(args)
	if why != .None {return usage_failure(out, "work", why)}
	defer parsed_release(&p)
	if p.help {
		if !render_help(out, p.any_help, p.op) {return 1, true}
		return 0, false
	}
	return execute_parsed(&p, out)
}

@(private)
usage_failure :: proc(out: ^Buffer, group: string, why: Usage) -> (code: int, to_err: bool) {
	put(out, "noko ")
	put(out, group)
	put(out, ": usage: ")
	put(out, usage_text(why))
	put(out, "\nTry: noko ")
	put(out, group)
	put(out, " --help\n")
	return 2, true
}

// Static admission and the store run shared by both spellings.
@(private)
execute_parsed :: proc(p: ^Parsed, out: ^Buffer) -> (code: int, to_err: bool) {
	rep := Report{op = p.op, topic = p.cap.topic, board = p.board}
	cap := p.cap
	cap.store = true // --store was given and validated; the descriptor binds below
	if refusal := wp.admit(p.request, cap); refusal != .None {
		rep.outcome, rep.reason = outcome_of_refusal(refusal), REFUSAL_SLUGS[refusal]
		render(&rep, p.json, out)
		code = exit_code(rep.outcome)
	} else {
		code = run_store(p, cap, &rep, out)
	}
	// A board failure is one diagnostic line on standard error.
	return code, p.board && code != 0
}

// One deliverable action. The usage, help and static admission steps run
// before any IO. A failed export reports on standard error so the bytes of a
// success are the only thing ever written to standard output by an export.
execute_deliverable :: proc(op: wp.Deliverable_Op, args: []string, out: ^Buffer) -> (code: int, to_err: bool) {
	p, why := parse_deliverable(op, args)
	if why != .None {
		put(out, "noko work: usage: ")
		put(out, usage_text(why))
		put(out, "\nTry: noko work --help\n")
		return 2, true
	}
	if p.help {
		if !render_deliverable_help(out, op) {return 1, true}
		return 0, false
	}
	cap := p.cap
	cap.store = true // --store was given and validated; the descriptor binds below
	rep := Deliverable_Report {
		op    = op,
		fence = p.fence,
	}
	if refusal := wp.deliverable_admit(op, p.topic, cap); refusal != .None {
		rep.outcome, rep.reason = outcome_of_refusal(refusal), REFUSAL_SLUGS[refusal]
		render_deliverable(&rep, p.json, out)
		code = exit_code(rep.outcome)
		return code, p.export
	}
	code = run_deliverable(&p, &rep, out)
	return code, p.export && code != 0
}

// args are the arguments after "work".
process_main :: proc(args: []string) -> int {
	return run_process(args, execute)
}

// args are the arguments after "board".
board_main :: proc(args: []string) -> int {
	return run_process(args, execute_board)
}

@(private)
run_process :: proc(args: []string, run: proc(args: []string, out: ^Buffer) -> (int, bool)) -> int {
	host_prepare()
	out: Buffer
	defer buffer_release(&out)
	code, to_err := run(args, &out)
	if out.overflow {
		_ = host_write(2, OUTPUT_LIMIT)
		return 1
	}
	fd: i32 = to_err ? 2 : 1
	if !host_write(fd, string(out.data[:])) {
		_ = host_write(2, WRITE_FAILED)
		return 1
	}
	return code
}
