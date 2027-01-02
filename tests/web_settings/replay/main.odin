package main

// ITF replay for odin/websettings/model.qnt. Every row decodes its call from
// `inp` and drives the production route gate, request parsers and Hako store,
// then compares the code and the whole stored state.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import lw "../../../odin/localweb"
import ws "../../../odin/websettings"
import wsl "../../../odin/websettings/local"

PORT :: 4000
TOKEN :: "synthetic-replay-token"

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(obj: json.Object, key: string) -> int {
	#partial switch v in obj[key] {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			value, parsed := strconv.parse_int(digits)
			if parsed {return value}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer", key)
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

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

array :: proc(value: json.Value, what: string) -> json.Array {
	v, ok := value.(json.Array)
	if !ok {fail("DECODE array", what)}
	return v
}

code_name := [ws.Code]string {
	.Ok          = "ok",
	.Created     = "created",
	.Invalid     = "invalid",
	.Capacity    = "capacity",
	.Not_Found   = "not_found",
	.Unavailable = "unavailable",
}

route_of :: proc(op: string) -> lw.Settings_Route {
	switch op {
	case "read": return .Api_Keys_Read
	case "issue", "fill": return .Api_Keys_Issue
	case "policy": return .Api_Keys_Policy
	case "revoke": return .Api_Keys_Revoke
	case "serverOpen": return .Server_Open
	}
	fail("DECODE op", op)
}

allowed :: proc(route: lw.Settings_Route, writable: bool) -> bool {
	headers := []lw.Header {
		{"Host", "127.0.0.1:4000"},
		{"Origin", "http://127.0.0.1:4000"},
		{"X-Noko-Profile", "default"},
		{"X-Noko-CSRF", TOKEN},
		{"X-Noko-Settings-Write", "1"},
		{"Content-Type", "application/json"},
	}
	gate := lw.Gate{port = PORT, csrf = TOKEN, peer_loopback = true}
	return lw.settings_authorized(gate, "default", writable, route, headers) == .Allowed
}

issue_one :: proc(store: ^wsl.Store, scope: string, now: i64, fault: wsl.Fault) -> ws.Code {
	body := fmt.tprintf(`{{"name":"replay","scope":"%s"}}`, scope)
	request, ok := ws.parse_issue(transmute([]u8)body, now)
	if !ok {fail("DECODE issue request", scope)}
	token: [ws.TOKEN_LEN]u8
	_, _, code := wsl.issue(store, request, now, &token, fault)
	return code
}

perform :: proc(store: ^wsl.Store, inp: json.Object) -> string {
	op := text(inp, "op")
	route := route_of(op)
	if !allowed(route, flag(inp, "writable")) {return "forbidden"}
	now := i64(integer(inp, "now"))
	fault := wsl.Fault.Lock if flag(inp, "locked") else wsl.Fault.None
	state: ws.State
	switch route {
	case .None:
	case .Api_Keys_Read:
		return "ok" if wsl.read(store, &state, fault) == .None else "unavailable"
	case .Api_Keys_Issue:
		scope := text(inp, "scope")
		if op == "issue" {return code_name[issue_one(store, scope, now, fault)]}
		amount := integer(inp, "amount")
		if amount > ws.MAX_KEYS {return "capacity"}
		if wsl.read(store, &state) != .None {fail("REPLAY read")}
		for _ in state.count ..< amount {
			if code := issue_one(store, scope, now, fault); code != .Created {return code_name[code]}
		}
		return "created"
	case .Api_Keys_Policy:
		_, code := wsl.set_policy(store, flag(inp, "require"), fault)
		return code_name[code]
	case .Api_Keys_Revoke:
		if wsl.read(store, &state) != .None {fail("REPLAY read")}
		target := integer(inp, "target")
		id := "absent-key"
		if target >= 0 && target < state.count {id = ws.text_of(&state.keys[target].record.id)}
		_, _, code := wsl.revoke(store, id, now, fault)
		return code_name[code]
	case .Server_Open:
		body := "{}"
		_, code := ws.project_server_open(transmute([]u8)body, true, PORT)
		return code_name[code]
	}
	fail("REPLAY route", op)
}

// The name of the first field that differs from the model, or "".
divergence :: proc(store: ^wsl.Store, code: string, fields: json.Object) -> string {
	want := object(fields["s"], "s")
	if code != text(object(fields["out"], "out"), "code") {return "code"}
	state: ws.State
	if wsl.read(store, &state) != .None {fail("REPLAY read back")}
	if state.require_client_key != flag(want, "require") {return "require"}
	if state.revision != u64(integer(want, "revision")) {return "revision"}
	keys := array(want["keys"], "keys")
	if len(keys) != state.count {return "count"}
	for value, i in keys {
		key := object(value, "key")
		record := state.keys[i].record
		if ws.scope_names[record.scope] != text(key, "scope") {return "scope"}
		revoked := record.revoked_at if record.has_revoked else -1
		if revoked != i64(integer(key, "revoked")) {return "revoked"}
		if (ws.effective_activation(record) == .Revoked) != record.has_revoked {return "activation"}
	}
	return ""
}

replay :: proc(path, directory: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	states := array(object(value, "trace")["states"], path)
	if len(states) < 2 {fail("DECODE states", path)}
	store, err := wsl.open(directory)
	if err != .None {fail("REPLAY open", directory)}
	for entry, row in states {
		fields := object(entry, "state")
		inp := object(fields["inp"], "inp")
		code := "ok"
		if row == 0 {
			if text(inp, "op") != "init" {fail("DECODE initial op")}
		} else {
			code = perform(&store, inp)
		}
		if field := divergence(&store, code, fields); field != "" {
			fmt.eprintfln("MISMATCH %s row %d field %s", path, row, field)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
}

// Usage: replay STORES TRACE... where STORES is a canonical empty 0700
// directory. Each trace gets its own private store below it.
main :: proc() {
	if len(os.args) < 3 {fail("usage: replay STORES TRACE...")}
	for path, i in os.args[2:] {
		directory := fmt.aprintf("%s/store%d", os.args[1], i)
		defer delete(directory)
		cdir := strings.clone_to_cstring(directory)
		defer delete(cdir)
		if posix.mkdir(cdir, transmute(posix.mode_t)u16(0o700)) != .OK {fail("REPLAY mkdir", directory)}
		replay(path, directory)
	}
	fmt.println("replayed", len(os.args) - 2)
}
