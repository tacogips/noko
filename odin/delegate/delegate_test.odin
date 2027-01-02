#+test
package delegate

// Expected values are written by hand from the design (sections 3 to 6).

import "../agentaccess"
import wb "../workboard"
import "core:strings"
import "core:testing"

@(test)
test_state_event_table :: proc(t: ^testing.T) {
	Row :: struct {
		from:  State,
		event: Event,
		result: State,
		next:  State,
		ok:    bool,
	}
	accepted := []Row{
		{.Queued, .Claim, .Queued, .Starting, true},
		{.Queued, .Withdraw, .Queued, .Cancelled, true},
		{.Starting, .First_Event, .Queued, .Running, true},
		{.Starting, .Settle, .Completed, .Completed, true},
		{.Running, .Settle, .Truncated, .Truncated, true},
		{.Running, .Settle, .Failed_Error, .Failed_Error, true},
		{.Starting, .Settle, .Cancelled, .Cancelled, true},
		{.Running, .Settle, .Unknown, .Unknown, true},
		{.Starting, .Owner_Lost, .Queued, .Unknown, true},
		{.Running, .Owner_Lost, .Queued, .Unknown, true},
	}
	for r in accepted {
		next, ok := step(r.from, r.event, r.result)
		testing.expectf(t, ok == r.ok && next == r.next, "%v %v %v -> %v %v", r.from, r.event, r.result, next, ok)
	}
	// Every other pair is refused and leaves the state unchanged.
	for from in State {
		for event in Event {
			for result in State {
				next, ok := step(from, event, result)
				listed := false
				for r in accepted {
					if r.from == from && r.event == event && (event != .Settle || r.result == result) {listed = true}
				}
				if event == .Settle && (from == .Starting || from == .Running) {
					listed = result != .Queued && result != .Starting && result != .Running
				}
				testing.expectf(t, ok == listed, "%v %v %v", from, event, result)
				if !ok {testing.expect_value(t, next, from)}
				if ok {testing.expectf(t, next != .Queued, "M2 a step into Queued: %v %v", from, event)}
			}
		}
	}
}

@(test)
test_result_table :: proc(t: ^testing.T) {
	ok := Turn_Facts{succeeded = true, full_evidence = true, answer_bytes = 1_048_576}
	testing.expect_value(t, result_of(ok), State.Completed)
	long := ok
	long.answer_bytes = 1_048_577
	testing.expect_value(t, result_of(long), State.Truncated)
	clean := ok
	clean.cleanup_failed = true
	testing.expect_value(t, result_of(clean), State.Unknown)
	testing.expect_value(t, result_of({cancelled = true}), State.Cancelled)
	testing.expect_value(t, result_of({cancelled = true, cleanup_failed = true}), State.Unknown)
	// A cancel after the agent finished does not discard the answer.
	late := ok
	late.cancelled = true
	testing.expect_value(t, result_of(late), State.Completed)
	testing.expect_value(t, result_of({unknown_outcome = true}), State.Unknown)
	testing.expect_value(t, result_of({succeeded = true}), State.Unknown)
	testing.expect_value(t, result_of({}), State.Failed_Error)
	testing.expect_value(t, reason_of(long, ""), "answer_truncated")
	testing.expect_value(t, reason_of(ok, ""), "")
	testing.expect_value(t, reason_of(clean, ""), "cleanup_failed")
	testing.expect_value(t, reason_of({unknown_outcome = true}, "timed_out"), "outcome_unknown")
	testing.expect_value(t, reason_of({}, "timed_out"), "timed_out")
	testing.expect_value(t, exit_of(.Completed), 0)
	for s in ([]State{.Queued, .Truncated, .Failed_Error, .Cancelled, .Unknown}) {
		testing.expect_value(t, exit_of(s), 1)
	}
}

@(test)
test_cut_on_both_sides_of_the_limit :: proc(t: ^testing.T) {
	Row :: struct {
		text:  string,
		limit: int,
		kept:  string,
		cut:   bool,
	}
	rows := []Row{
		{"abcd", 4, "abcd", false},
		{"abcde", 4, "abcd", true},
		{"ab\u00e9", 4, "ab\u00e9", false},
		{"abc\u00e9", 4, "abc", true},
		{"a\u20ac", 4, "a\u20ac", false},
		{"ab\u20ac", 4, "ab", true},
		{"abc\u20ac", 4, "abc", true},
		{"\U0001F600", 4, "\U0001F600", false},
		{"a\U0001F600", 4, "a", true},
		{"ab\U0001F600", 4, "ab", true},
		{"abcd\u00e9", 4, "abcd", true},
	}
	for r in rows {
		kept, cut := cut_answer(r.text, r.limit)
		testing.expectf(t, kept == r.kept && cut == r.cut, "%q %d -> %q %v", r.text, r.limit, kept, cut)
	}
}

@(test)
test_overlap :: proc(t: ^testing.T) {
	testing.expect(t, overlaps("/a/b", "/a/b"))
	testing.expect(t, overlaps("/a", "/a/b"))
	testing.expect(t, overlaps("/a/b/c", "/a/b"))
	testing.expect(t, overlaps("/", "/a"))
	testing.expect(t, !overlaps("/a/b", "/a/bc"))
	testing.expect(t, !overlaps("/a/b", "/a/c"))
	testing.expect(t, !overlaps("", "/a"))
}

@(test)
test_form_selection :: proc(t: ^testing.T) {
	Row :: struct {
		args: []string,
		ours: bool,
	}
	sends := []Row{
		{{"--help"}, false},
		{{"-h"}, false},
		{{"x", "--host", "/d"}, false},
		{{"--resume", "id", "--host", "/d"}, false},
		{{"--status", "id", "--host", "/d"}, false},
		{{"x"}, true},
		{{}, true},
		{{"x", "--authorize-launch"}, true},
		{{"--serve"}, true},
	}
	for r in sends {testing.expectf(t, send_is_delegate(r.args) == r.ours, "send %v", r.args)}
	drones := []Row{
		{{"list"}, true},
		{{"status", "x"}, true},
		{{"cancel", "x", "--output", "json"}, true},
		{{"list", "--store", "/s"}, false},
		{{"status", "x", "--topics", "/t"}, false},
		{{"list", "--help"}, false},
		{{"list", "-h"}, false},
		{{"monitor"}, false},
		{{"answer", "x"}, false},
		{{"--help"}, false},
		{{}, false},
	}
	for r in drones {testing.expectf(t, drone_is_delegate(r.args) == r.ours, "drone %v", r.args)}
}

@(test)
test_send_grammar :: proc(t: ^testing.T) {
	base := []string{"do it", "--authorize-launch", "--agent", "claude-code", "--executable", "/bin/c", "--home", "/h"}
	command, usage, unsupported := parse_send(base)
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, unsupported, Unsupported.None)
	q, is_launch := command.(Launch_Request)
	testing.expect(t, is_launch)
	testing.expect_value(t, q.agent, Agent.Claude_Code)
	testing.expect_value(t, q.access, agentaccess.Access{.Danger_Full_Access, .Default})
	testing.expect_value(t, q.deadline_ms, u64(1_800_000))
	topic := q.topic
	testing.expect_value(t, wb.topic_string(&topic), "topic:general")

	Row :: struct {
		args:  []string,
		usage: Usage,
	}
	rows := []Row{
		{{"x"}, .Authorize_Required},
		{{"x", "--authorize-launch"}, .Agent_Required},
		{{"x", "--authorize-launch", "--agent", "codex", "--executable", "/e"}, .Home_Required},
		{{"x", "--authorize-launch", "--agent", "pi-rpc", "--executable", "/e", "--home", "/h"}, .Home_Refused},
		{{"x", "--authorize-launch", "--agent", "openai", "--executable", "/e"}, .Unsupported_Agent},
		{{"x", "--authorize-launch", "--agent", "cursor-api", "--executable", "/e"}, .Unsupported_Agent},
		{{}, .Invalid},
		{{"-x"}, .Invalid},
		{{"x", "--authorize-launch", "--authorize-launch"}, .Invalid},
		{{"x", "--bot", "1"}, .Invalid},
		{{"x", "--access", "full"}, .Invalid},
		{{"x", "--deadline-ms", "0"}, .Invalid},
		{{"x", "--deadline-ms", "86399001"}, .Invalid},
		{{"x", "--output", "xml"}, .Invalid},
		{{"x", "--topic", ""}, .Invalid},
		{{"x", "--model"}, .Invalid},
		{{"--serve", "--bogus"}, .Invalid},
		{{"x", "--once"}, .Invalid},
	}
	for r in rows {
		_, got, _ := parse_send(r.args)
		testing.expectf(t, got == r.usage, "%v -> %v", r.args, got)
	}
	for r in ([]struct {
		flag: string,
		want: Unsupported,
	}{{"--node", .Node}, {"--workflow", .Workflow}, {"--after", .After}}) {
		_, got, refused := parse_send({"x", r.flag, "v"})
		testing.expect_value(t, got, Usage.None)
		testing.expect_value(t, refused, r.want)
	}
	serve, _, _ := parse_send({"--serve", "--once"})
	testing.expect_value(t, serve.(Serve_Request).once, true)
}

@(test)
test_drone_grammar :: proc(t: ^testing.T) {
	command, usage := parse_drone({"list", "--topic", "alpha", "--status", "queued", "--output", "json"})
	testing.expect_value(t, usage, Usage.None)
	list := command.(List_Request)
	topic := list.topic
	testing.expect_value(t, wb.topic_string(&topic), "topic:alpha")
	testing.expect_value(t, list.format, Format.Json)
	testing.expect(t, status_matches("queued", .Starting))
	testing.expect(t, status_matches("failed", .Failed_Error))
	testing.expect(t, !status_matches("waiting", .Running))
	follow, ok := parse_drone({"status", "abc", "--follow"})
	testing.expect_value(t, ok, Usage.None)
	testing.expect_value(t, follow.(Status_Request).follow, true)
	for args in ([][]string{
		{},
		{"list", "x"},
		{"list", "--bogus", "1"},
		{"list", "--status", "nope"},
		{"list", "--output", "jsonl"},
		{"status"},
		{"cancel"},
		{"cancel", "a", "b"},
		{"cancel", "a", "--follow"},
		{"status", "a", "--export-workflow", "d"},
	}) {
		_, got := parse_drone(args)
		testing.expectf(t, got == .Invalid, "%v", args)
	}
}

@(test)
test_rendering_every_state :: proc(t: ^testing.T) {
	r := Record {
		id = "I", topic = "topic:general", model = "m", agent = .Codex, working_dir = "/w",
		access = {.Read_Only, .Stated}, created_at = "c", updated_at = "u",
	}
	for s in State {
		r.state = s
		r.reason = s == .Failed_Error ? "timed_out" : ""
		r.answer_bytes, r.answer_total = 2, 2
		if s == .Truncated {r.answer_total = 3}
		for format in Format {
			out := strings.builder_make(context.temp_allocator)
			err := strings.builder_make(context.temp_allocator)
			render_result(&out, &err, r, "ok", format)
			o, e := strings.to_string(out), strings.to_string(err)
			switch s {
			case .Completed:
				want := [Format]string{.Text = "ok", .Json = `{"drone_id":"I","output":"ok"}` + "\n",
					.Jsonl = `{"body":"ok","type":"output"}` + "\n" + `{"drone_id":"I","type":"completed"}` + "\n"}
				testing.expect_value(t, o, want[format])
				testing.expect_value(t, e, "")
			case .Truncated:
				want := [Format]string{.Text = "ok",
					.Json = `{"drone_id":"I","output":"ok","total_bytes":3,"truncated":true}` + "\n",
					.Jsonl = `{"body":"ok","type":"output"}` + "\n" + `{"drone_id":"I","total_bytes":3,"type":"truncated"}` + "\n"}
				testing.expect_value(t, o, want[format])
				testing.expect_value(t, e, "noko: drone I: answer truncated: 2 of 3 bytes stored\n")
			case .Queued, .Starting, .Running, .Failed_Error, .Cancelled, .Unknown:
				testing.expect(t, strings.has_prefix(e, "drone I ended: "))
				testing.expect(t, strings.contains(e, state_name(s)))
				testing.expect(t, format == .Jsonl ? strings.has_suffix(o, `"type":"error"}` + "\n") : o == "")
			}
		}
	}
	b := strings.builder_make(context.temp_allocator)
	r.state, r.reason, r.answer_total, r.answer_bytes = .Unknown, "owner_lost", 0, 0
	render_record_json(&b, r)
	testing.expect_value(
		t,
		strings.to_string(b),
		`{"access":"read-only","access_source":"stated","agent":"codex","answer_bytes":0,"answer_total_bytes":0,` +
		`"attempt":1,"cancel_requested":false,"created_at":"c","detail":"","id":"I","model":"m",` +
		`"reason":"owner_lost","state":"Unknown","topic":"topic:general","truncated":false,"updated_at":"u",` +
		`"usage":"","working_dir":"/w"}`,
	)
}
