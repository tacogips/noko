#+build darwin
package owner

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

// The fixture fragments are fmt templates. Escape JSON braces exactly once.
@(private)
EMPTY_STAMP :: `{{"owner":{{"#bigint":"0"}},"epoch":{{"#bigint":"0"}},"lock":{{"#bigint":"0"}},
"generation":{{"#bigint":"0"}},"profile":{{"#bigint":"0"}},"challenge":{{"#bigint":"0"}}}}`

@(private)
NO_REQUEST :: `{{"stamp":` + EMPTY_STAMP + `,"nonce":{{"#bigint":"0"}},"chain":false,"materialized":false,"live":false}}`

@(private)
ITF_ROOT :: `{{"#meta":{{"format":"ITF","format-description":"trace format","source":"tests/deskproof/owner.qnt",
"status":"ok","description":"decoder control","timestamp":1}},"vars":["last","s"],"states":[%s]}}`

@(private)
ITF_ROW :: `{{"#meta":{{"index":%d}},"last":{{"op":"%s","arg":%s,"result":"%s","input":` + NO_REQUEST +
	`,"echoed":` + NO_REQUEST + `,"called":false}},"s":{{"stamp":` + EMPTY_STAMP +
	`,"ready":` + EMPTY_STAMP + `,"readyBytes":` + EMPTY_STAMP + `,"frozen":` + NO_REQUEST +
	`,"wire":` + NO_REQUEST + `,"claimed":` + NO_REQUEST + `,"pending":` + NO_REQUEST +
	`,"accepted":` + NO_REQUEST + `,"reply":` + NO_REQUEST + `,"ack":` + NO_REQUEST +
	`,"processBytes":` + NO_REQUEST + `,"hostAttached":false,"submittedAt":{{"#bigint":"0"}},"expired":false,
	"accepting":true,"physical":%t,"fault":false,"retired":false,"decoded":false}}}}`

@(private)
decode_control :: proc(data: string) -> bool {
	s := Site{"deskproof_owner_malformed_itf", 0}
	root, items := decode_root(s, transmute([]byte)data, context.allocator) or_return
	defer json.destroy_value(root, context.allocator)
	rows: [2]State
	if len(items) > len(rows) {return false}
	_, decoded := decode_rows(s, items, rows[:len(items)])
	return decoded
}

@(test)
deskproof_owner_malformed_itf :: proc(t: ^testing.T) {
	// Two complete rows include all nested request snapshots.
	buf: [5][8192]byte
	init := fmt.bprintf(buf[0][:], ITF_ROW, 0, "init", `{"#bigint":"0"}`, "None", true)
	suite := fmt.bprintf(buf[1][:], ITF_ROOT, init)
	testing.expect(t, decode_control(suite))
	second := fmt.bprintf(buf[2][:], ITF_ROW, 1, "probeLock", `{"#bigint":"2"}`, "Acquired", true)
	both := fmt.bprintf(buf[3][:], "%s,%s", init, second)
	two := fmt.bprintf(buf[4][:], ITF_ROOT, both)
	testing.expect(t, decode_control(two))

	for bad in ([?]string{
		`{"#bigint":"02"}`, `{"#bigint":"+2"}`, `{"#bigint":"-0"}`,
		`{"#bigint":"18446744073709551616"}`, `{"#bigint":"3"}`, `{"#bigint":"0"}`,
		`{"#bigint":"2","#bigint":"1"}`, `{"#bigint":"2","extra":0}`, `{"#bigint":2}`, `2`, `null`,
	}) {
		row := fmt.bprintf(buf[2][:], ITF_ROW, 1, "probeLock", bad, "Acquired", true)
		both = fmt.bprintf(buf[3][:], "%s,%s", init, row)
		two = fmt.bprintf(buf[4][:], ITF_ROOT, both)
		testing.expect(t, !decode_control(two), bad)
	}
	cases := [?]struct{index: int, op, result: string, physical: bool}{
		{2, "probeLock", "Acquired", true},
		{1, "ProbeLock", "Acquired", true},
		{1, "probeLock", "acquired", true},
		{1, "probeLock", "Acquired", false},
		{1, "reply", "Replied", true},
		{1, "init", "None", true},
	}
	for c in cases {
		arg := `{"#bigint":"0"}` if c.op == "reply" || c.op == "init" else `{"#bigint":"2"}`
		row := fmt.bprintf(buf[2][:], ITF_ROW, c.index, c.op, arg, c.result, c.physical)
		both = fmt.bprintf(buf[3][:], "%s,%s", init, row)
		two = fmt.bprintf(buf[4][:], ITF_ROOT, both)
		testing.expect(t, !decode_control(two))
	}
	for edit in ([?][2]string{
		{`"generation":{"#bigint":"0"}`, `"generation":{"#bigint":"4"}`},
		{`"generation":{"#bigint":"0"}`, `"generation":{"#bigint":"18446744073709551616"}`},
		{`"nonce":{"#bigint":"0"}`, `"nonce":{"#bigint":"2"}`},
		{`"processBytes":`, `"foreign":`},
		{`"called":false`, `"called":"false"`},
		{`"decoded":false`, `"decoded":false,"extra":0`},
		{`"fault":false,`, ``},
		{`"last","s"`, `"last","last"`},
		{`"status":"ok"`, `"status":"error"`},
	}) {
		bad, allocated := strings.replace(suite, edit[0], edit[1], 1)
		if !testing.expect(t, allocated) {return}
		defer delete(bad)
		testing.expect(t, !decode_control(bad))
	}

	for ending in ([?]string{"{}", "\x00", "#"}) {
		tail := fmt.bprintf(buf[4][:], "%s%s", suite, ending)
		testing.expect(t, !decode_control(tail))
	}
}

@(test)
deskproof_owner_projection_controls :: proc(t: ^testing.T) {
	s := Site{"deskproof_owner_projection_controls", 0}
	baseline := State{input = {.init, 0}, post = {stamp = {lock = 1}, accepting = true}}
	testing.expect(t, compare(s, baseline, baseline.effect, baseline.post))
	for field in 0 ..< 24 {
		s.step = field
		actual := baseline
		marker := Request{nonce = 1}
		switch field {
		case 0: actual.effect.result = .Held
		case 1: actual.effect.input = marker
		case 2: actual.effect.echoed = marker
		case 3: actual.effect.called = true
		case 4: actual.post.stamp.generation = 1
		case 5: actual.post.ready.lock = 1
		case 6: actual.post.frozen = marker
		case 7: actual.post.wire = marker
		case 8: actual.post.claimed = marker
		case 9: actual.post.pending = marker
		case 10: actual.post.accepted = marker
		case 11: actual.post.reply = marker
		case 12: actual.post.host_attached = true
		case 13: actual.post.submitted_at = 1
		case 14: actual.post.expired = true
		case 15: actual.post.accepting = false
		case 16: actual.post.physical = true
		case 17: actual.post.ready_bytes.lock = 1
		case 18: actual.post.ack = marker
		case 19: actual.post.fault = true
		case 20: actual.post.retired = true
		case 21: actual.post.process_bytes = marker
		case 22: actual.post.decoded = true
		case 23: actual.post.stamp.epoch = 1
		}
		testing.expect(t, !compare(s, baseline, actual.effect, actual.post))
	}
}
