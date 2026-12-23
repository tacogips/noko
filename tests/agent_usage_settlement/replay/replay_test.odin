package agent_usage_settlement_replay

// Step by step replay of Settlement.qnt ITF traces from init onward. Only the
// decoded operation inputs drive production binding, settlement, summary,
// projection and rendering. The decoded model state is the expected side.
// ASU_TRACES names a file holding one trace path per line.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import au "../../../odin/agentusage"
import agent "../../../vendor/miko/agent"

RUN :: u64(1)
COST_UNIT :: u64(250000000)

Entry :: struct {
	label:     string,
	vendor:    agent.Vendor,
	provider:  au.Provider,
	filter:    au.Filter,
	transport: au.Transport,
}

// Independent expectation table of the fourteen vendors.
ENTRIES := [14]Entry {
	{"claude", .ClaudeCode, .Claude_Code, .Claude_Code, .Claude_Stream},
	{"codex", .Codex, .Codex, .Codex, .Codex_App_Server},
	{"antigravity", .Antigravity, .Antigravity, .Antigravity, .Acp},
	{"pi-rpc", .PiRpc, .Pi_Rpc, .Pi_Rpc, .Pi_Rpc},
	{"cursor-acp", .CursorAcp, .Cursor_Acp, .Cursor_Acp, .Acp},
	{"kiro-acp", .KiroAcp, .Kiro_Acp, .Kiro_Acp, .Acp},
	{"opencode-acp", .OpenCodeAcp, .Open_Code_Acp, .Open_Code_Acp, .Acp},
	{"muse-acp", .MuseAcp, .Muse_Acp, .Muse_Acp, .Acp},
	{"cursor", .Cursor, .Cursor, .Cursor, .Cursor_Cli},
	{"cursor-api", .CursorApi, .Cursor_Api, .Cursor_Api, .Http},
	{"openai", .OpenAi, .Open_Ai, .Open_Ai, .Http},
	{"anthropic", .Anthropic, .Anthropic, .Anthropic, .Http},
	{"gemini", .Gemini, .Gemini, .Gemini, .Http},
	{"openrouter", .OpenRouter, .Open_Router, .Open_Router, .Http},
}

// Indexed by au.Add_Field.
MEASURES := [au.ADD_COUNT]string{"input", "output", "cached", "total", "reasoning", "cost"}

entry_of :: proc(label: string) -> (Entry, int, bool) {
	for e, i in ENTRIES {
		if e.label == label {
			return e, i, true
		}
	}
	return {}, 0, false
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

text_of :: proc(v: json.Value) -> string {
	s, _ := v.(json.String)
	return s
}

pairs_of :: proc(v: json.Value) -> json.Array {
	o, _ := v.(json.Object)
	a, _ := o["#map"].(json.Array)
	return a
}

lookup :: proc(v: json.Value, key: string) -> json.Value {
	for p in pairs_of(v) {
		pair, ok := p.(json.Array)
		if ok && len(pair) == 2 && text_of(pair[0]) == key {
			return pair[1]
		}
	}
	return nil
}

// The present set of one sample as measure and gauge names.
names_of :: proc(v: json.Value) -> (mask: bit_set[agent.Usage_Field], ok: bool) {
	o := v.(json.Object) or_return
	items := o["#set"].(json.Array) or_return
	for item in items {
		switch text_of(item) {
		case "input":        mask += {.Input}
		case "output":       mask += {.Output}
		case "cached":       mask += {.Cached_Input}
		case "total":        mask += {.Total}
		case "reasoning":    mask += {.Reasoning_Output}
		case "cost":         mask += {.Cost_USD}
		case "context_used": mask += {.Context_Used}
		case "window":       mask += {.Context_Window}
		case:
			return {}, false
		}
	}
	return mask, true
}

usage_of :: proc(mask: bit_set[agent.Usage_Field], value: u64, bad: bool) -> agent.Usage {
	u := agent.Usage{present = mask}
	if .Input in mask { u.input_tokens = value }
	if .Output in mask { u.output_tokens = value }
	if .Cached_Input in mask { u.cached_input_tokens = value }
	if .Total in mask { u.total_tokens = value }
	if .Reasoning_Output in mask { u.reasoning_output_tokens = value }
	if .Context_Used in mask { u.context_used = value }
	if .Context_Window in mask { u.context_window = value }
	if .Cost_USD in mask { u.cost_usd = f64(value) / 4 }
	if bad {
		u.present += {.Cost_USD}
		u.cost_usd = -1
	}
	return u
}

// The expected line, built here from the model slot.
expected_line :: proc(label, shape: string, serial: i64, mask: bit_set[agent.Usage_Field], value: u64) -> string {
	b := strings.builder_make(context.temp_allocator)
	part :: proc(b: ^strings.Builder, name: string, known: bool, v: u64) {
		if known {
			fmt.sbprintf(b, " %s=%d", name, v)
		} else {
			fmt.sbprintf(b, " %s=?", name)
		}
	}
	fmt.sbprintf(&b, "noko: %s usage", label)
	if shape == "serial" {
		fmt.sbprintf(&b, " serial=%d", serial)
	}
	part(&b, "input", .Input in mask, value)
	part(&b, "output", .Output in mask, value)
	part(&b, "cached", .Cached_Input in mask, value)
	part(&b, "total", .Total in mask, value)
	part(&b, "reasoning", .Reasoning_Output in mask, value)
	if shape == "standalone" {
		part(&b, "context_used", .Context_Used in mask, value)
	}
	part(&b, "window", .Context_Window in mask, value)
	if .Cost_USD in mask {
		nano := value * COST_UNIT
		fmt.sbprintf(&b, " cost_usd=%d.%09d", nano / au.NANO_SCALE, nano % au.NANO_SCALE)
	} else {
		fmt.sbprintf(&b, " cost_usd=?")
	}
	return strings.to_string(b)
}

require :: proc(t: ^testing.T, ok: bool, tag, name: string, step: int) -> bool {
	testing.expectf(t, ok, "settlement mismatch %s at %s[%d]", tag, name, step)
	return ok
}

compare_slots :: proc(t: ^testing.T, l: ^au.Ledger, slots: json.Value, name: string, i: int) -> bool {
	pairs := pairs_of(slots)
	require(t, len(pairs) > 0, "decode.slots", name, i) or_return
	for p in pairs {
		pair := p.(json.Array) or_else nil
		require(t, len(pair) == 2, "decode.slot", name, i) or_return
		serial, ok := itf_int(pair[0])
		slot, is_obj := pair[1].(json.Object)
		require(t, ok && is_obj, "decode.slot", name, i) or_return
		snap, st := au.snapshot(l, u32(serial))
		require(t, st == .Applied, "slot.status", name, i) or_return
		phase := text_of(slot["phase"])
		want := au.Phase.Empty
		if phase == "open" { want = .Open }
		if phase == "sealed" { want = .Sealed }
		require(t, snap.phase == want, "slot.phase", name, i) or_return
		if want == .Empty {
			continue
		}
		e, index, known := entry_of(text_of(slot["vendor"]))
		mask, m_ok := names_of(slot["present"])
		value, v_ok := itf_int(slot["value"])
		require(t, known && m_ok && v_ok, "decode.slot", name, i) or_return
		require(t, snap.key.provider == e.provider, "slot.provider", name, i) or_return
		require(t, snap.key.transport == e.transport, "slot.transport", name, i) or_return
		require(t, snap.key.run == RUN && i64(snap.key.serial) == serial && snap.key.route_id == u64(index) + 1, "slot.key", name, i) or_return
		require(t, snap.cur.present == mask, "slot.mask", name, i) or_return
		for f in au.Add_Field {
			got, present := au.add_value(snap.cur, f)
			if present {
				scale := COST_UNIT if f == .Cost else u64(1)
				require(t, got == u64(value) * scale, "slot.value", name, i) or_return
			}
		}
		if .Context_Used in mask {
			require(t, snap.cur.context_used == u64(value), "slot.gauge", name, i) or_return
		}
		if .Context_Window in mask {
			require(t, snap.cur.context_window == u64(value), "slot.gauge", name, i) or_return
		}
	}
	return true
}

compare_view :: proc(t: ^testing.T, l: ^au.Ledger, filter: au.Filter, view: json.Value, name: string, i: int) -> bool {
	o, is_obj := view.(json.Object)
	require(t, is_obj, "decode.view", name, i) or_return
	sum, st := au.summary(l, filter)
	require(t, fmt.tprintf("%v", st) == text_of(o["status"]), "view.status", name, i) or_return
	sealed, s_ok := itf_int(o["sealed"])
	pending, p_ok := itf_int(o["pending"])
	require(t, s_ok && p_ok, "decode.view", name, i) or_return
	require(t, i64(sum.sealed) == sealed, "view.sealed", name, i) or_return
	require(t, i64(sum.pending) == pending, "view.pending", name, i) or_return
	values := au.project_values(sum)
	for measure, f in MEASURES {
		known, k_ok := itf_int(lookup(o["known"], measure))
		total, t_ok := itf_int(lookup(o["total"], measure))
		amount, a_ok := itf_int(lookup(o["sum"], measure))
		complete, c_ok := lookup(o["complete"], measure).(json.Boolean)
		require(t, k_ok && t_ok && a_ok && c_ok, "decode.view", name, i) or_return
		scale := COST_UNIT if au.Add_Field(f) == .Cost else u64(1)
		require(t, i64(sum.fields[f].known_intervals) == known, "view.known", name, i) or_return
		require(t, i64(sum.fields[f].total_intervals) == total, "view.total", name, i) or_return
		require(t, sum.fields[f].sum == u128(u64(amount) * scale), "view.sum", name, i) or_return
		require(t, values[f].known == bool(complete), "view.complete", name, i) or_return
	}
	return true
}

replay_state :: proc(t: ^testing.T, l: ^au.Ledger, st: json.Object, name: string, i: int) -> bool {
	kind := text_of(st["opKind"])
	require(t, (i == 0) == (kind == "init"), "decode.init", name, i) or_return
	serial, s_ok := itf_int(st["opSerial"])
	value, v_ok := itf_int(st["opValue"])
	mask, m_ok := names_of(st["opPresent"])
	bad, b_ok := st["opBad"].(json.Boolean)
	require(t, s_ok && v_ok && m_ok && b_ok, "decode.inputs", name, i) or_return
	arg := text_of(st["opArg"])
	e, index, _ := entry_of(text_of(st["opVendor"]))
	usage := usage_of(mask, u64(value), bool(bad))
	filter := au.Filter.All
	got := "Unbound"

	switch kind {
	case "init":
		l^ = {}
		got = fmt.tprintf("%v", au.init(l, RUN))
	case "settle", "redeliver", "stale", "mismatch":
		key, bound := au.bind(e.vendor, RUN, u64(index) + 1, {serial = u32(serial)})
		if bound {
			switch kind {
			case "settle":
				got = fmt.tprintf("%v", au.settle_success(l, key, usage))
			case "redeliver":
				rc := au.Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = usage}
				got = fmt.tprintf("%v", au.finish(l, key, rc))
			case "stale":
				require(t, au.reserve(l, key) == .Applied, "stale.reserve", name, i) or_return
				ev := au.Event{sequence = 1, epoch = 1, kind = .Replace, usage = usage}
				require(t, au.observe(l, key, ev) == .Applied, "stale.observe", name, i) or_return
				rc := au.Receipt{sequence = 0, epoch = 1, disposition = .Success, mode = .Replace, usage = usage}
				got = fmt.tprintf("%v", au.finish(l, key, rc))
			case "mismatch":
				switch arg {
				case "claude-stream":    key.transport = .Claude_Stream
				case "codex-app-server": key.transport = .Codex_App_Server
				case "acp":              key.transport = .Acp
				case "pi-rpc":           key.transport = .Pi_Rpc
				case "cursor-cli":       key.transport = .Cursor_Cli
				case "http":             key.transport = .Http
				case:
					key.transport = .Invalid
				}
				got = fmt.tprintf("%v", au.reserve(l, key))
			}
		}
	case "query":
		if arg != "All" {
			q, _, known := entry_of(arg)
			filter = q.filter if known else au.Filter.Invalid
			if arg == "Bad" {
				filter = transmute(au.Filter)u8(255)
			}
		}
		_, status := au.summary(l, filter)
		got = fmt.tprintf("%v", status)
	case "show":
		buf: [au.MAX_LINE]u8
		line, status := au.render(buf[:], l, u32(serial))
		got = fmt.tprintf("%v", status)
		if status == .Applied {
			found := false
			for p in pairs_of(st["slots"]) {
				pair := p.(json.Array) or_else nil
				if len(pair) != 2 { continue }
				at, ok := itf_int(pair[0])
				if !ok || at != serial { continue }
				slot, is_obj := pair[1].(json.Object)
				require(t, is_obj, "decode.slot", name, i) or_return
				shown, _, known := entry_of(text_of(slot["vendor"]))
				shown_mask, mask_ok := names_of(slot["present"])
				shown_value, value_ok := itf_int(slot["value"])
				require(t, known && mask_ok && value_ok, "decode.slot", name, i) or_return
				want := expected_line(shown.label, text_of(st["shape"]), serial, shown_mask, u64(shown_value))
				require(t, line == want, "line", name, i) or_return
				found = true
			}
			require(t, found, "line.slot", name, i) or_return
		}
	case:
		require(t, false, "decode.op", name, i) or_return
	}

	require(t, got == text_of(st["outcome"]), "status", name, i) or_return
	compare_slots(t, l, st["slots"], name, i) or_return
	return compare_view(t, l, filter, st["view"], name, i)
}

replay_trace :: proc(t: ^testing.T, name: string, data: []u8) {
	root, err := json.parse(data, .JSON, false, context.allocator)
	if !testing.expectf(t, err == nil, "%s: parse %v", name, err) { return }
	defer json.destroy_value(root)
	obj, is_obj := root.(json.Object)
	if !testing.expectf(t, is_obj, "%s: not an object", name) { return }
	states, is_arr := obj["states"].(json.Array)
	if !testing.expectf(t, is_arr && len(states) > 1, "%s: no steps", name) { return }

	l := new(au.Ledger)
	defer free(l)
	for sv, i in states {
		st, ok := sv.(json.Object)
		if !testing.expectf(t, ok, "%s[%d]: state shape", name, i) { return }
		if !replay_state(t, l, st, name, i) { return }
		free_all(context.temp_allocator)
	}
}

@(test)
traces_replay_production :: proc(t: ^testing.T) {
	list_path := os.get_env("ASU_TRACES", context.allocator)
	defer delete(list_path)
	if !testing.expect(t, len(list_path) > 0, "ASU_TRACES is required") { return }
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
	testing.expect(t, replayed > 0, "no traces replayed")
}
