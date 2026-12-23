package main

// ITF replay runner for odin/agenthook/agenthook.qnt.
//
// A separate package over the public pure surface only. Trace text is untrusted
// data: names decode to fixed sets and integers are range checked. Each step
// calls the production decision with decoded inputs. Expected fields are decoded
// on their own, compared, and never written into the state.
//
// A mutant build adds -define:AGENTHOOK_MUTANT=NAME. The mutants are
// cap_equality, off_priority, strict_failure, preview_write, wrong_vendor and
// early_ack.

import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import agenthook ".."

MUTANT :: #config(AGENTHOOK_MUTANT, "")

STATE_VARS := [?]string {
	"op", "inVendor", "inSource", "inRead", "inJson", "inShape", "inEvent", "inRecording", "inStrict",
	"inContext", "inLine", "inFill", "inLocked", "inWritten", "inSynced", "inRestored", "phase", "kind",
	"status", "failureName", "vendorOut", "eventOut", "sessionOut", "preview", "required", "journalSize",
	"prior", "attempts", "committed", "acked", "owned", "sinkResult",
}

MAX_VALUE :: 1 << 30

State :: struct {
	decision:   agenthook.Decision,
	outcome:    agenthook.Outcome,
	sink:       agenthook.Sink_Result,
	phase:      string,
	kind:       string,
	status:     string,
	failure:    string,
	vendor_out: string,
	event_out:  string,
	session:    string,
	sink_name:  string,
	preview:    bool,
	required:   bool,
	owned:      bool,
	size:       int,
	prior:      int,
	attempts:   int,
	committed:  int,
	acked:      int,
}

Action :: struct {
	op, vendor, source, read, body, shape, event, recording, context_name: string,
	strict, locked, written, synced, restored:                             bool,
	line, fill:                                                            int,
}

Expected :: struct {
	phase, kind, status, failure, vendor_out, event_out, session, sink_name: string,
	preview, required, owned:                                                bool,
	size, prior, attempts, committed, acked:                                 int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// Text must be one of the listed names. The listed constant is returned.
choice :: proc(row: q.Record, name: string, allowed: []string) -> (out: string, err: q.Decode_Error) {
	text := q.expect_string(q.field_value(row, name)) or_return
	for value in allowed {
		if value == text {return value, nil}
	}
	return "", fault("name outside the model alphabet")
}

flag :: proc(row: q.Record, name: string) -> (out: bool, err: q.Decode_Error) {
	out = q.expect_bool(q.field_value(row, name)) or_return
	return
}

number :: proc(row: q.Record, name: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > MAX_VALUE {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	out.op = choice(row, "op", {"init", "request", "lock", "admit", "commit", "release", "fill"}) or_return
	out.vendor = choice(row, "inVendor", {"", "claude", "codex", "cursor", "gemini"}) or_return
	out.source = choice(row, "inSource", {"", "stdin", "file", "dry"}) or_return
	out.read = choice(row, "inRead", {"", "ok", "failed", "large"}) or_return
	out.body = choice(row, "inJson", {"", "valid", "invalid"}) or_return
	out.shape = choice(row, "inShape", {"", "good", "no_session", "no_cwd", "bad_model", "bad_transcript"}) or_return
	out.event = choice(row, "inEvent", {"", "SessionStart", "pre-tool-use", "before_tool", "mystery"}) or_return
	out.recording = choice(row, "inRecording", {"", "auto", "required", "off", "bogus"}) or_return
	out.context_name = choice(row, "inContext", {"", "full", "fallback", "missing"}) or_return
	out.strict = flag(row, "inStrict") or_return
	out.locked = flag(row, "inLocked") or_return
	out.written = flag(row, "inWritten") or_return
	out.synced = flag(row, "inSynced") or_return
	out.restored = flag(row, "inRestored") or_return
	out.line = number(row, "inLine") or_return
	out.fill = number(row, "inFill") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.phase = choice(row, "phase", {"idle", "pending", "locked", "admitted", "releasing", "done"}) or_return
	r.kind = choice(row, "kind", {"", "Fail", "Skip", "Preview", "Append"}) or_return
	r.status = choice(row, "status", {"", "Failed", "Skipped", "Ok"}) or_return
	r.failure = choice(row, "failureName", {"None", "Input", "TooLarge", "InvalidJson", "InvalidPayload", "InvalidControls", "MissingContext", "Sink"}) or_return
	r.vendor_out = choice(row, "vendorOut", {"", "claude", "codex", "cursor", "gemini"}) or_return
	r.event_out = choice(row, "eventOut", {"", "SessionStart", "PreToolUse", "BeforeTool", "[REDACTED]"}) or_return
	r.session = choice(row, "sessionOut", {"", "dry-run", "[REDACTED]"}) or_return
	r.sink_name = choice(row, "sinkResult", {"", "Confirmed", "Refused", "Uncertain"}) or_return
	r.preview = flag(row, "preview") or_return
	r.required = flag(row, "required") or_return
	r.owned = flag(row, "owned") or_return
	r.size = number(row, "journalSize") or_return
	r.prior = number(row, "prior") or_return
	r.attempts = number(row, "attempts") or_return
	r.committed = number(row, "committed") or_return
	r.acked = number(row, "acked") or_return
	return
}

kind_name := [agenthook.Kind]string{.Fail = "Fail", .Skip = "Skip", .Preview = "Preview", .Append = "Append"}
status_name := [agenthook.Status]string{.Failed = "Failed", .Skipped = "Skipped", .Ok = "Ok"}
sink_names := [agenthook.Sink_Result]string{.Refused = "Refused", .Confirmed = "Confirmed", .Uncertain = "Uncertain"}
error_names := [agenthook.Error]string {
	.None            = "None",
	.Input           = "Input",
	.TooLarge        = "TooLarge",
	.InvalidJson     = "InvalidJson",
	.InvalidPayload  = "InvalidPayload",
	.InvalidControls = "InvalidControls",
	.MissingContext  = "MissingContext",
	.Sink            = "Sink",
}

// Synthetic payload bytes for the modelled shapes. The caller frees them.
payload_of :: proc(a: Action) -> []u8 {
	if a.read == "large" {
		data := make([]u8, agenthook.MAX_INPUT_BYTES + 1)
		for k in 0 ..< len(data) {data[k] = ' '}
		return data
	}
	session := "" if a.shape == "no_session" else `"session_id":"s",`
	cwd := "" if a.shape == "no_cwd" else `,"cwd":"."`
	extra := ""
	if a.shape == "bad_model" {extra = `,"model":1`}
	if a.shape == "bad_transcript" {extra = `,"transcript_path":1`}
	tail := "}}" if a.body == "invalid" else "}"
	text := strings.concatenate({"{", session, `"hook_event_name":"`, a.event, `"`, cwd, extra, tail})
	return transmute([]u8)text
}

env_of :: proc(a: Action) -> agenthook.Env {
	env := agenthook.Env{recording = a.recording, strict = "1" if a.strict else ""}
	switch a.context_name {
	case "full":
		env.workflow, env.execution, env.node, env.node_execution = "w", "e", "n", "x"
	case "fallback":
		env.workflow, env.execution, env.manager_step, env.manager_node_exec = "w", "e", "s", "m"
	}
	when MUTANT == "off_priority" {
		if env.recording == "off" && a.strict {env.recording = ""}
	}
	when MUTANT == "strict_failure" {
		env.strict = ""
	}
	return env
}

// Copies the production outcome into the observables.
finish :: proc(s: ^State, sink: agenthook.Sink_Result) {
	s.outcome = agenthook.settle(s.decision, sink)
	s.phase = "done"
	s.owned = false
	s.status = status_name[s.outcome.status]
	s.failure = error_names[s.outcome.error]
	s.preview = s.outcome.preview
	s.vendor_out, s.event_out, s.session = "", "", ""
	if s.outcome.status == .Ok {
		s.vendor_out = agenthook.vendor_name(s.outcome.receipt.vendor)
		s.event_out = agenthook.event_name(s.outcome.receipt.event)
		s.session = "dry-run" if s.outcome.preview else agenthook.REDACTED
		if !s.outcome.preview {s.acked += 1}
	}
}

request :: proc(s: ^State, a: Action) -> bool {
	vendor, known := agenthook.parse_vendor(a.vendor)
	if !known {return false}
	when MUTANT == "wrong_vendor" {
		vendor = .Claude if vendor != .Claude else .Codex
	}
	source := agenthook.Source.Stdin
	if a.source == "file" {source = .File}
	if a.source == "dry" {source = .Dry_Run}
	data := payload_of(a)
	defer delete(data)
	s.decision = agenthook.decide(vendor, source, a.read != "failed", data, env_of(a))
	s.kind = kind_name[s.decision.kind]
	s.required = s.decision.required
	s.prior = s.size
	s.sink_name = ""
	if s.decision.kind != .Append {
		finish(s, .Refused)
		when MUTANT == "preview_write" {
			if s.decision.kind == .Preview {
				s.attempts += 1
				s.committed += 1
			}
		}
		return true
	}
	s.phase = "pending"
	s.status, s.failure, s.session, s.preview = "", "None", "", false
	s.vendor_out = agenthook.vendor_name(s.decision.receipt.vendor)
	s.event_out = agenthook.event_name(s.decision.receipt.event)
	s.attempts += 1
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {return false}
	s^ = State{phase = "idle", failure = "None"}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case "request":
		if s.phase != "idle" && s.phase != "done" {return false}
		return request(s, a)
	case "lock":
		if s.phase != "pending" {return false}
		if a.locked {
			s.phase, s.owned = "locked", true
		} else {
			s.sink_name = "Refused"
			finish(s, .Refused)
		}
	case "admit":
		if s.phase != "locked" {return false}
		ok := agenthook.admits(u64(a.line), u64(s.size))
		when MUTANT == "cap_equality" {
			ok = ok && s.size + a.line < agenthook.MAX_JOURNAL_BYTES
		}
		if ok {
			s.phase = "admitted"
			when MUTANT == "early_ack" {
				s.acked += 1
			}
		} else {
			s.phase, s.sink, s.sink_name = "releasing", .Refused, "Refused"
		}
	case "commit":
		if s.phase != "admitted" {return false}
		s.sink = agenthook.commit_result(a.written, a.synced, a.restored)
		s.sink_name = sink_names[s.sink]
		s.phase = "releasing"
		if s.sink == .Confirmed {
			s.size += a.line
			s.committed += 1
		}
	case "release":
		if s.phase != "releasing" {return false}
		finish(s, s.sink)
	case "fill":
		if s.phase != "idle" && s.phase != "done" {return false}
		s.size = a.fill
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "phase", e.phase, s.phase)
	ok = q.check_field(diffs, "kind", e.kind, s.kind) && ok
	ok = q.check_field(diffs, "status", e.status, s.status) && ok
	ok = q.check_field(diffs, "failureName", e.failure, s.failure) && ok
	ok = q.check_field(diffs, "vendorOut", e.vendor_out, s.vendor_out) && ok
	ok = q.check_field(diffs, "eventOut", e.event_out, s.event_out) && ok
	ok = q.check_field(diffs, "sessionOut", e.session, s.session) && ok
	ok = q.check_field(diffs, "sinkResult", e.sink_name, s.sink_name) && ok
	ok = q.check_field(diffs, "preview", e.preview, s.preview) && ok
	ok = q.check_field(diffs, "required", e.required, s.required) && ok
	ok = q.check_field(diffs, "owned", e.owned, s.owned) && ok
	ok = q.check_field(diffs, "journalSize", e.size, s.size) && ok
	ok = q.check_field(diffs, "prior", e.prior, s.prior) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, s.attempts) && ok
	ok = q.check_field(diffs, "committed", e.committed, s.committed) && ok
	ok = q.check_field(diffs, "acked", e.acked, s.acked) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "agenthook",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
