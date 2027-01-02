// The stored integration token: put only after Notion accepted it, listed and
// removed. The scope words say what noko lets it do.
package connector_notion

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import auth "../auth"
import secret "../secret"
import transport "../transport"

// 20 to 1,024 bytes of [A-Za-z0-9_-], first a letter. Such a token has no
// character that JSON escapes.
token_ok :: proc(token: string) -> bool {
	if len(token) < 20 || len(token) > 1024 {return false}
	for i in 0 ..< len(token) {
		c := token[i]
		letter := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		if letter {continue}
		if i == 0 || !((c >= '0' && c <= '9') || c == '_' || c == '-') {return false}
	}
	return true
}

// Appends text without its control characters.
@(private = "file")
printable :: proc(out: ^Sink, text: string) {
	for r in text {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {continue}
		bytes, n := utf8.encode_rune(r)
		put(out, string(bytes[:n]))
	}
}

// The workspace name, else the bot's name, else its id, without control
// characters, without the token and at most 200 runes. Borrows from allocator,
// which also owns the scratch of this procedure.
@(private)
label_of :: proc(user: json.Object, id, token: string, allocator: mem.Allocator) -> (string, bool) {
	bot, _ := user["bot"].(json.Object)
	text, _ := bot["workspace_name"].(json.String)
	if text == "" {text, _ = user["name"].(json.String)}
	plain: Sink
	plain.b.buf.allocator = allocator
	printable(&plain, text)
	// A name of control characters only is no name. The id that stands in for it
	// goes through the same filtering, replacing and cutting.
	if len(plain.b.buf) == 0 {printable(&plain, id)}
	if plain.failed {return "", false}
	out := sink_text(&plain)
	clean: Sink
	clean.b.buf.allocator = allocator
	if !redacted(&clean, out, {token}) {return "", false}
	out = sink_text(&clean)
	runes := 0
	for _, at in out {
		if runes == MAX_LABEL_RUNES {return out[:at], true}
		runes += 1
	}
	return out, true
}

// word is one of the space separated words of scopes.
scope_held :: proc(scopes, word: string) -> bool {
	rest := scopes
	for {
		at := strings.index_byte(rest, ' ')
		if at < 0 {return rest == word && word != ""}
		if rest[:at] == word && word != "" {return true}
		rest = rest[at + 1:]
	}
}

// What the stored words allow, for the output.
@(private)
access_of :: proc(scopes: string) -> string {
	if !scope_held(scopes, "read") {return ""}
	return scope_held(scopes, "write") ? "read-write" : "read"
}

// Tests only: replaces what the store reported for a change it already made or
// refused, so that an uncertain or damaged answer can be checked.
when ODIN_TEST {
	// lifetime: the test's, which clears it before its frame ends.
	@(private, thread_local)
	store_answer: proc(st: auth.Status) -> auth.Status
}

@(private)
answered :: proc(st: auth.Status) -> auth.Status {
	when ODIN_TEST {
		if store_answer != nil {return store_answer(st)}
	}
	return st
}

// Tests only: the answer of users/me, so that a sign-in needs no server.
when ODIN_TEST {
	// lifetime: the test's, which clears it before its frame ends.
	@(private, thread_local)
	identity_answer: []u8
}

// What runs once the whole success text stands and before the store changes. It
// makes the final output, so that reporting a change needs no allocation after it.
// The store's own work during the change can still fail. A false result changes
// nothing.
@(private)
Ready :: struct {
	ctx:   rawptr, // lifetime: the caller's, for this one call
	final: proc(ctx: rawptr) -> bool,
}

@(private = "file")
ready_to_change :: proc(ready: Ready, out: ^Sink) -> bool {
	return !out.failed && (ready.final == nil || ready.final(ready.ctx))
}

// Takes back what a change staged in out, keeping what the caller had there.
// Shrinking never allocates.
@(private = "file")
unstage :: proc(out: ^Sink, length: int, failed: bool) {
	resize(&out.b.buf, length)
	out.failed = failed
}

// Asks Notion who the token belongs to and stores it. A failure leaves an
// existing record as it was; only an uncertain answer may have changed it. write
// replaces the permission in both directions. The success object is appended to
// out; on any other result out is as it was.
sign_in :: proc(env: ^Env, account, token: string, write: bool, out: ^Sink) -> Fault {
	return sign_in_ready(env, account, token, write, out, {})
}

@(private)
sign_in_ready :: proc(env: ^Env, account, token: string, write: bool, out: ^Sink, ready: Ready) -> Fault {
	start, failed := len(out.b.buf), out.failed
	f := sign_in_staged(env, account, token, write, out, ready)
	if f.status != .Ok {unstage(out, start, failed)}
	return f
}

// The success text stands in out before the store changes and is left there on a
// failure, which sign_in_ready takes back.
@(private = "file")
sign_in_staged :: proc(env: ^Env, account, token: string, write: bool, out: ^Sink, ready: Ready) -> Fault {
	if !token_ok(token) {return fault_of(.Token_Form)}
	if !auth.valid_name(account) {return fault_of(.Usage)}
	if env.store == nil || !env.store.open {return fault_of(.Store_Failed)}
	access, made := secret.make_secret(token)
	if !made {return fault_of(.Memory)}
	defer secret.destroy(&access)

	resp: transport.Response
	defer transport.response_destroy(&resp)
	body: []u8 // borrowed from resp
	when ODIN_TEST {
		body = identity_answer
	}
	if body == nil {
		failure: transport.Failure
		resp, failure = send(env, {http = .Get, path = "users/me"}, access)
		f := classify_exchange(env, &resp, failure, {token})
		if f.status != .Ok {return f}
		body = resp.body
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	user, st := parse_answer(body, allocator)
	if st != .Ok {return fault_of(st)}
	object, _ := user["object"].(json.String)
	id, _ := user["id"].(json.String)
	if object != "user" || !uuid_ok(id) {return fault_of(.Bad_Response)}
	label, labelled := label_of(user, id, token, allocator)
	if !labelled {return fault_of(.Memory)}

	scopes := write ? WRITE_SCOPE : READ_SCOPE
	put(out, `{"access":"`, access_of(scopes), `","account":`)
	quote(out, account)
	put(out, `,"status":"ok","workspace":`)
	quote(out, label)
	put(out, "}")
	if !ready_to_change(ready, out) {return fault_of(.Memory)}
	if stopped(env) {return fault_of(.Cancelled)}
	_, stored := auth.put(env.store, SERVICE, account, {subject = label, scopes = scopes, access = access, expires_at = 0})
	#partial switch answered(stored) {
	case .Ok:        return fault_of(.Ok)
	case .Memory:    return fault_of(.Memory)
	case .Ambiguous: return fault_of(.Store_Uncertain)
	}
	return fault_of(.Store_Failed)
}

// The accounts of this connector. One unreadable record does not hide others.
accounts :: proc(env: ^Env, out: ^Sink) -> Fault {
	names: []string
	if env.store != nil && env.store.open {
		st: auth.Status
		names, st = auth.list(env.store, SERVICE)
		if st != .Ok {return fault_of(st == .Memory ? .Memory : .Store_Failed)}
	}
	defer auth.accounts_destroy(names)
	put(out, `{"accounts":[`)
	for name, i in names {
		summary, st := auth.inspect(env.store, SERVICE, name)
		defer auth.summary_destroy(&summary)
		state := "unreadable"
		if st == .Ok {
			switch summary.state {
			case .Active:   state = "ready"
			case .Rejected: state = "sign_in_again"
			case .Revoked:  state = "revoked"
			case .Absent:
			}
		}
		if i > 0 {put(out, ",")}
		put(out, `{"access":"`, st == .Ok ? access_of(summary.scopes) : "", `","account":`)
		quote(out, name)
		put(out, `,"state":"`, state, `","workspace":`)
		quote(out, summary.subject)
		put(out, "}")
	}
	put(out, "]}")
	return fault_of(out.failed ? .Memory : .Ok)
}

// Removes the local record only. The success object is appended to out; on any
// other result out is as it was.
logout :: proc(env: ^Env, account: string, out: ^Sink) -> Fault {
	return logout_ready(env, account, out, {})
}

@(private)
logout_ready :: proc(env: ^Env, account: string, out: ^Sink, ready: Ready) -> Fault {
	start, failed := len(out.b.buf), out.failed
	f := logout_staged(env, account, out, ready)
	if f.status != .Ok {unstage(out, start, failed)}
	return f
}

@(private = "file")
logout_staged :: proc(env: ^Env, account: string, out: ^Sink, ready: Ready) -> Fault {
	if env.store == nil || !env.store.open {return fault_of(.Not_Signed_In)}
	put(out, `{"account":`)
	quote(out, account)
	put(out, `,"status":"ok","notice":"The local token was removed. It stays valid in Notion until you delete it in the integration settings."}`)
	if !ready_to_change(ready, out) {return fault_of(.Memory)}
	#partial switch answered(auth.delete_account(env.store, SERVICE, account)) {
	case .Ok:
		return fault_of(.Ok)
	case .Absent, .Invalid:
		return fault_of(.Not_Signed_In)
	case .Memory:
		return fault_of(.Memory)
	case .Ambiguous:
		return fault_of(.Store_Uncertain)
	}
	return fault_of(.Store_Failed)
}
