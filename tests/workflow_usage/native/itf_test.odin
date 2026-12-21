#+build darwin
package workflow_usage_native

// Step by step replay of Quint ITF traces from init onward. The directory
// comes from WFU_ITF_DIR, written by `quint test --out-itf` in the verify
// task. WFU_ITF_LIST names a file holding one trace path per line. Each model operation drives the public production decisions
// (usage_collect and settle). After every state the production totals must
// equal the model variables. A missing directory or a short trace set fails.

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import agent "../../../vendor/miko/agent"
import fr "../../../odin/flowrun"
import fu "../../../odin/flowusage"

MIN_TRACES :: 11

itf_int :: proc(v: json.Value) -> (n: i64, ok: bool) {
	#partial switch x in v {
	case json.Integer:
		return x, true
	case json.Float:
		return i64(x), true
	case json.Object:
		if big, has := x["#bigint"]; has {
			s, is_str := big.(json.String)
			if !is_str || len(s) == 0 || len(s) > 18 { return 0, false }
			acc: i64
			for ch in transmute([]u8)s {
				if ch < '0' || ch > '9' { return 0, false }
				acc = acc * 10 + i64(ch - '0')
			}
			return acc, true
		}
	}
	return 0, false
}

replay_trace :: proc(t: ^testing.T, name: string, data: []u8) {
	root, err := json.parse(data, .JSON, false, context.allocator)
	if !testing.expectf(t, err == nil, "%s: parse %v", name, err) { return }
	defer json.destroy_value(root)
	obj, is_obj := root.(json.Object)
	if !testing.expectf(t, is_obj, "%s: not an object", name) { return }
	states, is_arr := obj["states"].(json.Array)
	if !testing.expectf(t, is_arr && len(states) > 0, "%s: no states", name) { return }

	c := new(fr.Usage_Collector)
	defer free(c)
	published_seen := false
	for sv, i in states {
		st, ok := sv.(json.Object)
		if !testing.expectf(t, ok, "%s[%d]: state shape", name, i) { return }
		op, op_ok := st["op"].(json.String)
		if !op_ok {
			// A rejected `.fail()` step leaves its variables unset. It is
			// the terminal marker of a refused transition and must be last.
			testing.expectf(t, i > 0 && i == len(states) - 1, "%s[%d]: op", name, i)
			return
		}
		serial, s_ok := itf_int(st["in_serial"])
		value, v_ok := itf_int(st["in_value"])
		present, p_ok := st["in_present"].(json.Boolean)
		testing.expectf(t, s_ok && v_ok && p_ok, "%s[%d]: inputs", name, i)
		if (i == 0) != (op == "init") {
			testing.expectf(t, false, "%s[%d]: init only at the first state", name, i)
			return
		}
		switch op {
		case "init":
			c^ = {}
		case "accept":
			u := agent.Usage{}
			if present {
				u.present = {.Input}
				u.input_tokens = u64(value)
			}
			ticket := tk(u32(serial))
			fr.usage_collect(c, RUN, ticket, snap(ticket, u), false)
		case "duplicate":
			if serial < 1 || serial > fr.MAX_BUDGET {
				testing.expectf(t, false, "%s[%d]: duplicate serial", name, i)
				return
			}
			row := c.rows[serial - 1]
			fr.usage_collect(c, RUN, row.ticket, row, false)
		case "stop", "publish":
		case:
			testing.expectf(t, false, "%s[%d]: unknown op %s", name, i, op)
			return
		}
		testing.expectf(t, !c.failed, "%s[%d]: production latched a defect", name, i)

		attempts, a_ok := itf_int(st["attempts"])
		known, k_ok := itf_int(st["known"])
		sum, m_ok := itf_int(st["sum"])
		testing.expectf(t, a_ok && k_ok && m_ok, "%s[%d]: counters", name, i)
		totals, code := fu.settle(c, RUN, context.allocator)
		testing.expectf(t, code == fr.Code.None, "%s[%d]: settle %v", name, i, code)
		testing.expectf(t, i64(totals.attempts) == attempts, "%s[%d]: attempts %d want %d", name, i, totals.attempts, attempts)
		want_known := attempts > 0 && known == attempts
		testing.expectf(t, totals.input.known == want_known, "%s[%d]: known %v want %v", name, i, totals.input.known, want_known)
		if want_known {
			testing.expectf(t, totals.input.sum == u128(sum), "%s[%d]: sum %d want %d", name, i, totals.input.sum, sum)
		}
		// Every other field is never reported by this model.
		testing.expectf(t, !totals.output.known && !totals.total.known && !totals.cost_nano.known, "%s[%d]: invented field", name, i)
		if pub, has := st["published"].(json.Boolean); has && pub {
			published_seen = true
		}
	}
	_ = published_seen
}

@(test)
itf_traces_replay_production :: proc(t: ^testing.T) {
	list_path := os.get_env("WFU_ITF_LIST", context.allocator)
	defer delete(list_path)
	if !testing.expect(t, len(list_path) > 0, "WFU_ITF_LIST is required") { return }
	listing, lerr := os.read_entire_file(list_path, context.allocator)
	if !testing.expectf(t, lerr == nil, "read list %v", lerr) { return }
	defer delete(listing)
	replayed := 0
	text := string(listing)
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 { continue }
		data, rerr := os.read_entire_file(line, context.allocator)
		if !testing.expectf(t, rerr == nil, "read %s", line) { continue }
		replay_trace(t, line, data)
		delete(data)
		replayed += 1
	}
	testing.expectf(t, replayed >= MIN_TRACES, "replayed %d traces, want at least %d", replayed, MIN_TRACES)
}
