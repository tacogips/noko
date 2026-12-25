// Replays traces of odin/connectors/google/signin.qnt against a real store,
// real loopback listeners and the production sign-in, refresh and revoke
// procedures. Env.post answers for Google. After every step the record's state,
// generation, scopes and login, the lock owner and both listeners must match the
// model. The model numbers the logins; the store draws them at random, so the
// replay checks that equal numbers mean the same login and new numbers a new
// one. docs/migration/noko-google-auth.md, section 7, gives the mapping.
//
// usage: replay <private scratch directory> <trace.itf.json>...
package main

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import google ".."
import auth "../../auth"
import transport "../../transport"

foreign import replaylib "system:c"

@(default_calling_convention = "c")
foreign replaylib {
	flock :: proc(fd: i32, operation: i32) -> i32 ---
}

ACCOUNT :: "work"
LIFETIME :: 3600
P :: "https://www.googleapis.com/auth/"

Phase :: enum {
	Idle,
	Waiting,
	Answered,
	Exchanged,
	Queued,
	Locked,
}

Player :: struct {
	world:   ^World,
	env:     google.Env,
	cancel:  transport.Cancel,
	sign:    google.Sign_In,
	attempt: auth.Attempt,
	phase:   Phase,
	answer:  string, // what Google says next
	url:     string,
	before:  string, // the record's scopes at begin
	body:    string,
	port:    u16,
}

World :: struct {
	store:     auth.Store,
	config:    google.Client_Config,
	lock_path: cstring,
	now:       i64,
	refreshes: int,
	revoker:   Player,
	players:   [2]Player,
	logins:    map[int]auth.Login, // the real login behind each number of the model
}

fail :: proc(where_: string, what: string, args: ..any) -> ! {
	fmt.eprintf("replay %s: ", where_)
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

clock :: proc(ctx: rawptr) -> i64 {
	return (^Player)(ctx).world.now
}

opened :: proc(ctx: rawptr, url: string) -> bool {
	p := (^Player)(ctx)
	p.url = strings.clone(url)
	return true
}

heard :: proc(ctx: rawptr, line: string) {}

// The decoded value of a URL parameter.
parameter :: proc(url, name: string) -> string {
	at := strings.index(url, fmt.tprintf("&%s=", name))
	if at < 0 {at = strings.index(url, fmt.tprintf("?%s=", name))}
	if at < 0 {fail("url", "no %s", name)}
	rest := url[at + len(name) + 2:]
	if end := strings.index_byte(rest, '&'); end >= 0 {rest = rest[:end]}
	decoded, ok := net.percent_decode(rest, context.temp_allocator)
	if !ok {fail("url", "bad encoding")}
	return decoded
}

reply :: proc(status: int, body: string) -> google.Post_Result {
	return {status = status, body = transmute([]u8)body}
}

post :: proc(env: ^google.Env, url: string, form: []u8) -> google.Post_Result {
	p := (^Player)(env.ctx)
	text := string(form)
	switch {
	case url == google.REVOKE_URL:
		if p.answer == "gone" {return reply(200, "{}")}
		return {failed = .Connect}
	case url != google.TOKEN_URL:
		fail("post", "unexpected URL %s", url)
	case strings.has_prefix(text, "grant_type=authorization_code&"):
		switch p.answer {
		case "refused": return reply(400, `{"error":"invalid_grant"}`)
		case "network": return {failed = .Connect}
		}
		wanted := strings.fields(parameter(p.url, "scope"), context.temp_allocator)
		had := strings.fields(p.before, context.temp_allocator)
		granted: [dynamic]string
		for scope in wanted {
			if p.answer == "all" || slice.contains(had, scope) {append(&granted, scope)}
		}
		p.body = fmt.aprintf(
			`{{"access_token":"replay-access","expires_in":%d,"refresh_token":"replay-refresh","scope":"%s"}}`,
			LIFETIME,
			strings.join(granted[:], " "),
		)
		return reply(200, p.body)
	case strings.has_prefix(text, "grant_type=refresh_token&"):
		switch p.answer {
		case "gone":    return reply(400, `{"error":"invalid_grant"}`)
		case "network": return {failed = .Connect}
		}
		p.world.refreshes += 1
		p.body = fmt.aprintf(`{{"access_token":"replay-access","expires_in":%d}}`, LIFETIME)
		return reply(200, p.body)
	}
	fail("post", "unexpected form")
}

player_open :: proc(w: ^World, p: ^Player) {
	p.world = w
	p.env = {store = &w.store, cancel = &p.cancel, now = clock, open = opened, say = heard, post = post, ctx = p}
}

record_scopes :: proc(w: ^World) -> (auth.State, u64, string) {
	sum, st := auth.inspect(&w.store, google.SERVICE, ACCOUNT)
	if st == .Absent {return .Absent, 0, ""}
	if st != .Ok {fail("record", "%v", st)}
	return sum.state, sum.generation, sum.scopes
}

record_login :: proc(w: ^World) -> auth.Login {
	sum, st := auth.inspect(&w.store, google.SERVICE, ACCOUNT)
	if st == .Absent {return {}}
	if st != .Ok {fail("record", "%v", st)}
	return sum.login
}

// The record's login changed exactly when the model's did.
compare_login :: proc(w: ^World, number: int, where_: string) {
	got := record_login(w)
	if number == 0 {
		if got != {} {fail(where_, "a login without a record")}
		return
	}
	if want, known := w.logins[number]; known {
		if got != want {fail(where_, "the login of %d changed", number)}
		return
	}
	if got == {} {fail(where_, "no login for %d", number)}
	for _, earlier in w.logins {
		if got == earlier {fail(where_, "login %d reuses an earlier one", number)}
	}
	w.logins[number] = got
}

// The model's service names as the exact scope text that Google would name.
concrete :: proc(names: []string) -> string {
	out: [dynamic]string
	for name in names {
		switch name {
		case "gmail":    append(&out, P + "gmail.readonly")
		case "docs":     append(&out, P + "documents.readonly")
		case "calendar": append(&out, P + "calendar.events.readonly", P + "calendar.calendarlist.readonly", P + "calendar.freebusy")
		case:            fail("model", "unknown scope %s", name)
		}
	}
	slice.sort(out[:])
	return strings.join(out[:], " ")
}

need_of :: proc(name: string) -> google.Need {
	switch name {
	case "gmail": return {.Gmail, .Reader}
	case "docs":  return {.Docs, .Reader}
	}
	return {.Calendar, .Reader}
}

connects :: proc(port: u16) -> (net.TCP_Socket, bool) {
	socket, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = int(port)})
	return socket, err == nil
}

// Sends one browser answer and drives the wait until it is answered.
answer_browser :: proc(p: ^Player, kind: string, where_: string) -> (bool, google.Status) {
	socket, ok := connects(p.port)
	if !ok {fail(where_, "cannot connect")}
	state := parameter(p.url, "state")
	query: string
	switch kind {
	case "good":      query = fmt.tprintf("state=%s&code=replay-code", state)
	case "bad_state": query = fmt.tprintf("state=%s&code=replay-code", "0000000000000000000000000000000000000000000")
	case "denied":    query = fmt.tprintf("state=%s&error=access_denied", state)
	}
	request := fmt.tprintf("GET /?%s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", query)
	if _, err := net.send_tcp(socket, transmute([]u8)request); err != nil {fail(where_, "send")}
	net.set_blocking(socket, false)
	for _ in 0 ..< 500 {
		done, st := google.signin_poll(&p.sign, 10 * time.Millisecond)
		buf: [1024]u8
		n, rerr := net.recv_tcp(socket, buf[:])
		if done {
			net.close(socket)
			return true, st
		}
		if rerr == nil && n > 0 {
			if !strings.has_prefix(string(buf[:n]), "HTTP/1.1 400") {fail(where_, "not refused: %s", string(buf[:n]))}
			net.close(socket)
			return false, .Ok
		}
	}
	fail(where_, "no answer")
}

finish_sign_in :: proc(p: ^Player) {
	google.signin_end(&p.sign)
	p.phase = .Idle
}

abandon :: proc(p: ^Player) {
	auth.attempt_abandon(&p.attempt)
	p.phase = .Idle
}

step :: proc(w: ^World, name: string, n: int, arg: string, where_: string) {
	p := &w.players[n]
	expect :: proc(where_: string, got, want: google.Status) {
		if got != want {fail(where_, "status %v, want %v", got, want)}
	}
	switch name {
	case "begin":
		p.cancel = {}
		_, _, before := record_scopes(w)
		p.before = before
		needs := [1]google.Need{need_of(arg)}
		expect(where_, google.signin_begin(&p.sign, &p.env, {account = ACCOUNT, needs = needs[:], config = &w.config}), .Ok)
		p.port, p.phase = p.sign.port, .Waiting
	case "callback":
		done, st := answer_browser(p, arg, where_)
		switch arg {
		case "good":
			if !done || st != .Ok {fail(where_, "not accepted: %v", st)}
			p.phase = .Answered
		case "denied":
			if !done || st != .Denied {fail(where_, "not denied: %v", st)}
			finish_sign_in(p)
		case:
			if done {fail(where_, "a wrong state ended the wait: %v", st)}
		}
	case "late":
		if socket, ok := connects(p.port); ok {
			net.close(socket)
			fail(where_, "the listener is still open")
		}
	case "timeout":
		p.sign.deadline = time.tick_now()._nsec
		done, st := google.signin_poll(&p.sign, 10 * time.Millisecond)
		if !done {fail(where_, "no timeout")}
		expect(where_, st, .Timed_Out)
		finish_sign_in(p)
	case "cancel":
		transport.cancel(&p.cancel)
		if p.phase == .Waiting {
			done, st := google.signin_poll(&p.sign, 10 * time.Millisecond)
			if !done {fail(where_, "not cancelled")}
			expect(where_, st, .Cancelled)
		} else {
			expect(where_, google.signin_exchange(&p.sign), .Cancelled)
		}
		finish_sign_in(p)
	case "exchange":
		p.answer = arg
		kept := 0
		for scope in strings.fields(parameter(p.url, "scope"), context.temp_allocator) {
			if arg == "all" || (arg == "part" && slice.contains(strings.fields(p.before, context.temp_allocator), scope)) {kept += 1}
		}
		want: google.Status = arg == "refused" ? .Code_Refused : arg == "network" ? .Network : kept == 0 ? .Nothing_Granted : .Ok
		got := google.signin_exchange(&p.sign)
		expect(where_, got, want)
		if got == .Ok {p.phase = .Exchanged} else {finish_sign_in(p)}
	case "store":
		_, before_generation, _ := record_scopes(w)
		asked := strings.fields(parameter(p.url, "scope"), context.temp_allocator)
		result: google.Result
		st := google.signin_store(&p.sign, &result)
		_, after_generation, _ := record_scopes(w)
		if after_generation != before_generation {
			// A scope that was asked for and not granted must be reported.
			granted := strings.fields(result.granted, context.temp_allocator)
			left_out := false
			for scope in asked {
				if !slice.contains(granted, scope) {left_out = true}
			}
			expect(where_, st, left_out ? .Partial : .Ok)
			// The new tokens are fresh for the clock of this world.
			w.now = result.expires_at - LIFETIME
		} else {
			expect(where_, st, .Changed)
		}
		google.result_destroy(&result)
		finish_sign_in(p)
	case "crash":
		if p.phase == .Queued || p.phase == .Locked {
			abandon(p)
		} else {
			finish_sign_in(p)
		}
	case "expire":
		sum, st := auth.inspect(&w.store, google.SERVICE, ACCOUNT)
		if st != .Ok {fail(where_, "inspect %v", st)}
		w.now = sum.expires_at
	case "ask":
		next, lease, _ := auth.attempt_begin(&p.attempt, &w.store, google.acquisition(&p.env, ACCOUNT, 0))
		auth.lease_destroy(&lease)
		if next != .Lock {fail(where_, "no lock needed: %v", next)}
		p.phase = .Queued
	case "lock":
		if auth.attempt_lock(&p.attempt) != .Ok {fail(where_, "the lock was not taken")}
		p.phase = .Locked
	case "refresh":
		p.answer = arg
		lease, _ := auth.attempt_finish(&p.attempt)
		auth.lease_destroy(&lease)
		abandon(p)
		// A refresh writes a token that is fresh for the current clock.
	case "logout":
		expect(where_, google.logout(&w.revoker.env, ACCOUNT), .Ok)
	case "revoke":
		w.revoker.answer = arg
		expect(where_, google.revoke(&w.revoker.env, ACCOUNT), arg == "gone" ? .Ok : .Revoke_Failed)
	case:
		fail(where_, "unknown action %q", name)
	}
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

names_of :: proc(v: json.Value) -> []string {
	o, ok := v.(json.Object)
	list, lok := o["#set"].(json.Array)
	if !ok || !lok {fail("trace", "not a set")}
	out: [dynamic]string
	for item in list {append(&out, text_of(item))}
	return out[:]
}

lock_is_free :: proc(w: ^World) -> bool {
	fd := posix.open(w.lock_path, {.RDWR, .CLOEXEC})
	if fd < 0 {return true}
	defer posix.close(fd)
	if flock(i32(fd), 2 | 4) != 0 {return false}
	flock(i32(fd), 8)
	return true
}

compare :: proc(w: ^World, state: json.Object, where_: string) {
	record, rok := state["record"].(json.Object)
	if !rok {fail(where_, "no record")}
	got_state, generation, scopes := record_scopes(w)
	names := [auth.State]string{.Absent = "absent", .Active = "active", .Rejected = "rejected", .Revoked = "revoked"}
	if want := text_of(record["state"]); want != names[got_state] {fail(where_, "state %s, model %s", names[got_state], want)}
	if want := integer(record["gen"]); u64(want) != generation {fail(where_, "generation %d, model %d", generation, want)}
	if want := concrete(names_of(record["scopes"])); want != scopes {fail(where_, "scopes %q, model %q", scopes, want)}
	compare_login(w, integer(record["login"]), where_)
	if want := integer(state["refreshes"]); want != w.refreshes {fail(where_, "refreshes %d, model %d", w.refreshes, want)}
	owner := integer(state["owner"])
	if lock_is_free(w) != (owner == -1) {fail(where_, "lock does not match owner %d", owner)}
	for i in 0 ..< 2 {
		model, _ := state[i == 0 ? "p0" : "p1"].(json.Object)
		phase := text_of(model["phase"])
		p := &w.players[i]
		mine := [Phase]string {
			.Idle = "idle", .Waiting = "waiting", .Answered = "answered", .Exchanged = "exchanged",
			.Queued = "queued", .Locked = "locked",
		}
		if mine[p.phase] != phase {fail(where_, "process %d is %s, model %s", i, mine[p.phase], phase)}
		if p.port == 0 {continue}
		other := &w.players[1 - i]
		if phase != "waiting" && other.phase == .Waiting && other.port == p.port {continue}
		socket, open := connects(p.port)
		if open {net.close(socket)}
		if open != (phase == "waiting") {fail(where_, "process %d listener open=%v in phase %s", i, open, phase)}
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
		w.now = 1_000_000
		w.config = {client_id = "replay-client", path = "/"}
		dir := fmt.aprintf("%s/trace-%d", os.args[1], index)
		st: auth.Status
		w.store, st = auth.open(dir, true)
		if st != .Ok {fail(path, "cannot open a store: %v", st)}
		w.lock_path = strings.clone_to_cstring(fmt.tprintf("%s/google/%s.lock", dir, ACCOUNT))
		player_open(&w, &w.revoker)
		for &p in w.players {player_open(&w, &p)}
		for item, n in states {
			state, _ := item.(json.Object)
			action, _ := state["lastAction"].(json.Object)
			name := text_of(action["name"])
			where_ := fmt.tprintf("%s step %d %s", path, n, name)
			if n == 0 {
				if name != "init" {fail(where_, "first state is not init")}
			} else {
				step(&w, name, integer(action["p"]), text_of(action["arg"]), where_)
				steps += 1
			}
			compare(&w, state, where_)
		}
		for &p in w.players {
			finish_sign_in(&p)
			abandon(&p)
		}
		auth.close(&w.store)
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 2, steps)
}
