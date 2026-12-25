// Replays traces of odin/connectors/auth/refresh.qnt against a real store: two
// clients through the attempt procedures, and after every step the record
// state, generation, lock and refresh count must equal the model's.
//
// usage: replay <private scratch directory> <trace.itf.json>...
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import auth ".."
import secret "../../secret"

foreign import replaylib "system:c"

@(default_calling_convention = "c")
foreign replaylib {
	flock :: proc(fd: i32, operation: i32) -> i32 ---
}

LIFETIME :: 1000

Client :: struct {
	attempt: auth.Attempt,
	held:    bool,
}

World :: struct {
	store:     auth.Store,
	lock_path: cstring,
	now:       i64,
	expires:   i64,
	answer:    string,
	refreshes: int,
	clients:   [2]Client,
}

fail :: proc(where_: string, what: string, args: ..any) -> ! {
	fmt.eprintf("replay %s: ", where_)
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

make_token :: proc(value: string) -> secret.Secret {
	s, _ := secret.make_secret(value)
	return s
}

clock :: proc(ctx: rawptr) -> i64 {
	return (^World)(ctx).now
}

refresh :: proc(ctx: rawptr, g: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	w := (^World)(ctx)
	switch w.answer {
	case "rejected":
		return .Rejected
	case "failed":
		return .Failed
	}
	w.refreshes += 1
	out.access = make_token("replay-access")
	w.expires = w.now + LIFETIME
	out.expires_at = w.expires
	return .Ok
}

login :: proc(w: ^World) -> auth.Status {
	access, refresh_key := make_token("replay-access"), make_token("replay-refresh")
	defer secret.destroy(&access)
	defer secret.destroy(&refresh_key)
	w.expires = w.now + LIFETIME
	_, st := auth.put(&w.store, "gmail", "work", {access = access, refresh_key = refresh_key, expires_at = w.expires})
	return st
}

integer :: proc(v: json.Value) -> int {
	o, ok := v.(json.Object)
	if !ok {fail("trace", "not an integer")}
	text, sok := o["#bigint"].(json.String)
	n, pok := strconv.parse_int(text)
	if !sok || !pok {fail("trace", "not an integer")}
	return n
}

text_of :: proc(v: json.Value) -> string {
	s, ok := v.(json.String)
	if !ok {fail("trace", "not a string")}
	return s
}

lock_is_free :: proc(w: ^World) -> bool {
	fd := posix.open(w.lock_path, {.RDWR, .CLOEXEC})
	if fd < 0 {return true}
	defer posix.close(fd)
	if flock(i32(fd), 2 | 4) != 0 {return false}
	flock(i32(fd), 8)
	return true
}

step :: proc(w: ^World, name: string, c: int, arg: string, where_: string) {
	client := &w.clients[c]
	abandon :: proc(client: ^Client) {
		auth.attempt_abandon(&client.attempt)
		client.held = false
	}
	switch name {
	case "begin":
		rejected: u64
		if arg == "current" {
			sum, st := auth.inspect(&w.store, "gmail", "work")
			if st != .Ok {fail(where_, "inspect %v", st)}
			rejected = sum.generation
			auth.summary_destroy(&sum)
		}
		a := auth.Acquire{service = "gmail", account = "work", now = clock, refresh = refresh, ctx = w, rejected = rejected}
		next, lease, _ := auth.attempt_begin(&client.attempt, &w.store, a)
		auth.lease_destroy(&lease)
		client.held = next == .Lock
		if !client.held {abandon(client)}
	case "lock":
		if !client.held || auth.attempt_lock(&client.attempt) != .Ok {fail(where_, "the lock was not taken")}
	case "finish":
		if !client.held {fail(where_, "no attempt to finish")}
		w.answer = arg
		lease, _ := auth.attempt_finish(&client.attempt)
		auth.lease_destroy(&lease)
		abandon(client)
	case "revoke":
		if st := auth.revoke(&w.store, "gmail", "work", nil, nil); st != .Ok {fail(where_, "revoke %v", st)}
	case "login":
		if st := login(w); st != .Ok {fail(where_, "login %v", st)}
	case "expire":
		w.now = w.expires
	case "crash":
		// Closing the descriptor is what the kernel does for a dead holder.
		if !client.held {fail(where_, "nothing to crash")}
		abandon(client)
	case:
		fail(where_, "unknown action %q", name)
	}
}

compare :: proc(w: ^World, state: json.Object, where_: string) {
	sum, st := auth.inspect(&w.store, "gmail", "work")
	if st != .Ok {fail(where_, "inspect %v", st)}
	defer auth.summary_destroy(&sum)
	got := sum.state == .Active ? "active" : sum.state == .Rejected ? "rejected" : "revoked"
	if want := text_of(state["state"]); want != got {fail(where_, "state %s, model %s", got, want)}
	if want := integer(state["generation"]); u64(want) != sum.generation {
		fail(where_, "generation %d, model %d", sum.generation, want)
	}
	if want := integer(state["refreshes"]); want != w.refreshes {
		fail(where_, "refreshes %d, model %d", w.refreshes, want)
	}
	owner := integer(state["owner"])
	if lock_is_free(w) != (owner == -1) {fail(where_, "lock does not match owner %d", owner)}
	for i in 0 ..< 2 {
		client, _ := state[i == 0 ? "c0" : "c1"].(json.Object)
		phase := text_of(client["phase"])
		if w.clients[i].held != (phase != "idle") || w.clients[i].attempt.locked != (phase == "locked") {
			fail(where_, "client %d does not match phase %s", i, phase)
		}
	}
}

main :: proc() {
	if len(os.args) < 3 {fail("usage", "replay <directory> <trace>...")}
	steps := 0
	for path, index in os.args[2:] {
		data, err := os.read_entire_file(path, context.allocator)
		value, jerr := json.parse(data, .JSON, true)
		if err != nil || jerr != .None {fail(path, "cannot read the trace")}
		root, _ := value.(json.Object)
		states, ok := root["states"].(json.Array)
		if !ok || len(states) < 2 {fail(path, "no states")}
		w: World
		w.now = 1000
		dir := fmt.aprintf("%s/trace-%d", os.args[1], index)
		st: auth.Status
		w.store, st = auth.open(dir, true)
		if st != .Ok || login(&w) != .Ok {fail(path, "cannot open a store: %v", st)}
		w.lock_path = strings.clone_to_cstring(fmt.tprintf("%s/gmail/work.lock", dir))
		for item, n in states {
			state, _ := item.(json.Object)
			action, _ := state["lastAction"].(json.Object)
			name := text_of(action["name"])
			where_ := fmt.tprintf("%s step %d %s", path, n, name)
			if n == 0 {
				if name != "init" {fail(where_, "first state is not init")}
			} else {
				step(&w, name, integer(action["client"]), text_of(action["arg"]), where_)
				steps += 1
			}
			compare(&w, state, where_)
		}
		for &client in w.clients {auth.attempt_abandon(&client.attempt)}
		auth.close(&w.store)
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 2, steps)
}
