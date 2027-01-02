#+build darwin
package main

// `noko loop status|evidence|gates|list|history|stats` over the confirmed local
// review reader. Decisions live in odin/loopcli. This file owns the spelling
// checks, the reader lifetime, explicit enum conversion and process output.

import "base:runtime"
import "core:mem"
import fr "../../flowrun"
import lc "../../loopcli"
import lv "../../loopviews"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runstate"

@(private = "file")
Loop_Source_State :: struct {
	reader:    ^runhost.Loop_Reader,
	facts:     ^runhost.Loop_Facts,
	allocator: runtime.Allocator,
}

@(private = "file")
loop_source_open :: proc(ctx: rawptr, root: string) -> bool {
	state := (^Loop_Source_State)(ctx)
	reader, reason := runhost.loop_reader_open(root, state.allocator)
	state.reader = reader
	return reason == .None
}

@(private = "file")
loop_source_load :: proc(ctx: rawptr, grant: lc.Grant, out: ^lc.Facts) -> bool {
	state := (^Loop_Source_State)(ctx)
	if runhost.loop_reader_load(state.reader, grant.id, grant.revision, grant.definition, state.facts) != .None {
		return false
	}
	return loop_facts_convert(state.facts, out)
}

@(private = "file")
loop_source_confirm :: proc(ctx: rawptr) -> bool {
	return runhost.loop_reader_confirm((^Loop_Source_State)(ctx).reader) == .None
}

@(private = "file")
loop_source_close :: proc(ctx: rawptr) -> bool {
	state := (^Loop_Source_State)(ctx)
	reader := state.reader
	state.reader = nil
	return runhost.loop_reader_close(reader)
}

@(private = "file")
loop_status_of :: proc(cause: rs.Cause) -> (lv.Status, bool) {
	switch cause {
	case .None: return .Incomplete, true
	case .Succeeded: return .Succeeded, true
	case .Failed: return .Failed, true
	case .Step_Limit: return .Step_Limit, true
	case .Timeout: return .Timeout, true
	case .Cancelled: return .Cancelled, true
	case .Stalled: return .Stalled, true
	case .Ambiguous: return .Ambiguous, true
	case .Exhausted: return .Exhausted, true
	case .Internal: return .Internal, true
	case .Out_Of_Memory: return .Out_Of_Memory, true
	}
	return .Incomplete, false
}

@(private = "file")
loop_role_of :: proc(role: fr.Review_Role) -> (lv.Role, bool) {
	switch role {
	case .Verify: return .Verify, true
	case .Review: return .Review, true
	case .Repair: return .Repair, true
	case .Accept: return .Accept, true
	}
	return .Verify, false
}

@(private = "file")
loop_disposition_of :: proc(disposition: rs.Disposition) -> (lv.Disposition, bool) {
	switch disposition {
	case .Success: return .Success, true
	case .Failure: return .Failure, true
	case .Unlaunched: return .Unlaunched, true
	case .Uncertain: return .Uncertain, true
	case .Absent: return .Uncertain, false
	}
	return .Uncertain, false
}

@(private = "file")
loop_verdict_of :: proc(verdict: fr.Review_Verdict) -> (lv.Verdict, bool) {
	switch verdict {
	case .Invalid: return .None, true
	case .Passed: return .Passed, true
	case .Rejected: return .Rejected, true
	case .Repaired: return .Repaired, true
	case .Accepted: return .Accepted, true
	}
	return .None, false
}

@(private = "file")
loop_facts_convert :: proc(input: ^runhost.Loop_Facts, out: ^lc.Facts) -> bool {
	if input.n < 0 || input.n > lv.MAX_ROWS { return false }
	out.status = loop_status_of(input.cause) or_return
	out.run_id, out.revision, out.definition = input.run_id, input.revision, input.definition
	out.contract = {
		definition = input.definition, steps = input.steps, verifier = input.verifier,
		max_visits = input.max_visits, max_equal = input.max_equal,
	}
	out.accepted = input.accepted
	for row, i in input.rows[:input.n] {
		role := loop_role_of(row.role) or_return
		disposition := loop_disposition_of(row.disposition) or_return
		verdict := loop_verdict_of(row.verdict) or_return
		out.rows[i] = {role, row.step, row.serial, disposition, verdict}
	}
	out.n = input.n
	return true
}

loop_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	allocator := context.allocator
	out, out_error := make([]u8, lc.OUTPUT_CAP, allocator)
	facts, facts_error := new(runhost.Loop_Facts, allocator)
	defer {
		if len(out) > 0 { mem.zero_explicit(raw_data(out), len(out)) }
		delete(out, allocator)
		if facts != nil {
			mem.zero_explicit(facts, size_of(runhost.Loop_Facts))
			free(facts, allocator)
		}
	}
	if out_error != nil || facts_error != nil {
		_ = pdfcli.write_all(.Err, lc.DIAG_READ)
		return 1
	}
	state := Loop_Source_State{facts = facts, allocator = allocator}
	source := lc.Source{
		ctx = &state, open = loop_source_open, load = loop_source_load,
		confirm = loop_source_confirm, close = loop_source_close,
	}
	checks := lc.Host_Checks{root_ok = runhost.root_spelling_ok, run_id = runhost.canonical_run_id}
	outcome := lc.dispatch(args, checks, source, out, allocator)
	if outcome.n > 0 && !pdfcli.write_all(.Out, string(out[:outcome.n])) {
		_ = pdfcli.write_all(.Err, "noko loop: writing the result failed\n")
		return 1
	}
	if outcome.diag != "" { _ = pdfcli.write_all(.Err, outcome.diag) }
	return outcome.code
}
