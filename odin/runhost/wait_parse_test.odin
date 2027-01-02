#+test
package runhost

// Pure boundary of `workflow continue` and the pending question view.

import "core:strings"
import "core:testing"
import rs "../runstate"

// 14 units of 16 hex digits make the 224 digits of a question ID.
@(private)
Q_UNIT :: "0123456789abcdef"
@(private)
Q_OK :: Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT + Q_UNIT
#assert(len(Q_OK) == QUESTION_ID_HEX_BYTES)

@(private)
GRANT_TAIL :: [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home"}

@(private)
continue_tail :: proc(extra: []string, buf: ^[40]string) -> []string {
	n := 0
	head := [?]string{"--store", "/tmp/store-x", "--run-id", "42"}
	for h in head {
		buf[n] = h
		n += 1
	}
	for e in extra {
		buf[n] = e
		n += 1
	}
	return buf[:n]
}

@(test)
test_continue_parse_accepts_the_exact_contract :: proc(t: ^testing.T) {
	buf: [40]string
	grant := GRANT_TAIL
	opts := [?]string{"--question-id", Q_OK, "--if-revision", "7", "--answer", "true"}
	all: [20]string
	n := 0
	for o in opts {
		all[n] = o
		n += 1
	}
	for g in grant {
		all[n] = g
		n += 1
	}
	req, kind := parse_request("continue", continue_tail(all[:n], &buf))
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect(t, req.op == .Continue && req.verb == "continue" && req.run_id == 42 && req.root == "/tmp/store-x")
	testing.expect(t, req.question_id == Q_OK && req.if_revision == 7 && req.answer && req.has_grant)
	// Options in another order, answer false.
	reordered := [?]string{"--answer", "false", "--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work",
		"--home", "/tmp/home", "--if-revision", "4096", "--question-id", Q_OK}
	req, kind = parse_request("continue", continue_tail(reordered[:], &buf))
	testing.expect(t, kind == .Ok && !req.answer && req.if_revision == 4096)
	// Sole help touches nothing.
	req, kind = parse_request("continue", {"--help"})
	testing.expect(t, kind == .Help && req.op == .Continue)
	testing.expect(t, strings.contains(help_text(.Continue), "--question-id Q --if-revision N --answer true|false"))
}

@(test)
test_continue_parse_rejects_malformed_forms_as_usage :: proc(t: ^testing.T) {
	buf: [40]string
	long_q := strings.concatenate({Q_OK, "0"}, context.temp_allocator)
	upper_q := strings.to_upper(Q_OK, context.temp_allocator)
	bad := [][]string{
		{},
		{"--if-revision", "7", "--answer", "true"},
		{"--question-id", Q_OK, "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "7"},
		{"--question-id", Q_OK, "--question-id", Q_OK, "--if-revision", "7", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "7", "--if-revision", "7", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer", "true", "--answer", "true"},
		{"--question-id", long_q, "--if-revision", "7", "--answer", "true"},
		{"--question-id", upper_q, "--if-revision", "7", "--answer", "true"},
		{"--question-id", "abc", "--if-revision", "7", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "0", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "07", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "4097", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "-1", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "99999999999999999999999", "--answer", "true"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer", "True"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer", "yes"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer", "1"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer", "true", "--max-steps", "3"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer", "true", "--help"},
		{"--question-id", Q_OK, "--if-revision", "7", "--answer", "true", "--authorize-launch"},
	}
	for extra, i in bad {
		_, kind := parse_request("continue", continue_tail(extra, &buf))
		testing.expectf(t, kind == .Usage, "malformed continue %d", i)
	}
	_, kind := parse_request("continue", {"--store", "relative", "--run-id", "42"})
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_request("continue", {"--help", "--help"})
	testing.expect_value(t, kind, Parse_Kind.Usage)
}

@(test)
test_question_token_is_the_key_bytes_then_revision :: proc(t: ^testing.T) {
	key := rs.Key{identity = {run_id = 1}, ticket = {run_id = 1, serial = 3, step = 1, wave = 1, item = 1}, attempt = 3}
	key.identity.definition[0], key.identity.policy[0] = 0xab, 0xcd
	tok := question_token(key, 0x0102)
	text := string(tok[:])
	testing.expect_value(t, len(text), QUESTION_ID_HEX_BYTES)
	testing.expect(t, question_id_ok(text))
	testing.expect(t, strings.has_prefix(text, "0100000000000000ab"))
	testing.expect(t, strings.has_suffix(text, "0201000000000000"))
	other := question_token(key, 0x0103)
	testing.expect(t, text != string(other[:]))
	key.attempt += 1
	moved := question_token(key, 0x0102)
	testing.expect(t, text != string(moved[:]))
}

@(test)
test_pending_view_renders_the_question_and_exits_zero :: proc(t: ^testing.T) {
	key := rs.Key{identity = {run_id = 1}, ticket = {run_id = 1, serial = 3, step = 1, wave = 1, item = 1}, attempt = 3}
	out := Report{kind = .View_Report, op = .Run, verb = "run"}
	out.view.identity = key.identity
	out.view.has_pending = true
	out.view.pending_key = key
	out.view.pending_revision = 9
	prompt := `Say "yes" \ no?`
	copy(out.view.pending_prompt[:], prompt)
	out.view.pending_prompt_len = len(prompt)
	testing.expect_value(t, exit_for_report(&out), 0)
	buf: [4096]u8
	b := Builder{buf = buf[:], ok = true}
	render_pending(&b, out.view)
	text := string(buf[:b.n])
	tok := question_token(key, 9)
	testing.expect(t, b.ok && strings.has_prefix(text, `,"pending_question":{"id":"`))
	testing.expect(t, strings.contains(text, string(tok[:])))
	testing.expect(t, strings.contains(text, `"revision":"9","key":["3","1","1","1","3"]`))
	testing.expect(t, strings.has_suffix(text, `"prompt":"Say \"yes\" \\ no?","response":"boolean"}`))
	// No pending question: exit code and the other views stay legacy.
	out.view.has_pending = false
	testing.expect_value(t, exit_for_report(&out), 1)
}
