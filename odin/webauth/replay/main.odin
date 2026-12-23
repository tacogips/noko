package main

// ITF replay of odin/webauth/model.qnt through the public pure decisions. The
// harness holds only the facts a store would hold. Expected fields are compared
// and never written into the state. Usage: replay TRACE...

import wa ".."
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"

POLICY :: wa.Policy {
	ceremony_ttl_ns       = 3,
	session_ttl_ns        = 100,
	start_window_ns       = 5,
	max_pending           = 1,
	max_starts_per_minute = 3,
	max_sessions          = 2,
}

Run :: struct {
	runtime:                   wa.Runtime,
	clock:                     i64,
	ids:                       [2]wa.Ceremony_Id,
	issued:                    u8,
	sessions:                  int,
	enrolled, revoked, enabled: bool,
	sign_count:                u32,
	outcome:                   string,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(value: json.Value) -> int {
	#partial switch v in value {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			number, parsed := strconv.parse_int(digits)
			if parsed {return number}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer")
}

text :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key].(json.String)
	if !ok {fail("DECODE string", key)}
	return v
}

flag :: proc(obj: json.Object, key: string) -> bool {
	v, ok := obj[key].(json.Boolean)
	if !ok {fail("DECODE boolean", key)}
	return v
}

outcome_of :: proc(err: wa.Error) -> string {
	#partial switch err {
	case .None:
		return "ok"
	case .Expired:
		return "expired"
	case .Invalid_Request:
		return "invalid"
	case .Capacity:
		return "capacity"
	case .Unauthorized:
		return "unauthorized"
	}
	return "unexpected"
}

start :: proc(run: ^Run, slot: int, kind: wa.Ceremony_Kind) {
	admitted := wa.admit_start(&run.runtime, run.clock)
	if admitted != .None {
		run.outcome = outcome_of(admitted)
		return
	}
	run.issued += 1
	secret: [32]u8
	secret[0] = run.issued
	id: wa.Ceremony_Id
	_, _ = wa.base64url_encode(id[:], secret[:])
	run.ids[slot] = id
	begun: wa.Error
	if kind == .Registration {
		begun = wa.begin_registration(&run.runtime, id, {}, {}, {}, run.clock)
	} else {
		begun = wa.begin_login(&run.runtime, id, {}, run.clock)
	}
	run.outcome = outcome_of(begun)
}

subject :: proc(run: ^Run) -> wa.Error {
	return wa.subject_admit_decision(true, run.enabled, run.enrolled, run.revoked)
}

finish :: proc(run: ^Run, slot: int, kind: wa.Ceremony_Kind, incoming: u32) {
	id := run.ids[slot]
	_, taken := wa.take_ceremony(&run.runtime, string(id[:]), kind, run.clock)
	if taken != .None {
		run.outcome = outcome_of(taken)
		return
	}
	if capacity := wa.session_admit_decision(run.sessions, run.runtime.policy.max_sessions); capacity != .None {
		run.outcome = outcome_of(capacity)
		return
	}
	if kind == .Registration {
		if !run.enabled {
			run.outcome = "unauthorized"
			return
		}
		run.enrolled, run.revoked, run.sign_count = true, false, 0
	} else {
		if subject(run) != .None || !wa.sign_count_admit(run.sign_count, incoming, false, false) {
			run.outcome = "unauthorized"
			return
		}
		run.sign_count = incoming
	}
	run.sessions += 1
	run.outcome = "ok"
}

step :: proc(run: ^Run, want: json.Object) {
	slot := integer(want["slot"])
	incoming := integer(want["incoming"])
	if slot < 0 || slot > 1 || incoming < 0 || incoming > 100 {fail("DECODE range")}
	switch text(want, "op") {
	case "startRegistration":
		start(run, slot, .Registration)
	case "startLogin":
		start(run, slot, .Login)
	case "finishRegistration":
		finish(run, slot, .Registration, 0)
	case "finishLogin":
		finish(run, slot, .Login, u32(incoming))
	case "advanceClock":
		run.clock += 1
		run.outcome = "ok"
	case "revokeCredential":
		run.outcome = "ok" if run.enrolled else "missing"
		if run.enrolled {run.revoked = true}
	case "revokeUser":
		run.enabled = false
		run.outcome = "ok"
	case "checkStatus":
		if run.sessions == 0 {
			run.outcome = "signedOut"
		} else if subject(run) == .None {
			run.outcome = "ok"
		} else {
			run.sessions = 0
			run.outcome = "unauthorized"
		}
	case "logoutSession":
		run.sessions = max(run.sessions - 1, 0)
		run.outcome = "ok"
	case:
		fail("DECODE op")
	}
}

pending_kind :: proc(run: ^Run, slot: int) -> string {
	for item in run.runtime.pending {
		if item.id == run.ids[slot] {
			return "registration" if item.kind == .Registration else "login"
		}
	}
	return "none"
}

starts_match :: proc(run: ^Run, value: json.Value) -> bool {
	want, ok := value.(json.Array)
	if !ok {fail("DECODE starts")}
	if len(want) != len(run.runtime.starts) {return false}
	expected := make([]i64, len(want), context.temp_allocator)
	for entry, i in want {expected[i] = i64(integer(entry))}
	mine := slice.clone(run.runtime.starts[:], context.temp_allocator)
	slice.sort(expected)
	slice.sort(mine)
	return slice.equal(expected, mine)
}

compare :: proc(run: ^Run, want: json.Object, path: string, row: int) {
	same :=
		run.clock == i64(integer(want["clock"])) &&
		pending_kind(run, 0) == text(want, "kindA") &&
		pending_kind(run, 1) == text(want, "kindB") &&
		starts_match(run, want["starts"]) &&
		run.sessions == integer(want["sessions"]) &&
		run.enrolled == flag(want, "enrolled") &&
		run.revoked == flag(want, "revoked") &&
		run.enabled == flag(want, "userActive") &&
		int(run.sign_count) == integer(want["signCount"]) &&
		run.outcome == text(want, "outcome")
	if !same {
		fmt.eprintfln("MISMATCH %s row %d: outcome=%s sessions=%d clock=%d", path, row, run.outcome, run.sessions, run.clock)
		os.exit(1)
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	root, is_object := value.(json.Object)
	if !is_object {fail("DECODE trace", path)}
	states, ok := root["states"].(json.Array)
	if !ok || len(states) < 2 {fail("DECODE states", path)}
	run := Run{enabled = true, outcome = "ok"}
	wa.runtime_init(&run.runtime, POLICY)
	defer wa.runtime_destroy(&run.runtime)
	for state, row in states {
		fields, fields_ok := state.(json.Object)
		if !fields_ok {fail("DECODE state", path)}
		if row > 0 {step(&run, fields)}
		compare(&run, fields, path, row)
		free_all(context.temp_allocator)
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE...")}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
