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
	p, why := parse(args)
	if why != .None {
		put(out, "noko work: usage: ")
		put(out, usage_text(why))
		put(out, "\nTry: noko work --help\n")
		return 2, true
	}
	defer parsed_release(&p)
	if p.help {
		if !render_help(out, p.any_help, p.op) {return 1, true}
		return 0, false
	}
	rep := Report{op = p.op, topic = p.cap.topic}
	cap := p.cap
	cap.store = true // --store was given and validated; the descriptor binds below
	if refusal := wp.admit(p.request, cap); refusal != .None {
		rep.outcome, rep.reason = outcome_of_refusal(refusal), REFUSAL_SLUGS[refusal]
		render(&rep, p.json, out)
		return exit_code(rep.outcome), false
	}
	return run_store(&p, cap, &rep, out), false
}

// args are the arguments after "work".
process_main :: proc(args: []string) -> int {
	host_prepare()
	out: Buffer
	defer buffer_release(&out)
	code, to_err := execute(args, &out)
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
