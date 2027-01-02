// Public consumer of the RC3 settlement. It replays MonitorUsage.qnt traces
// through the production decision, recovery prepare, export, restore and
// inspect. Only inputs are fed. Expected values are only compared.
//
//   replay trace FILE.itf.json...
//   replay history MONITOR PAIR_ENTRY HOST_DIR
//   replay read STORE RUN_ID
package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import agent "../../../vendor/miko/agent"
import fr "../../../odin/flowrun"
import rc "../../../odin/recovery"
import rh "../../../odin/runhost"
import rs "../../../odin/runstate"
import st "../../../odin/runstore"
import sha "core:crypto/sha2"

START :: 1000

Rig :: struct {
	e, next, tmp: ^rc.Engine,
	image: []u8,
	sched: fr.Sched,
	active: [1]rs.Active,
	teardown: rc.Teardown,
	head, now, rid, ref, seq: u64,
	sent: [3]rc.Request,
}

identity :: proc() -> rs.Identity {
	return rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
}

key_of :: proc(k: int) -> rs.Key {
	return rs.Key{identity = identity(), ticket = {run_id = 7, serial = 1}, attempt = u64(k)}
}

rig_reserve :: proc(r: ^Rig, k: int) {
	t := fr.Ticket{run_id = 7, serial = 1}
	r.sched.used = 1
	r.sched.live[0], r.sched.live_n = t, 1
	r.active[0] = rs.Active{key = key_of(k), phase = .Reserved, reservation_revision = 2}
	r.seq = 0
}

rig_init :: proc(r: ^Rig) -> bool {
	r.e, r.next, r.tmp = new(rc.Engine), new(rc.Engine), new(rc.Engine)
	r.image = make([]u8, rc.IMAGE_MAX)
	layers: [4]rc.Layer
	layers[3].monitoring = .Enabled
	layers[3].check_s = {true, 2}
	layers[3].stall_s = {true, 10}
	layers[3].grace_s = {true, 5}
	layers[3].max_replacements = {true, 1}
	layers[3].strategy_set = true
	layers[3].strategy = .Rerun
	policy, status := rc.resolve_policy(layers)
	if status != .Ok {
		return false
	}
	header := rs.Header{identity = identity(), limit = 8, start_ms = START, deadline_ms = 1_000_000}
	r.now, r.head, r.rid, r.ref = START, 10, 100, 1000
	r.sched = fr.Sched{admitted = true, run_id = 7, limit = 8, phase = .Running}
	rig_reserve(r, 1)
	return rc.init(r.e, header, policy, key_of(1), r.head, r.now) == .Ok
}

rig_free :: proc(r: ^Rig) {
	free(r.e)
	free(r.next)
	free(r.tmp)
	delete(r.image)
}

rig_view :: proc(r: ^Rig) -> rc.View {
	return rc.View {
		identity = identity(), head_revision = r.head, route = 5, sched = &r.sched,
		active = r.active[:], teardown = r.teardown,
	}
}

rig_apply :: proc(r: ^Rig, req: rc.Request) -> rc.Result {
	view := rig_view(r)
	result := rc.prepare(r.e, r.next, r.e.revision, &view, {now_ms = r.now}, req)
	if result.committed {
		r.e^ = r.next^
		r.head += 1
	}
	return result
}

rig_id :: proc(r: ^Rig) -> u64 {
	r.rid += 1
	return r.rid
}

rig_launch :: proc(r: ^Rig, k: int) -> rc.Status {
	if k == 2 {
		rig_reserve(r, k)
	}
	key := key_of(k)
	id := rig_id(r)
	r.ref += 2
	req := rc.Request{id = id, op = .Claim, key = key, input_rev = 3, final_bytes = 10}
	req.auth = {
		request = id, key = key, input_rev = 3, route = 5, revision = r.head,
		grant_ref = r.ref, charge_ref = r.ref + 1, units = 1, limit = 8,
	}
	if result := rig_apply(r, req); result.status != .Applied {
		return result.status
	}
	r.seq += 1
	result := rig_apply(r, {id = rig_id(r), op = .Start, key = key, seq = r.seq})
	if result.status == .Applied {
		r.active[0].phase = .Dispatched
	}
	return result.status
}

// Export and restore the whole engine as a reopen would.
rig_reopen :: proc(r: ^Rig) -> bool {
	n, commit, ok := rc.export(r.e, r.image)
	if !ok {
		return false
	}
	head := r.e.head
	mem.zero(r.e, size_of(rc.Engine))
	return rc.restore(r.e, r.tmp, r.image[:n], {identity(), head, commit}) == .Ok
}

status_name :: proc(s: rc.Status) -> string {
	#partial switch s {
	case .Applied: return "applied"
	case .Idle: return "idle"
	case .Duplicate: return "duplicate"
	case .Conflict: return "conflict"
	case .Invalid: return "invalid"
	case .Stale_Key: return "stale"
	case .Late: return "late"
	}
	return "other"
}

// The adapter report that each model code stands for.
report_of :: proc(code: string) -> rh.Monitor_Report {
	if code == "beat" {
		return {} // stream traffic carries no terminal report
	}
	r := rh.Monitor_Report{snapshot = true, definite = true}
	value: f64
	switch code {
	case "missing": return r
	case "zero": value = 0
	case "a": value = 0.25
	case "b": value = 0.5
	case "big": value = 1.0e10
	case "bad": value = -1
	}
	r.usage = agent.Usage{present = {.Cost_USD}, cost_usd = value}
	return r
}

settle :: proc(r: ^Rig, k: int, code: string) -> string {
	cost, verdict := rh.monitor_usage_decide(report_of(code))
	switch verdict {
	case .Pending: return "pending"
	case .Bad_Cost: return "bad_cost"
	case .Missing_Report: return "missing_report"
	case .Settle:
	}
	req := rc.Request{id = rig_id(r), op = .Usage, key = key_of(k), cost = cost}
	result := rig_apply(r, req)
	if result.status == .Applied {
		r.sent[k] = req
	}
	return status_name(result.status)
}

perform :: proc(r: ^Rig, op: string, k: int, code: string) -> string {
	switch op {
	case "launch":
		return status_name(rig_launch(r, k))
	case "fence":
		r.now += 10_000
		result := rig_apply(r, {id = rig_id(r), op = .Tick})
		return result.effect.kind == .Stop_Attempt ? "applied" : status_name(result.status)
	case "confirm":
		r.teardown = {key = key_of(k), exited = true, joined = true, retired = true, effects = .None_Outstanding}
		return status_name(rig_apply(r, {id = rig_id(r), op = .Stop_Confirmed, key = key_of(k)}).status)
	case "finish":
		seq: u64 = 1
		for i in 0 ..< int(r.e.attempt_n) {
			if r.e.attempts[i].key == key_of(k) {
				seq = r.e.attempts[i].last_seq + 1
			}
		}
		return status_name(rig_apply(r, {id = rig_id(r), op = .Complete, key = key_of(k), seq = seq, outcome = .Success}).status)
	case "settle":
		return settle(r, k, code)
	case "resend":
		return status_name(rig_apply(r, r.sent[k]).status)
	case "reopen":
		return rig_reopen(r) ? "reopened" : "reopen_failed"
	}
	return "unknown_op"
}

number :: proc(v: json.Value) -> (u64, bool) {
	obj, ok := v.(json.Object)
	if !ok {
		return 0, false
	}
	text, sok := obj["#bigint"].(json.String)
	if !sok {
		return 0, false
	}
	return strconv.parse_u64(string(text))
}

attempt_matches :: proc(r: ^Rig, k: int, want: json.Object) -> (field: string, ok: bool) {
	phase, usage: string = "none", "pending"
	units: u64
	published := false
	for i in 0 ..< int(r.e.attempt_n) {
		a := &r.e.attempts[i]
		if a.key != key_of(k) {
			continue
		}
		#partial switch a.phase {
		case .Claimed: phase = "claimed"
		case .Started: phase = "started"
		case .Stopping: phase = "stopping"
		case .Fenced: phase = "fenced"
		case .Closed: phase = "done"
		}
		switch a.usage {
		case .Pending: usage = "pending"
		case .Unreported: usage = "unreported"
		case .Reported: usage = "reported"
		}
		units = a.units
		published = a.result == .Succeeded
	}
	wunits, uok := number(want["units"])
	wphase, _ := want["phase"].(json.String)
	wusage, _ := want["usage"].(json.String)
	wpub, pok := want["published"].(json.Boolean)
	if usage != string(wusage) {return "usage", false}
	if phase != string(wphase) {return "phase", false}
	if !uok || units != wunits {return "units", false}
	if !pok || published != bool(wpub) {return "published", false}
	return "", true
}

compare :: proc(r: ^Rig, state: json.Object, status: string) -> (field: string, ok: bool) {
	want_status, _ := state["status"].(json.String)
	if status != string(want_status) {return "status", false}
	rev, rok := number(state["revision"])
	if !rok || r.e.revision != rev {return "revision", false}
	for k in 1 ..= 2 {
		want, wok := state[k == 1 ? "a1" : "a2"].(json.Object)
		if !wok {return "attempt", false}
		if f, good := attempt_matches(r, k, want); !good {
			return f, false
		}
	}
	tot, tok := state["tot"].(json.Object)
	if !tok {return "tot", false}
	got := rc.inspect(r.e)
	t := got.totals
	names := [?]string{"launched", "pending", "unreported", "reported", "zero", "units", "allowance"}
	values := [?]u64 {
		u64(t.launches), u64(t.pending_n), u64(t.unreported_n), u64(t.reported_n), u64(t.zero_n), t.units,
		u64(got.allowance_used),
	}
	for name, i in names {
		v, vok := number(tot[name])
		if !vok || v != values[i] {return name, false}
	}
	complete, cok := tot["complete"].(json.Boolean)
	if !cok || bool(complete) != (t.launches > 0 && t.reported_n == t.launches) {return "complete", false}
	if t.overflow {return "overflow", false}
	return "", true
}

replay_trace :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.println("unreadable trace", path)
		return false
	}
	defer delete(data)
	root, jerr := json.parse(data, parse_integers = true)
	if jerr != .None {
		fmt.println("bad json", path)
		return false
	}
	defer json.destroy_value(root)
	top, tok := root.(json.Object)
	if !tok {
		return false
	}
	states, sok := top["states"].(json.Array)
	if !sok || len(states) == 0 {
		fmt.println("no states", path)
		return false
	}
	r: Rig
	if !rig_init(&r) {
		fmt.println("init failed")
		return false
	}
	defer rig_free(&r)
	for value, step in states {
		state, ok := value.(json.Object)
		if !ok {
			return false
		}
		inp, iok := state["inp"].(json.Object)
		if !iok {
			return false
		}
		op, _ := inp["op"].(json.String)
		code, _ := inp["code"].(json.String)
		k, kok := number(inp["k"])
		if !kok || k > 2 || (step == 0) != (op == "init") {
			fmt.println("malformed input at step", step)
			return false
		}
		status := "applied"
		if step > 0 {
			status = perform(&r, string(op), int(k), string(code))
		}
		if field, good := compare(&r, state, status); !good {
			fmt.println("mismatch step", step, "op", op, "field", field)
			return false
		}
	}
	return true
}

sha256 :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha.Context_256
	sha.init_256(&ctx)
	sha.update(&ctx, data)
	sha.final(&ctx, out[:])
	return
}

// Replay every settled receipt of a real selected image in reverse order twice.
// Nothing may change and no attempt may be added.
history :: proc(monitor_path, entry_path, host_dir: string) -> bool {
	manifest_bytes, merr := os.read_entire_file(monitor_path, context.allocator)
	entry_bytes, eerr := os.read_entire_file(entry_path, context.allocator)
	if merr != nil || eerr != nil {
		return false
	}
	defer delete(manifest_bytes)
	defer delete(entry_bytes)
	manifest, _, mok := st.monitor_decode(manifest_bytes)
	pair, _, pok := st.evidence_pair_decode(entry_bytes)
	if !mok || !pok {
		fmt.println("undecodable manifest or pair")
		return false
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s/i-", host_dir)
	for octet in pair.usage.image {
		fmt.sbprintf(&b, "%02x", octet)
	}
	image, ierr := os.read_entire_file(strings.to_string(b), context.allocator)
	if ierr != nil || sha256(image) != pair.usage.image {
		return false
	}
	defer delete(image)
	e, next, tmp := new(rc.Engine), new(rc.Engine), new(rc.Engine)
	out := make([]u8, rc.IMAGE_MAX)
	defer {
		free(e)
		free(next)
		free(tmp)
		delete(out)
	}
	if rc.restore(e, tmp, image, {manifest.identity, pair.usage.engine_head, pair.usage.image}) != .Ok {
		fmt.println("restore refused")
		return false
	}
	sent: [rc.MAX_ATTEMPTS]rc.Request
	n := 0
	high: u64
	for i in 0 ..< int(e.receipt_n) {
		high = max(high, e.receipts[i].id)
		if e.receipts[i].intent.op == .Usage && n < len(sent) {
			sent[n] = e.receipts[i].intent
			n += 1
		}
	}
	before := rc.inspect(e).totals
	if n != int(before.reported_n + before.unreported_n) || n == 0 {
		return false
	}
	view := rc.View{identity = manifest.identity, head_revision = e.head}
	sample := rs.Sample{now_ms = e.last_ms}
	for _ in 0 ..< 2 {
		#reverse for old in sent[:n] {
			fresh, changed, missing := old, old, old
			high += 1
			fresh.id = high
			high += 1
			changed.id = high
			changed.cost = {present = true, units = old.cost.units + 1}
			high += 1
			missing.id = high
			missing.cost = old.cost.present ? rc.Cost{} : rc.Cost{present = true}
			reused := old
			reused.cost = changed.cost
			cases := [?]rc.Request{old, fresh, changed, missing, reused}
			wants := [?]rc.Status{.Duplicate, .Idle, .Conflict, .Conflict, .Conflict}
			for req, i in cases {
				result := rc.prepare(e, next, e.revision, &view, sample, req)
				if result.status != wants[i] || result.committed {
					fmt.println("history case", i, "status", result.status)
					return false
				}
			}
		}
	}
	size, commit, ok := rc.export(e, out)
	if !ok || size != len(image) || commit != pair.usage.image {
		return false
	}
	fmt.println("history ok receipts", n, "launched", before.launches, "units", before.units)
	return true
}

read :: proc(store: string, run_id: u64) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	t, status := rh.monitor_usage(store, run_id, mem.tracking_allocator(&track))
	fmt.printfln(
		"status=%v launched=%d pending=%d unreported=%d reported=%d zero=%d units=%d complete=%v leaks=%d bad_frees=%d",
		status, t.launched, t.pending, t.unreported, t.reported, t.zero, t.units_nano, t.complete,
		len(track.allocation_map), len(track.bad_free_array),
	)
}

main :: proc() {
	args := os.args[1:]
	ok := false
	switch {
	case len(args) >= 2 && args[0] == "trace":
		ok = true
		for path in args[1:] {
			if !replay_trace(path) {
				fmt.println("failed", path)
				ok = false
				break
			}
		}
		if ok {
			fmt.println("replayed", len(args) - 1)
		}
	case len(args) == 4 && args[0] == "history":
		ok = history(args[1], args[2], args[3])
	case len(args) == 3 && args[0] == "read":
		if id, iok := strconv.parse_u64(args[2]); iok {
			read(args[1], id)
			ok = true
		}
	}
	if !ok {
		os.exit(1)
	}
}
