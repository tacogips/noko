// Replays traces of odin/connectors/google/signin.qnt against a real store,
// real loopback listeners and the production sign-in, refresh and revoke
// procedures. Env.post answers for Google. After every step the record's state,
// generation, scopes and login, the lock owner and both listeners must match the
// model. The model numbers the logins; the store draws them at random, so the
// replay checks that equal numbers mean the same login and new numbers a new
// one. Each comparison reads the record once. Everything one step borrows for
// itself is scratch that the step releases, and after each trace neither the
// trace's own allocations nor a summary or login may still be held.
// docs/migration/noko-google-auth.md, section 7, gives the mapping.
//
// usage: replay <private scratch directory> <trace.itf.json>...
package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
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
	url:     string, // owned, the trace's allocator; empty when no sign-in runs
	before:  string, // the record's scopes at begin; owned, World.records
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
	// Holds every summary, Player.before and the logins; empty after a trace.
	records:  mem.Allocator,
	inspects: int,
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
	copied, err := strings.clone(url)
	if err != nil {return false}
	delete(p.url)
	p.url = copied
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
		granted, gerr := granted_text(parameter(p.url, "scope"), p.before, p.answer == "all", context.temp_allocator)
		if gerr != nil {fail("post", "out of memory for the granted scopes: %v", gerr)}
		// The body is borrowed until the step that posted ends.
		body := fmt.tprintf(
			`{{"access_token":"replay-access","expires_in":%d,"refresh_token":"replay-refresh","scope":"%s"}}`,
			LIFETIME,
			granted,
		)
		return reply(200, body)
	case strings.has_prefix(text, "grant_type=refresh_token&"):
		switch p.answer {
		case "gone":    return reply(400, `{"error":"invalid_grant"}`)
		case "network": return {failed = .Connect}
		}
		p.world.refreshes += 1
		return reply(200, fmt.tprintf(`{{"access_token":"replay-access","expires_in":%d}}`, LIFETIME))
	}
	fail("post", "unexpected form")
}

player_open :: proc(w: ^World, p: ^Player) {
	p.world = w
	p.env = {store = &w.store, cancel = &p.cancel, now = clock, open = opened, say = heard, post = post, ctx = p}
}

// The one read of the record. No record is the zero summary. The caller
// releases it with record_release.
record :: proc(w: ^World) -> auth.Summary {
	w.inspects += 1
	sum, st := auth.inspect(&w.store, google.SERVICE, ACCOUNT, w.records)
	if st != .Ok && st != .Absent {fail("record", "%v", st)}
	return sum
}

record_release :: proc(w: ^World, sum: ^auth.Summary) {
	auth.summary_destroy(sum, w.records)
}

record_generation :: proc(w: ^World) -> u64 {
	sum := record(w)
	defer record_release(w, &sum)
	return sum.generation
}

// What is wrong with the login that the record shows for the model's number, or
// "". The record's login changes exactly when the model's does. A new number is
// remembered.
login_trouble :: proc(logins: ^map[int]auth.Login, number: int, got: auth.Login) -> string {
	if number == 0 {return got == {} ? "" : "a login without a record"}
	if want, known := logins[number]; known {return got == want ? "" : "the login changed"}
	if got == {} {return "no login"}
	for _, earlier in logins {
		if got == earlier {return "a login reuses an earlier one"}
	}
	if _, err := map_insert(logins, number, got); err != nil {return "the login could not be kept"}
	return ""
}

// login_trouble must refuse a reused and a changed login, and must not pass a
// login that it could not remember.
self_test :: proc() {
	refuse :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		return nil, .Out_Of_Memory
	}
	first, second := auth.Login{0 = 1}, auth.Login{0 = 2}
	logins := make(map[int]auth.Login)
	defer delete(logins)
	rows := [?]struct {
		number: int,
		got:    auth.Login,
		want:   string,
	} {
		{0, {}, ""},
		{0, first, "a login without a record"},
		{1, {}, "no login"},
		{1, first, ""},
		{1, first, ""},
		{1, second, "the login changed"},
		{2, first, "a login reuses an earlier one"},
		{2, second, ""},
	}
	for row, i in rows {
		if got := login_trouble(&logins, row.number, row.got); got != row.want {fail("self test", "row %d: %q", i, got)}
	}
	unkept := make(map[int]auth.Login, mem.Allocator{procedure = refuse})
	defer delete(unkept)
	if got := login_trouble(&unkept, 1, first); got != "the login could not be kept" {fail("self test", "insertion fault: %q", got)}
}

// The status that the exchange has to report when Google answers answer. held is
// what the record had before the sign-in. It is worked out apart from the grant
// that granted_text fakes. Without a whole split there is an error and no status.
// The lists belong to allocator, which is scratch of the step.
exchange_status :: proc(asked, held, answer: string, allocator: mem.Allocator) -> (want: google.Status, err: mem.Allocator_Error) {
	switch answer {
	case "refused": return .Code_Refused, nil
	case "network": return .Network, nil
	}
	wanted := strings.fields(asked, allocator) or_return
	had: []string
	if answer == "part" {had = strings.fields(held, allocator) or_return}
	for scope in wanted {
		if answer == "all" || slice.contains(had, scope) {return .Ok, nil}
	}
	return .Nothing_Granted, nil
}

// What storing reports: a scope that was asked for and not granted must be told.
// As exchange_status for errors and allocator.
store_status :: proc(asked, granted: string, allocator: mem.Allocator) -> (want: google.Status, err: mem.Allocator_Error) {
	wanted := strings.fields(asked, allocator) or_return
	got := strings.fields(granted, allocator) or_return
	for scope in wanted {
		if !slice.contains(got, scope) {return .Partial, nil}
	}
	return .Ok, nil
}

// The scopes that Google grants, in the order asked for: all of them, or those
// held before. Empty with an error when the text could not be built whole. The
// text and the lists belong to allocator, which is scratch of the step.
granted_text :: proc(asked, held: string, all: bool, allocator: mem.Allocator) -> (text: string, err: mem.Allocator_Error) {
	wanted := strings.fields(asked, allocator) or_return
	had := strings.fields(held, allocator) or_return
	// Reserved whole, so no append can be refused.
	granted := make([dynamic]string, 0, len(wanted), allocator) or_return
	for scope in wanted {
		if all || slice.contains(had, scope) {append(&granted, scope)}
	}
	return strings.join(granted[:], " ", allocator)
}

// The model's service names as the exact scope text that Google would name.
// Empty with an error when the text could not be built whole. The text and the
// list belong to allocator, which is scratch of the step.
concrete :: proc(names: []string, allocator: mem.Allocator) -> (text: string, err: mem.Allocator_Error) {
	// Calendar is three scopes. Reserved whole, so no append can be refused.
	out := make([dynamic]string, 0, 3 * len(names), allocator) or_return
	for name in names {
		switch name {
		case "gmail":    append(&out, P + "gmail.readonly")
		case "docs":     append(&out, P + "documents.readonly")
		case "calendar": append(&out, P + "calendar.events.readonly", P + "calendar.calendarlist.readonly", P + "calendar.freebusy")
		case:            fail("model", "unknown scope %s", name)
		}
	}
	slice.sort(out[:])
	return strings.join(out[:], " ", allocator)
}

// Passes to backing until the allocation numbered refuse_at, which it refuses.
Refusing :: struct {
	backing:   mem.Allocator,
	count:     int,
	refuse_at: int,
}

refusing :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.count += 1
		if r.count == r.refuse_at {return nil, .Out_Of_Memory}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Both status predictions must report every split that was refused, split the
// held scopes once however many were asked, and leave no scratch behind.
status_test :: proc() {
	THREE :: P + "calendar.freebusy " + P + "documents.readonly " + P + "gmail.readonly"
	TWO :: P + "gmail.readonly " + P + "calendar.freebusy"
	Row :: struct {
		store:       bool, // store_status, else exchange_status
		asked, held: string, // held is the grant for store_status
		answer:      string,
		want:        google.Status,
		allocations: int, // one per non-empty text that is split
	}
	rows := [?]Row {
		{asked = THREE, held = TWO, answer = "refused", want = .Code_Refused},
		{asked = THREE, held = TWO, answer = "network", want = .Network},
		{asked = THREE, held = "", answer = "part", want = .Nothing_Granted, allocations = 1},
		{asked = THREE, held = P + "other", answer = "part", want = .Nothing_Granted, allocations = 2},
		// Three asked, one of them held last: one split of each.
		{asked = THREE, held = P + "gmail.readonly", answer = "part", want = .Ok, allocations = 2},
		{asked = THREE, held = THREE, answer = "part", want = .Ok, allocations = 2},
		{asked = THREE, held = "", answer = "all", want = .Ok, allocations = 1},
		{asked = "", held = "", answer = "all", want = .Nothing_Granted},
		{store = true, asked = THREE, held = "", want = .Partial, allocations = 1},
		{store = true, asked = THREE, held = TWO, want = .Partial, allocations = 2},
		{store = true, asked = TWO, held = THREE, want = .Ok, allocations = 2},
		{store = true, asked = "", held = "", want = .Ok},
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {fail("self test", "no arena")}
	defer virtual.arena_destroy(&arena)
	// Nothing may come from anywhere but the scratch that is passed in.
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()
	for row, i in rows {
		for refuse_at in 0 ..= row.allocations {
			r := Refusing{backing = virtual.arena_allocator(&arena), refuse_at = refuse_at}
			allocator := mem.Allocator{procedure = refusing, data = &r}
			want: google.Status
			err: mem.Allocator_Error
			if row.store {
				want, err = store_status(row.asked, row.held, allocator)
			} else {
				want, err = exchange_status(row.asked, row.held, row.answer, allocator)
			}
			if refuse_at == 0 {
				if err != nil || want != row.want || r.count != row.allocations {fail("self test", "status %d: %v, %v, %d allocations", i, want, err, r.count)}
			} else if err != .Out_Of_Memory || r.count != refuse_at {
				fail("self test", "status %d refused at %d: %v, %d allocations", i, refuse_at, err, r.count)
			}
			virtual.arena_free_all(&arena)
			if held := virtual.arena_total_used(&arena); held != 0 {fail("self test", "status %d: %d bytes held", i, held)}
		}
	}
}

// Both scope texts must report a refused allocation and publish nothing, and
// keep the empty grant, the sorted expectation and the order of a grant.
scope_text_test :: proc() {
	ASKED :: P + "calendar.freebusy " + P + "documents.readonly " + P + "gmail.readonly"
	HELD :: P + "gmail.readonly " + P + "calendar.freebusy"
	Row :: struct {
		grant:       bool, // granted_text, else concrete
		names:       []string, // the model's, for concrete
		asked, held: string, // for granted_text
		all:         bool,
		want:        string,
		allocations: int, // each of them is refused once
	}
	rows := [?]Row {
		{want = ""},
		{grant = true, want = ""},
		// The list, then the join.
		{names = {"gmail", "calendar", "docs"}, want = P + "calendar.calendarlist.readonly " + P + "calendar.events.readonly " + P + "calendar.freebusy " + P + "documents.readonly " + P + "gmail.readonly", allocations = 2},
		{names = {"calendar"}, want = P + "calendar.calendarlist.readonly " + P + "calendar.events.readonly " + P + "calendar.freebusy", allocations = 2},
		// Asked, held, the list, then the join.
		{grant = true, asked = ASKED, held = HELD, all = true, want = ASKED, allocations = 4},
		{grant = true, asked = ASKED, held = HELD, want = P + "calendar.freebusy " + P + "gmail.readonly", allocations = 4},
	}
	// The rows own nothing: everything they build is released with the arena.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {fail("self test", "no arena")}
	defer virtual.arena_destroy(&arena)
	for row, i in rows {
		for refuse_at in 0 ..= row.allocations {
			r := Refusing{backing = virtual.arena_allocator(&arena), refuse_at = refuse_at}
			allocator := mem.Allocator{procedure = refusing, data = &r}
			text: string
			err: mem.Allocator_Error
			if row.grant {
				text, err = granted_text(row.asked, row.held, row.all, allocator)
			} else {
				text, err = concrete(row.names, allocator)
			}
			if refuse_at == 0 {
				if err != nil || text != row.want || r.count != row.allocations {fail("self test", "scopes %d: %q, %v, %d allocations", i, text, err, r.count)}
			} else if err == nil || text != "" || r.count != refuse_at {
				fail("self test", "scopes %d refused at %d: %q, %v, %d allocations", i, refuse_at, text, err, r.count)
			}
		}
	}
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
	delete(p.url)
	p.url = ""
	delete(p.before, p.world.records)
	p.before = ""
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
		sum := record(w)
		defer record_release(w, &sum)
		before, cerr := strings.clone(sum.scopes, w.records)
		if cerr != nil {fail(where_, "out of memory")}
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
		want, split_error := exchange_status(parameter(p.url, "scope"), p.before, arg, context.temp_allocator)
		if split_error != nil {fail(where_, "out of memory for the scopes: %v", split_error)}
		got := google.signin_exchange(&p.sign)
		expect(where_, got, want)
		if got == .Ok {p.phase = .Exchanged} else {finish_sign_in(p)}
	case "store":
		before_generation := record_generation(w)
		asked := parameter(p.url, "scope")
		result: google.Result
		st := google.signin_store(&p.sign, &result)
		after_generation := record_generation(w)
		if after_generation != before_generation {
			want, split_error := store_status(asked, result.granted, context.temp_allocator)
			if split_error != nil {fail(where_, "out of memory for the scopes: %v", split_error)}
			expect(where_, st, want)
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
		sum := record(w)
		defer record_release(w, &sum)
		if sum.state == .Absent {fail(where_, "no record to expire")}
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
	out := make([dynamic]string, context.temp_allocator)
	for item in list {
		if _, err := append(&out, text_of(item)); err != nil {fail("trace", "out of memory")}
	}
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
	model_record, rok := state["record"].(json.Object)
	if !rok {fail(where_, "no record")}
	inspected := w.inspects
	got := record(w)
	defer record_release(w, &got)
	names := [auth.State]string{.Absent = "absent", .Active = "active", .Rejected = "rejected", .Revoked = "revoked"}
	if want := text_of(model_record["state"]); want != names[got.state] {fail(where_, "state %s, model %s", names[got.state], want)}
	if want := integer(model_record["gen"]); u64(want) != got.generation {fail(where_, "generation %d, model %d", got.generation, want)}
	want_scopes, scopes_error := concrete(names_of(model_record["scopes"]), context.temp_allocator)
	if scopes_error != nil {fail(where_, "out of memory for the model's scopes: %v", scopes_error)}
	if want_scopes != got.scopes {fail(where_, "scopes %q, model %q", got.scopes, want_scopes)}
	number := integer(model_record["login"])
	if trouble := login_trouble(&w.logins, number, got.login); trouble != "" {fail(where_, "login %d: %s", number, trouble)}
	if w.inspects != inspected + 1 {fail(where_, "a comparison reads the record once")}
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

// Replays one trace. context.allocator owns what lasts for the trace and
// context.temp_allocator, which is scratch, what lasts for one step.
replay_trace :: proc(scratch: ^virtual.Arena, records: mem.Allocator, directory: string, index: int, path: string) -> (steps: int) {
	// Declared in the order in which they are released, last first: the players
	// and the store are closed below, before any of these.
	data, read_error := os.read_entire_file(path, context.allocator)
	if read_error != nil {fail(path, "cannot read the trace")}
	defer delete(data)
	value, parse_error := json.parse(data, .JSON, true)
	if parse_error != .None {fail(path, "cannot read the trace")}
	defer json.destroy_value(value)
	root, _ := value.(json.Object)
	states, ok := root["states"].(json.Array)
	if !ok || len(states) < 2 {fail(path, "no states")}
	w: World
	w.now = 1_000_000
	w.config = {client_id = "replay-client", path = "/"}
	w.records = records
	w.logins = make(map[int]auth.Login, w.records)
	defer delete(w.logins)
	dir := fmt.aprintf("%s/trace-%d", directory, index)
	if dir == "" {fail(path, "out of memory")}
	defer delete(dir)
	lock_path, lock_error := strings.clone_to_cstring(fmt.tprintf("%s/google/%s.lock", dir, ACCOUNT))
	if lock_error != nil {fail(path, "out of memory")}
	defer delete(lock_path)
	st: auth.Status
	w.store, st = auth.open(dir, true)
	if st != .Ok {fail(path, "cannot open a store: %v", st)}
	w.lock_path = lock_path
	player_open(&w, &w.revoker)
	for &p in w.players {player_open(&w, &p)}
	free_all(context.temp_allocator)
	for item, n in states {
		if held := virtual.arena_total_used(scratch); held != 0 {fail(path, "step %d: %d bytes of the step before are held", n, held)}
		defer free_all(context.temp_allocator)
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
	return
}

main :: proc() {
	if len(os.args) < 3 {fail("usage", "replay <directory> <trace>...")}
	self_test()
	scope_text_test()
	status_test()
	// Both trackers and the arena take their own memory from the process heap,
	// and live until the last trace ends.
	general, records: mem.Tracking_Allocator
	mem.tracking_allocator_init(&general, context.allocator)
	defer mem.tracking_allocator_destroy(&general)
	mem.tracking_allocator_init(&records, context.allocator)
	defer mem.tracking_allocator_destroy(&records)
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {fail("memory", "no scratch arena")}
	defer virtual.arena_destroy(&scratch)
	steps := 0
	for path, index in os.args[2:] {
		context.allocator = mem.tracking_allocator(&general)
		context.temp_allocator = virtual.arena_allocator(&scratch)
		steps += replay_trace(&scratch, mem.tracking_allocator(&records), os.args[1], index, path)
		free_all(context.temp_allocator)
		if held := len(general.allocation_map); held != 0 {fail(path, "%d blocks of the trace still held", held)}
		if held := len(records.allocation_map); held != 0 {fail(path, "%d summaries or logins still held", held)}
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 2, steps)
}
