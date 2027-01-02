package root_result_native

// Step by step replay of Quint ITF traces from init onward through the public
// production decision. RR_ITF_LIST names a file holding one trace path per
// line. Every operation is rebuilt from the recorded inputs only. After each
// state the production phase, authorization, emitted byte count, writer call
// count and store write count must equal the model variables. A missing list
// or too few traces fails. The named witnesses must all be present.

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import rr "../../../odin/rootresult"

MIN_TRACES :: 11

WITNESSES :: [?]string{
	"literal_run", "agent_run", "maximum_run", "empty_run", "stale_head_run", "failed_run",
	"child_substitution_run", "digest_mismatch_run", "length_mismatch_run", "oversized_run", "late_denial_run",
}

Counter :: struct {
	calls, bytes: int,
}

count_write :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Counter)(ctx)
	c.calls += 1
	c.bytes += len(data)
	return true
}

itf_int :: proc(v: json.Value) -> (n: i64, ok: bool) {
	#partial switch x in v {
	case json.Integer:
		return x, true
	case json.Float:
		return i64(x), true
	case json.Object:
		if big, has := x["#bigint"]; has {
			s, is_str := big.(json.String)
			if !is_str || len(s) == 0 || len(s) > 18 {return 0, false}
			acc: i64
			for ch in transmute([]u8)s {
				if ch < '0' || ch > '9' {return 0, false}
				acc = acc * 10 + i64(ch - '0')
			}
			return acc, true
		}
	}
	return 0, false
}

// The consumer's own state. It never reads a model output to decide.
Machine :: struct {
	phase:     string,
	ev:        rr.Evidence,
	digest_ok: bool,
	declared:  int,
	candidate: []u8,
	decision:  rr.Decision,
	sink:      Counter,
}

make_candidate :: proc(m: ^Machine, n: int) {
	delete(m.candidate)
	m.candidate = make([]u8, n)
	for i in 0 ..< n {m.candidate[i] = u8(i % 251)}
	m.ev.declared.size = u32(m.declared)
	m.ev.declared.hash = rr.digest(m.candidate)
	if !m.digest_ok {m.ev.declared.hash[0] ~= 0x5a}
}

replay_trace :: proc(t: ^testing.T, name: string, data: []u8) {
	root, err := json.parse(data, .JSON, false, context.allocator)
	if !testing.expectf(t, err == nil, "%s: parse %v", name, err) {return}
	defer json.destroy_value(root)
	obj, is_obj := root.(json.Object)
	if !testing.expectf(t, is_obj, "%s: not an object", name) {return}
	states, is_arr := obj["states"].(json.Array)
	if !testing.expectf(t, is_arr && len(states) > 0, "%s: no states", name) {return}

	m := Machine{}
	defer delete(m.candidate)
	for sv, i in states {
		st, ok := sv.(json.Object)
		if !testing.expectf(t, ok, "%s[%d]: state shape", name, i) {return}
		op, op_ok := st["op"].(json.String)
		if !op_ok {
			// A rejected `.fail()` step leaves its variables unset. It is the
			// refused transition and must be last.
			testing.expectf(t, i > 0 && i == len(states) - 1, "%s[%d]: op", name, i)
			return
		}
		if (i == 0) != (op == "init") {
			testing.expectf(t, false, "%s[%d]: init only at the first state", name, i)
			return
		}
		a, a_ok := st["in_a"].(json.Boolean)
		b, b_ok := st["in_b"].(json.Boolean)
		c, c_ok := st["in_c"].(json.Boolean)
		n, n_ok := itf_int(st["in_n"])
		testing.expectf(t, a_ok && b_ok && c_ok && n_ok && n >= 0 && n <= 1 << 20, "%s[%d]: inputs", name, i)
		switch op {
		case "init":
			delete(m.candidate)
			m = {}
			m.phase = "init"
		case "pin":
			m.phase = "pinned"
		case "confirm":
			m.ev.confirmed = a
			m.phase = "confirmed"
		case "replay":
			m.ev.succeeded = a
			m.ev.present = b
			m.digest_ok = c
			m.declared = int(n)
			m.phase = "replayed"
		case "stage":
			make_candidate(&m, int(n))
			m.ev.final_ok = true
			m.phase = "staged"
		case "invalidate":
			m.ev.final_ok = false
		case "finish":
			m.decision = rr.decide(m.ev, m.candidate)
			m.phase = "finished"
		case "emit":
			// The consumer enters emit only after finish, as the host does.
			testing.expectf(t, m.phase == "finished", "%s[%d]: emit before finish", name, i)
			m.sink = {}
			rr.emit(m.ev, m.candidate, count_write, &m.sink)
			m.phase = "emitted"
		case:
			testing.expectf(t, false, "%s[%d]: unknown op %s", name, i, op)
			return
		}
		want_phase, p_ok := st["phase"].(json.String)
		testing.expectf(t, p_ok && string(want_phase) == m.phase, "%s[%d]: phase %s want %s", name, i, m.phase, want_phase)
		authorized, au_ok := st["authorized"].(json.Boolean)
		testing.expectf(t, au_ok, "%s[%d]: authorized var", name, i)
		got_auth := m.decision.authorized if m.phase == "finished" || m.phase == "emitted" else false
		testing.expectf(t, bool(authorized) == got_auth, "%s[%d]: authorized %v want %v", name, i, got_auth, bool(authorized))
		emitted, e_ok := itf_int(st["emitted"])
		calls, k_ok := itf_int(st["calls"])
		writes, w_ok := itf_int(st["writes"])
		testing.expectf(t, e_ok && k_ok && w_ok, "%s[%d]: counters", name, i)
		got_emitted, got_calls := 0, 0
		if m.phase == "emitted" {got_emitted, got_calls = m.sink.bytes, m.sink.calls}
		testing.expectf(t, int(emitted) == got_emitted, "%s[%d]: emitted %d want %d", name, i, got_emitted, emitted)
		testing.expectf(t, int(calls) == got_calls, "%s[%d]: writer calls %d want %d", name, i, got_calls, calls)
		testing.expectf(t, writes == 0, "%s[%d]: model wrote the store", name, i)
	}
}

@(test)
itf_traces_replay_production :: proc(t: ^testing.T) {
	list_path := os.get_env("RR_ITF_LIST", context.allocator)
	defer delete(list_path)
	if !testing.expect(t, len(list_path) > 0, "RR_ITF_LIST is required") {return}
	listing, lerr := os.read_entire_file(list_path, context.allocator)
	if !testing.expectf(t, lerr == nil, "read list %v", lerr) {return}
	defer delete(listing)
	replayed := 0
	seen: [len(WITNESSES)]bool
	text := string(listing)
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 {continue}
		data, rerr := os.read_entire_file(line, context.allocator)
		if !testing.expectf(t, rerr == nil, "read %s", line) {continue}
		replay_trace(t, line, data)
		delete(data)
		replayed += 1
		for w, k in WITNESSES {
			if strings.contains(line, w) {seen[k] = true}
		}
	}
	testing.expectf(t, replayed >= MIN_TRACES, "replayed %d traces, want at least %d", replayed, MIN_TRACES)
	for w, k in WITNESSES {
		testing.expectf(t, seen[k], "witness %s was not replayed", w)
	}
}
