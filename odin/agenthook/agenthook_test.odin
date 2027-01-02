#+test
package agenthook

import "core:strings"
import "core:testing"

@(private = "file")
GOOD :: `{"session_id":"s","hook_event_name":"pre-tool-use","cwd":"."}`

@(private = "file")
full_env :: proc() -> Env {
	return Env{workflow = "w", execution = "e", node = "n", node_execution = "x"}
}

@(private = "file")
run_text :: proc(payload: string, env: Env) -> Decision {
	return decide(.Claude, .Stdin, true, transmute([]u8)payload, env)
}

@(private = "file")
valid_json :: proc(data: []u8) -> bool {
	_, ok := scan_payload(data)
	return ok
}

@(test)
every_canonical_event_normalizes_across_spellings :: proc(t: ^testing.T) {
	count := 0
	for event in Event {
		if event == .Unknown {
			continue
		}
		count += 1
		name := event_name(event)
		lower := strings.to_lower(name)
		defer delete(lower)
		testing.expect_value(t, normalize_event(name), event)
		testing.expect_value(t, normalize_event(lower), event)
		spaced: [64]u8
		n := 0
		for k in 0 ..< len(lower) {
			spaced[n] = lower[k]
			spaced[n + 1] = '-' if k % 2 == 0 else '_'
			n += 2
		}
		testing.expect_value(t, normalize_event(string(spaced[:n])), event)
	}
	testing.expect_value(t, count, 34)
	testing.expect_value(t, normalize_event("BeforeTool"), Event.BeforeTool)
	testing.expect_value(t, normalize_event("pre-tool-use"), Event.PreToolUse)
	testing.expect_value(t, normalize_event("Stop\u2014"), Event.Stop)
	for unknown in ([]string{"", "-", "new-event", "Stop\u00e9", "SessionStartSessionStartSessionStart"}) {
		testing.expect_value(t, normalize_event(unknown), Event.Unknown)
	}
	testing.expect_value(t, event_name(.Unknown), "[REDACTED]")
}

@(test)
controls_accept_only_exact_values :: proc(t: ^testing.T) {
	c, ok := parse_controls("", "", "")
	testing.expect(t, ok && c.recording == .Auto && c.capture == .Redacted && !c.strict)
	c, ok = parse_controls("required", "full", "TrUe")
	testing.expect(t, ok && c.recording == .Required && c.capture == .Full && c.strict)
	c, ok = parse_controls("off", "metadata-only", "YES")
	testing.expect(t, ok && c.recording == .Off && c.capture == .Metadata_Only && c.strict)
	c, ok = parse_controls("auto", "redacted", "1")
	testing.expect(t, ok && c.strict)
	for value in ([]string{"0", "01", "true ", "on", "false"}) {
		c, ok = parse_controls("", "", value)
		testing.expect(t, ok && !c.strict)
	}
	for value in ([]string{"AUTO", "Off", "none", " off"}) {
		_, ok = parse_controls(value, "", "")
		testing.expect(t, !ok)
	}
	for value in ([]string{"Full", "metadata_only", "raw"}) {
		_, ok = parse_controls("", value, "")
		testing.expect(t, !ok)
	}
}

@(test)
scanner_checks_every_byte :: proc(t: ^testing.T) {
	accepted := []string {
		`{}`, `[]`, `"x"`, `1`, `-0.5e+3`, `true`, `false`, `null`,
		` {"a":[1,{"b":null}]} `, `{"a":"\ud83d\ude00\n\/"}`, `1e999`,
	}
	for text in accepted {
		testing.expectf(t, valid_json(transmute([]u8)text), "%q must parse", text)
	}
	refused := []string {
		``, ` `, `{`, `}`, `{"a":}`, `{"a":1,}`, `[1,]`, `[1 2]`, `01`, `1.`, `.1`, `+1`, `1e`, `-`,
		`{"a" 1}`, `{a:1}`, `{"a":1]`, `"\x"`, `"\u12"`, `"\ud800"`, `"\udc00"`, `"\ud800\u0041"`,
		"\"\x01\"", `"open`, `{} {}`, `nul`, `tru`, `{"skip":{"deep":[tru]}}`, `{"session_id":"s"}x`,
	}
	for text in refused {
		testing.expectf(t, !valid_json(transmute([]u8)text), "%q must not parse", text)
	}
	bad_utf8 := [3]u8{'"', 0xff, '"'}
	testing.expect(t, !valid_json(bad_utf8[:]))
	surrogate := [5]u8{'"', 0xed, 0xa0, 0x80, '"'}
	testing.expect(t, !valid_json(surrogate[:]))
	bom := [5]u8{0xef, 0xbb, 0xbf, '{', '}'}
	testing.expect(t, !valid_json(bom[:]))
}

@(test)
required_fields_and_last_duplicate_win :: proc(t: ^testing.T) {
	env := full_env()
	env.strict = "1"
	accepted := []string {
		GOOD,
		`{"session_id":"","session\u005fid":"b","hook_event_name":"Stop","cwd":"."}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":".","transcript_path":null}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":".","transcript_path":"/p","model":"m"}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":".","model":1,"model":"m"}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":" ","extra":{"session_id":""}}`,
	}
	for text in accepted {
		testing.expectf(t, run_text(text, env).kind == .Append, "%q must append", text)
	}
	refused := []string {
		`[]`, `"x"`, `{}`,
		`{"session_id":"s","session_id":"","hook_event_name":"Stop","cwd":"."}`,
		`{"session_id":1,"hook_event_name":"Stop","cwd":"."}`,
		`{"session_id":"s","hook_event_name":"","cwd":"."}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":""}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":["."]}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":".","model":null}`,
		`{"session_id":"s","hook_event_name":"Stop","cwd":".","transcript_path":{}}`,
		`{"x":{"session_id":"s","hook_event_name":"Stop","cwd":"."}}`,
		`[{"session_id":"s","hook_event_name":"Stop","cwd":"."}]`,
	}
	for text in refused {
		d := run_text(text, env)
		testing.expectf(t, d.kind == .Fail && d.error == .InvalidPayload, "%q gave %v %v", text, d.kind, d.error)
	}
	testing.expect_value(t, run_text(`{"session_id":"s","hook_event_name":"x","cwd":".","hook_event_name":"stop"}`, env).receipt.event, Event.Stop)
}

@(test)
depth_and_size_limits_are_exact :: proc(t: ^testing.T) {
	nested: [2 * (MAX_DEPTH + 1)]u8
	for depth in ([]int{20, 21, 22, MAX_DEPTH, MAX_DEPTH + 1}) {
		for k in 0 ..< depth {
			nested[k] = '['
			nested[depth + k] = ']'
		}
		testing.expect_value(t, valid_json(nested[:2 * depth]), depth <= MAX_DEPTH)
	}
	data := make([]u8, MAX_INPUT_BYTES + 1)
	defer delete(data)
	for k in 0 ..< len(data) {
		data[k] = ' '
	}
	payload: string = GOOD
	copy(data, payload)
	env := full_env()
	testing.expect_value(t, decide(.Codex, .Stdin, true, data[:MAX_INPUT_BYTES - 1], env).kind, Kind.Append)
	testing.expect_value(t, decide(.Codex, .File, true, data[:MAX_INPUT_BYTES], env).kind, Kind.Append)
	testing.expect_value(t, decide(.Codex, .Stdin, true, data, env).error, Error.TooLarge)
	testing.expect_value(t, decide(.Codex, .Stdin, false, data[:1], env).error, Error.Input)
}

@(test)
off_priority_strictness_and_context_fallbacks :: proc(t: ^testing.T) {
	env := full_env()
	env.recording = "off"
	env.strict = "true"
	testing.expect_value(t, run_text(`{}`, env).kind, Kind.Skip)
	testing.expect_value(t, run_text(`{`, env).error, Error.InvalidJson)
	env.capture = "bogus"
	testing.expect_value(t, run_text(GOOD, env).error, Error.InvalidControls)

	env = Env{}
	testing.expect_value(t, run_text(GOOD, env).kind, Kind.Skip)
	testing.expect_value(t, run_text(`{}`, env).kind, Kind.Skip)
	env.recording = "required"
	testing.expect_value(t, run_text(GOOD, env).error, Error.MissingContext)

	env = Env{workflow = "w", execution = "e", manager_step = "s", manager_node_exec = "m", strict = "1"}
	testing.expect_value(t, run_text(GOOD, env).kind, Kind.Append)
	env.manager_node_exec = ""
	testing.expect_value(t, run_text(GOOD, env).error, Error.MissingContext)
	env.node_execution = "x"
	env.manager_step = ""
	testing.expect_value(t, run_text(GOOD, env).error, Error.MissingContext)

	preview := decide(.Gemini, .Dry_Run, false, nil, full_env())
	testing.expect_value(t, preview.kind, Kind.Preview)
	testing.expect_value(t, preview.receipt.event, Event.SessionStart)
	required := Env{recording = "required"}
	testing.expect_value(t, decide(.Gemini, .Dry_Run, false, nil, required).error, Error.MissingContext)
}

@(test)
settle_never_acknowledges_without_confirmation :: proc(t: ^testing.T) {
	d := run_text(GOOD, full_env())
	testing.expect_value(t, settle(d, .Confirmed).status, Status.Ok)
	testing.expect_value(t, settle(d, .Refused).status, Status.Skipped)
	testing.expect_value(t, settle(d, .Uncertain).status, Status.Failed)
	testing.expect_value(t, settle(d, .Uncertain).error, Error.Sink)
	env := full_env()
	env.recording = "required"
	strict := run_text(GOOD, env)
	testing.expect_value(t, settle(strict, .Refused).status, Status.Failed)
	preview := decide(.Claude, .Dry_Run, false, nil, full_env())
	testing.expect(t, settle(preview, .Refused).status == .Ok && settle(preview, .Refused).preview)
	testing.expect_value(t, settle(Decision{}, .Confirmed).status, Status.Failed)
	testing.expect_value(t, settle(Decision{kind = .Skip}, .Confirmed).status, Status.Skipped)
}

// The same points as the examples in proofs/AgentHook.lean.
@(test)
admission_matches_the_lean_vectors :: proc(t: ^testing.T) {
	CAP :: u64(MAX_JOURNAL_BYTES)
	testing.expect_value(t, CAP, u64(16777216))
	testing.expect_value(t, u64(MAX_LINE_BYTES), u64(4096))
	testing.expect(t, !admits(0, 0))
	testing.expect(t, admits(1, 0))
	testing.expect(t, admits(4096, 0))
	testing.expect(t, !admits(4097, 0))
	testing.expect(t, admits(1, CAP - 1))
	testing.expect(t, !admits(1, CAP))
	testing.expect(t, admits(4096, CAP - 4096))
	testing.expect(t, !admits(4096, CAP - 4095))
	testing.expect(t, !admits(max(u64), 0))
	testing.expect(t, !admits(1, max(u64)))
	testing.expect_value(t, commit_result(true, true, false), Sink_Result.Confirmed)
	testing.expect_value(t, commit_result(false, false, true), Sink_Result.Refused)
	testing.expect_value(t, commit_result(true, false, false), Sink_Result.Uncertain)
}
