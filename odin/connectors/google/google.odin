// Google sign-in for the connectors (docs/migration/noko-google-auth.md): one
// authorization code flow with PKCE and a loopback callback, and the refresh,
// lease and revoke of the stored grant. The host opens the store and the
// client; this package sees neither HTTP nor TLS. signin.qnt models the
// protocol and replay/ runs its traces against these procedures.
package connector_google

import "core:crypto"
import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import auth "../auth"
import secret "../secret"
import transport "../transport"

// Empty in every shipped build. A value selects one seeded defect.
MUTANT :: #config(GOOGLE_MUTANT, "")

SERVICE :: "google" // store service name
DEFAULT_ACCOUNT :: "google-personal"
TOKEN_URL :: "https://oauth2.googleapis.com/token"
REVOKE_URL :: "https://oauth2.googleapis.com/revoke"
AUTH_URL :: "https://accounts.google.com/o/oauth2/v2/auth"

DEFAULT_TIMEOUT :: 300 * time.Second

@(private)
TOKEN_LIMIT :: 64 * 1024
@(private)
FORM_LIMIT :: 64 * 1024
@(private)
URL_LIMIT :: 32 * 1024
@(private)
POLL_SLICE :: 50 * time.Millisecond
@(private)
STORE_RETRIES :: 8

Status :: enum u8 {
	Ok,
	Store_Failed,
	Unsaved,
	Changed,
	Memory,
	Unsupported,
	No_Client,
	Client_Unsafe,
	Client_Invalid,
	Client_Redirect,
	Client_Refused,
	Listen_Failed,
	Browser_Failed,
	Not_Signed_In,
	Sign_In_Again,
	Revoked,
	Scope_Missing,
	Denied,
	Consent_Failed,
	Nothing_Granted,
	Code_Refused,
	Network,
	Service_Failed,
	Bad_Response,
	Timed_Out,
	Busy,
	Too_Many_Answers,
	Revoke_Failed,
	Partial,
	Cancelled,
	Replaced, // another sign-in took the account while a command ran
}

Post_Result :: struct {
	failed:       transport.Code,
	sent_unknown: bool,
	status:       int,
	body:         []u8, // borrowed from inner, or from the scripted answer
	inner:        transport.Response,
}

// Borrowed pointers only; one thread.
Env :: struct {
	store:  ^auth.Store,
	client: ^transport.Client,
	cancel: ^transport.Cancel, // may be nil
	now:    proc(ctx: rawptr) -> i64, // Unix seconds
	open:   proc(ctx: rawptr, url: string) -> bool, // opens the browser; replaced by tests
	say:    proc(ctx: rawptr, line: string), // one line for the user, without secrets
	post:   proc(env: ^Env, url: string, form: []u8) -> Post_Result, // nil selects transport
	ctx:    rawptr,
	detail: Token_Result, // why the last refresh failed
	code:   transport.Code, // the transport failure of the last refresh
	// The last refused store or revoke met a record without a login, which no
	// later try can match either (unidentified_message).
	unidentified: bool,
}

Sign_In_Options :: struct {
	account:    string,
	needs:      []Need,
	config:     ^Client_Config,
	no_browser: bool,
	timeout:    time.Duration, // 0 selects 300 s
}

Result :: struct {
	granted:    string, // owned
	expires_at: i64,
	missing:    []Need, // owned
}

result_destroy :: proc(r: ^Result) {
	delete(r.granted)
	delete(r.missing)
	r^ = {}
}

@(private)
Phase :: enum u8 {
	Idle,
	Waiting,
	Answered,
	Exchanged,
}

// port and deadline are public; the rest is private to this package.
Sign_In :: struct {
	port:           u16,
	deadline:       i64, // monotonic ns
	env:            ^Env,
	account:        string, // borrowed until signin_end
	config:         ^Client_Config, // borrowed until signin_end
	phase:          Phase,
	seen:           Seen, // scopes owned
	requested:      string, // owned
	expected:       [len(ALL_NEEDS)]Need,
	expected_count: int,
	listener:       Listener,
	state:          secret.Secret,
	verifier:       secret.Secret,
	code:           secret.Secret,
	redirect:       string, // owned
	tokens:         Tokens,
	expires_at:     i64,
	refusal:        [40]u8,
	refusal_n:      int,
	lost:           bool, // the code could not be kept
}

@(private)
now_ns :: proc() -> i64 {
	return time.tick_now()._nsec
}

@(private)
cancelled :: proc(env: ^Env) -> bool {
	return env.cancel != nil && sync.atomic_load(&env.cancel.flag) != 0
}

@(private)
tell :: proc(env: ^Env, parts: ..string) {
	if env.say == nil {return}
	line := strings.concatenate(parts, context.temp_allocator)
	env.say(env.ctx, line)
}

@(private)
post_transport :: proc(env: ^Env, url: string, form: []u8) -> Post_Result {
	if env.client == nil {return {failed = .Invalid_Request}}
	limits := transport.default_limits()
	limits.body = TOKEN_LIMIT
	limits.error_body = TOKEN_LIMIT
	limits.total = 30 * time.Second
	resp, f := transport.perform(
		env.client,
		{
			method = .POST,
			url = url,
			headers = {{"Content-Type", "application/x-www-form-urlencoded"}, {"Accept", "application/json"}},
			body = form,
			limits = limits,
			cancel = env.cancel,
		},
	)
	if f.code != .None {
		transport.response_destroy(&resp)
		return {failed = f.code, sent_unknown = f.delivery == .Unknown}
	}
	return {status = resp.status, body = resp.body, inner = resp}
}

@(private)
post :: proc(env: ^Env, url: string, form: []u8) -> Post_Result {
	if env.post != nil {return env->post(url, form)}
	return post_transport(env, url, form)
}

@(private)
random_secret :: proc() -> (secret.Secret, bool) {
	raw: [32]u8
	text: [43]u8
	crypto.rand_bytes(raw[:])
	_, err := base64.encode_into_buf(text[:], raw[:], base64.ENC_URL_TABLE, {.No_Padding})
	s, ok := secret.make_secret(string(text[:]))
	mem.zero_explicit(&raw, size_of(raw))
	mem.zero_explicit(&text, size_of(text))
	return s, ok && err == nil
}

@(private)
expect_need :: proc(s: ^Sign_In, need: Need) {
	for n in s.expected[:s.expected_count] {
		if n == need {return}
	}
	s.expected[s.expected_count] = need
	s.expected_count += 1
}

// The scopes to ask for and the needs that the result is judged against.
@(private)
plan_request :: proc(s: ^Sign_In, given: []Need) -> bool {
	held := ""
	if s.seen.state == .Active || s.seen.state == .Rejected {held = s.seen.scopes}
	for n in ALL_NEEDS {
		if allows(held, n) {expect_need(s, n)}
	}
	needs := given
	defaults := [3]Need{{.Gmail, .Reader}, {.Docs, .Reader}, {.Calendar, .Reader}}
	if len(needs) == 0 && s.expected_count == 0 {needs = defaults[:]}
	for n in needs {
		if _, ok := scopes_for(n); !ok {return false}
		expect_need(s, n)
	}
	ok: bool
	s.requested, ok = union_scopes(held, needs)
	return ok
}

@(private)
read_seen :: proc(env: ^Env, account: string) -> (Seen, bool) {
	sum, st := auth.inspect(env.store, SERVICE, account)
	if st == .Absent {return {}, true}
	if st != .Ok {return {}, false}
	delete(sum.subject)
	return {state = sum.state, generation = sum.generation, login = sum.login, scopes = sum.scopes}, true
}

@(private)
build_url :: proc(s: ^Sign_In, buffer: []u8) -> (string, bool) {
	challenge: [43]u8
	challenge_of(secret.expose(s.verifier), &challenge)
	w := Writer{buffer = buffer}
	put(&w, AUTH_URL)
	put(&w, "?")
	put_field(&w, "client_id", s.config.client_id, true)
	put_field(&w, "redirect_uri", s.redirect)
	put_field(&w, "response_type", "code")
	put_field(&w, "scope", s.requested)
	put_field(&w, "access_type", "offline")
	put_field(&w, "prompt", "consent select_account")
	put_field(&w, "state", secret.expose(s.state))
	put_field(&w, "code_challenge", string(challenge[:]))
	put_field(&w, "code_challenge_method", "S256")
	return string(buffer[:w.n]), !w.full
}

@(private)
port_text :: proc(port: u16, buffer: []u8) -> string {
	at := len(buffer)
	n := int(port)
	for {
		at -= 1
		buffer[at] = u8('0' + n % 10)
		n /= 10
		if n == 0 {break}
	}
	return string(buffer[at:])
}

// Reads the record, opens the listener and sends the user to Google.
signin_begin :: proc(s: ^Sign_In, env: ^Env, o: Sign_In_Options) -> Status {
	s^ = {env = env, account = o.account, config = o.config}
	if !CALLBACK_SUPPORTED {return .Unsupported}
	if env.store == nil || !env.store.open {return .Store_Failed}
	if o.config == nil {return .No_Client}
	read: bool
	s.seen, read = read_seen(env, o.account)
	if !read {return .Store_Failed}
	if !plan_request(s, o.needs) {return .Memory}

	bound, listening := listener_open(&s.listener, o.config.port)
	if !listening {return .Listen_Failed}
	s.port = bound
	state_ok, verifier_ok: bool
	s.state, state_ok = random_secret()
	s.verifier, verifier_ok = random_secret()
	digits: [8]u8
	redirect, err := strings.concatenate({"http://127.0.0.1:", port_text(bound, digits[:]), o.config.path})
	s.redirect = redirect
	if !state_ok || !verifier_ok || err != nil {return .Memory}

	buffer, berr := make([]u8, URL_LIMIT)
	if berr != nil {return .Memory}
	defer {
		mem.zero_explicit(raw_data(buffer), len(buffer))
		delete(buffer)
	}
	url, fits := build_url(s, buffer)
	if !fits {return .Client_Invalid}
	timeout := o.timeout > 0 ? o.timeout : DEFAULT_TIMEOUT
	s.deadline = now_ns() + i64(timeout)
	s.phase = .Waiting
	if o.no_browser {
		if env.say == nil {return .Browser_Failed}
		env.say(env.ctx, "Open this address in a browser to sign in:")
		env.say(env.ctx, url)
	} else if env.open == nil || !env.open(env.ctx, url) {
		return .Browser_Failed
	}
	return .Ok
}

@(private)
take_answer :: proc(ctx: rawptr, kind: Callback_Kind, value: string) {
	s := (^Sign_In)(ctx)
	if kind == .Code {
		ok: bool
		s.code, ok = secret.make_secret(value)
		s.lost = !ok
		return
	}
	if len(value) > len(s.refusal) {return}
	for i in 0 ..< len(value) {
		if value[i] != '_' && (value[i] < 'a' || value[i] > 'z') {return}
	}
	s.refusal_n = copy(s.refusal[:], value)
}

// Waits up to wait for the browser's answer. done ends the waiting; the status
// is then Ok for a code.
signin_poll :: proc(s: ^Sign_In, wait: time.Duration) -> (done: bool, st: Status) {
	if s.phase != .Waiting {return true, .Cancelled}
	stop :: proc(s: ^Sign_In) {
		listener_close(&s.listener)
		s.phase = .Idle
	}
	until := now_ns() + i64(max(wait, 0))
	for {
		if cancelled(s.env) {
			stop(s)
			return true, .Cancelled
		}
		now := now_ns()
		if now >= s.deadline {
			stop(s)
			return true, .Timed_Out
		}
		slice_ := max(min(i64(POLL_SLICE), until - now, s.deadline - now), 0)
		heard := listener_step(&s.listener, time.Duration(slice_), s.config.path, secret.expose(s.state), s, take_answer)
		switch heard {
		case .Code:
			if s.lost {
				stop(s)
				return true, .Memory
			}
			s.phase = .Answered
			return true, .Ok
		case .Refused:
			stop(s)
			name := string(s.refusal[:s.refusal_n])
			if name != "" {tell(s.env, "Google answered: ", name)}
			return true, name == "access_denied" ? .Denied : .Consent_Failed
		case .Too_Many:
			s.phase = .Idle
			return true, .Too_Many_Answers
		case .Nothing:
		}
		if now_ns() >= until {return false, .Ok}
	}
}

@(private)
status_of_token :: proc(r: Token_Result) -> Status {
	switch r {
	case .Ok:             return .Ok
	case .Grant_Refused:  return .Code_Refused
	case .Client_Refused: return .Client_Refused
	case .Service_Failed: return .Service_Failed
	case .Bad_Response:   return .Bad_Response
	case .Memory:         return .Memory
	}
	return .Bad_Response
}

// True when at least one requested scope, or one above it, was granted.
@(private)
any_granted :: proc(requested, granted: string) -> bool {
	rest := requested
	for rest != "" {
		end := strings.index_byte(rest, ' ')
		word := rest if end < 0 else rest[:end]
		if scope_held(granted, word) {return true}
		if end < 0 {break}
		rest = rest[end + 1:]
	}
	return false
}

// Spends the code, once.
signin_exchange :: proc(s: ^Sign_In) -> Status {
	if s.phase != .Answered {return .Cancelled}
	s.phase = .Idle
	env := s.env
	defer {
		secret.destroy(&s.code)
		secret.destroy(&s.verifier)
	}
	if cancelled(env) {return .Cancelled}
	buffer, err := make([]u8, FORM_LIMIT)
	if err != nil {return .Memory}
	defer {
		mem.zero_explicit(raw_data(buffer), len(buffer))
		delete(buffer)
	}
	config := s.config
	w := Writer{buffer = buffer}
	put_field(&w, "grant_type", "authorization_code", true)
	put_field(&w, "code", secret.expose(s.code))
	put_field(&w, "client_id", config.client_id)
	if config.client_private != nil {put_field(&w, "client_secret", secret.expose(config.client_private))}
	put_field(&w, "redirect_uri", s.redirect)
	put_field(&w, "code_verifier", secret.expose(s.verifier))
	if w.full {return .Bad_Response}

	now := env.now(env.ctx)
	answer := post(env, TOKEN_URL, buffer[:w.n])
	defer transport.response_destroy(&answer.inner)
	if answer.failed != .None {
		if answer.failed != .Cancelled {return .Network}
		if answer.sent_unknown {tell(env, "The request had left, so Google may already list noko.")}
		return .Cancelled
	}
	result := token_parse(answer.status, answer.body, true, &s.tokens)
	if result != .Ok {return status_of_token(result)}
	if !any_granted(s.requested, s.tokens.scopes) {
		tokens_destroy(&s.tokens)
		return .Nothing_Granted
	}
	sorted, ok := union_scopes(s.tokens.scopes, nil)
	if !ok {
		tokens_destroy(&s.tokens)
		return .Memory
	}
	delete(s.tokens.scopes)
	s.tokens.scopes = sorted
	s.expires_at = now + s.tokens.expires_in
	s.phase = .Exchanged
	return .Ok
}

// True when the scopes of another need of by already hold those of need.
@(private)
covered :: proc(need: Need, by: []Need) -> bool {
	wanted, ok := scopes_for(need)
	if !ok {return false}
	for other in by {
		if other == need {continue}
		held, _ := scopes_for(other)
		if all_held(held, wanted) {return true}
	}
	return false
}

// The whole result for granted, owned by the caller. On failure out is empty, so
// no truncated list is ever reported.
@(private)
prepare_result :: proc(s: ^Sign_In, granted: string, out: ^Result) -> bool {
	out^ = {}
	refused: [len(ALL_NEEDS)]Need
	count := 0
	for n in ALL_NEEDS {
		for e in s.expected[:s.expected_count] {
			if e == n && !allows(granted, n) {
				refused[count] = n
				count += 1
			}
		}
	}
	wanted: [len(ALL_NEEDS)]Need
	kept := 0
	for n in refused[:count] {
		if !covered(n, refused[:count]) {
			wanted[kept] = n
			kept += 1
		}
	}
	missing, merr := make([]Need, kept)
	if merr != nil {return false}
	copy(missing, wanted[:kept])
	text, terr := strings.clone(granted)
	if terr != nil {
		delete(missing)
		return false
	}
	out^ = {granted = text, expires_at = s.expires_at, missing = missing}
	return true
}

// A record that is there and names no login, so that it matches no observation.
@(private)
nameless :: proc(seen: Seen) -> bool {
	return seen.state != .Absent && seen.login == {}
}

// Writes the record, unless another sign-in or a revoke changed it since
// signin_begin.
signin_store :: proc(s: ^Sign_In, out: ^Result) -> Status {
	out^ = {}
	if s.phase != .Exchanged {return .Cancelled}
	s.phase = .Idle
	env := s.env
	env.unidentified = false
	config := s.config
	scopes := s.tokens.scopes
	when MUTANT == "scopes_requested" {
		scopes = s.requested
	}
	grant := auth.Grant {
		scopes         = scopes,
		client_id      = config.client_id,
		access         = s.tokens.access,
		refresh_key    = s.tokens.refresh_key,
		client_private = config.client_private,
		expires_at     = s.expires_at,
	}
	// Built before the record is written, so that a shortage of memory keeps the
	// earlier sign-in and a saved sign-in is always reported whole.
	prepared: Result
	if !prepare_result(s, scopes, &prepared) {return .Memory}
	published := false
	defer if !published {result_destroy(&prepared)}
	expect := auth.Observed{s.seen.state, s.seen.generation, s.seen.login}
	for _ in 0 ..= STORE_RETRIES {
		observed: Maybe(auth.Observed) = expect
		when MUTANT == "store_blind" {
			observed = nil
		}
		_, st := auth.put(env.store, SERVICE, s.account, grant, observed = observed)
		#partial switch st {
		case .Ok:
			out^ = prepared
			published = true
			return len(out.missing) > 0 ? .Partial : .Ok
		case .Conflict:
			now, read := read_seen(env, s.account)
			if !read {return .Unsaved}
			defer delete(now.scopes)
			if !may_replace(s.seen, now) {
				env.unidentified = nameless(now)
				return .Changed
			}
			expect = {now.state, now.generation, now.login}
		case:
			return .Unsaved
		}
	}
	return .Changed
}

// Closes and zeroes everything; safe at any step and twice.
signin_end :: proc(s: ^Sign_In) {
	listener_close(&s.listener)
	secret.destroy(&s.state)
	secret.destroy(&s.verifier)
	secret.destroy(&s.code)
	tokens_destroy(&s.tokens)
	delete(s.seen.scopes)
	delete(s.requested)
	delete(s.redirect)
	s^ = {}
}

sign_in :: proc(env: ^Env, o: Sign_In_Options, out: ^Result) -> Status {
	out^ = {}
	s: Sign_In
	defer signin_end(&s)
	if st := signin_begin(&s, env, o); st != .Ok {return st}
	for {
		done, st := signin_poll(&s, POLL_SLICE)
		if !done {continue}
		if st != .Ok {return st}
		break
	}
	if st := signin_exchange(&s); st != .Ok {return st}
	return signin_store(&s, out)
}

@(private)
refresh_grant :: proc(ctx: rawptr, g: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	env := (^Env)(ctx)
	env.detail, env.code = .Ok, .None
	buffer, err := make([]u8, FORM_LIMIT)
	if err != nil {
		env.detail = .Memory
		return .Failed
	}
	defer {
		mem.zero_explicit(raw_data(buffer), len(buffer))
		delete(buffer)
	}
	w := Writer{buffer = buffer}
	put_field(&w, "grant_type", "refresh_token", true)
	put_field(&w, "refresh_token", secret.expose(g.refresh_key))
	put_field(&w, "client_id", g.client_id)
	if g.client_private != nil {put_field(&w, "client_secret", secret.expose(g.client_private))}
	if w.full {
		env.detail = .Bad_Response
		return .Failed
	}
	now := env.now(env.ctx)
	answer := post(env, TOKEN_URL, buffer[:w.n])
	defer transport.response_destroy(&answer.inner)
	if answer.failed != .None {
		env.code = answer.failed
		when MUTANT == "network_rejects" {
			return .Rejected
		}
		return answer.failed == .Cancelled ? .Cancelled : .Failed
	}
	tokens: Tokens
	defer tokens_destroy(&tokens)
	env.detail = token_parse(answer.status, answer.body, false, &tokens)
	#partial switch env.detail {
	case .Ok:
	case .Grant_Refused:
		return .Rejected
	case:
		return .Failed
	}
	out.access, tokens.access = tokens.access, nil
	out.refresh_key, tokens.refresh_key = tokens.refresh_key, nil
	out.expires_at = now + tokens.expires_in
	return .Ok
}

// What auth needs to refresh a Google account. env must outlive it.
acquisition :: proc(env: ^Env, account: string, rejected: u64) -> auth.Acquire {
	return {
		service = SERVICE,
		account = account,
		now = proc(ctx: rawptr) -> i64 {
			env := (^Env)(ctx)
			return env.now(env.ctx)
		},
		refresh = refresh_grant,
		cancelled = proc(ctx: rawptr) -> bool {return cancelled((^Env)(ctx))},
		ctx = env,
		rejected = rejected,
	}
}

@(private)
status_of_acquire :: proc(env: ^Env, st: auth.Status) -> Status {
	#partial switch st {
	case .Ok:             return .Ok
	case .Absent:         return .Not_Signed_In
	case .Revoked:        return .Revoked
	case .Login_Required: return .Sign_In_Again
	case .Busy:           return .Busy
	case .Cancelled:      return .Cancelled
	case .Memory:         return .Memory
	case .Unsupported:    return .Unsupported
	case .Refresh_Failed:
		if env.code != .None {return .Network}
		if env.detail != .Ok {return status_of_token(env.detail)}
		return .Bad_Response
	}
	return .Store_Failed
}

// The state of an account as far as it needs no request.
@(private)
usable :: proc(env: ^Env, account: string) -> (auth.Summary, Status) {
	if env.store == nil || !env.store.open {return {}, .Not_Signed_In}
	sum, st := auth.inspect(env.store, SERVICE, account)
	#partial switch st {
	case .Ok:
	case .Absent:
		return {}, .Not_Signed_In
	case:
		return {}, .Store_Failed
	}
	#partial switch sum.state {
	case .Revoked:  return sum, .Revoked
	case .Rejected: return sum, .Sign_In_Again
	case .Absent:   return sum, .Not_Signed_In
	}
	return sum, .Ok
}

// What the record that supplies a token must hold.
@(private)
Policy :: struct {
	need:    Need,
	literal: string, // a scope that must be named itself; "" for none
	denied:  bool, // the record did not allow the need
}

@(private)
policy_allows :: proc(ctx: rawptr, scopes: string) -> bool {
	p := (^Policy)(ctx)
	if allows(scopes, p.need) && (p.literal == "" || has_scope(scopes, p.literal)) {return true}
	p.denied = true
	return false
}

// A token that allows need, for a connector. The caller destroys the lease.
// literal, when set, must be one of the stored scopes itself: a wider scope does
// not stand in for it. A command that renews passes the login of its first lease
// as bound: another sign-in is then .Replaced, and nothing of it is used or
// refreshed. Both are checked on the record that supplies the token.
lease :: proc(env: ^Env, account: string, need: Need, rejected: u64 = 0, bound: Maybe(auth.Login) = nil, literal := "") -> (auth.Lease, Status) {
	if env.store == nil || !env.store.open {return {}, .Not_Signed_In}
	env.detail, env.code = .Ok, .None
	// lifetime: read by acquire only, which ends before this frame does.
	policy := Policy{need = need, literal = literal}
	a := acquisition(env, account, rejected)
	a.bound, a.allows, a.allows_ctx = bound, policy_allows, &policy
	got, ast := auth.acquire(env.store, a)
	// Only the binding and the policy answer .Conflict here.
	if ast == .Conflict {return got, policy.denied ? .Scope_Missing : .Replaced}
	return got, status_of_acquire(env, ast)
}

// A usable token; force refreshes it even when it is not yet due.
@(private)
obtain :: proc(env: ^Env, account: string, force: bool) -> Status {
	sum, st := usable(env, account)
	defer auth.summary_destroy(&sum)
	if st != .Ok {return st}
	env.detail, env.code = .Ok, .None
	got, ast := auth.acquire(env.store, acquisition(env, account, force ? sum.generation : 0))
	auth.lease_destroy(&got)
	return status_of_acquire(env, ast)
}

// Forces one refresh.
refresh :: proc(env: ^Env, account: string) -> Status {
	return obtain(env, account, true)
}

// Removes the local tokens only.
logout :: proc(env: ^Env, account: string) -> Status {
	if env.store == nil || !env.store.open {return .Not_Signed_In}
	#partial switch auth.delete_account(env.store, SERVICE, account) {
	case .Ok:          return .Ok
	case .Absent:      return .Not_Signed_In
	case .Busy:        return .Busy
	case .Unsupported: return .Unsupported
	}
	return .Store_Failed
}

@(private)
Revocation :: struct {
	env:       ^Env,
	account:   string,
	confirmed: bool,
}

@(private)
revoke_remote :: proc(ctx: rawptr, g: ^auth.Grant) -> bool {
	r := (^Revocation)(ctx)
	env := r.env
	token := secret.expose(g.refresh_key)
	if token == "" {token = secret.expose(g.access)}
	buffer, err := make([]u8, FORM_LIMIT)
	answer: Post_Result
	if err == nil {
		defer {
			mem.zero_explicit(raw_data(buffer), len(buffer))
			delete(buffer)
		}
		w := Writer{buffer = buffer}
		put_field(&w, "token", token, true)
		if !w.full {answer = post(env, REVOKE_URL, buffer[:w.n])}
	}
	defer transport.response_destroy(&answer.inner)
	if answer.failed == .None && answer.status == 200 {
		r.confirmed = true
		tell(env, "Google confirmed: the access of \"", r.account, "\" ended. Other noko accounts of the same Google user and client ended too.")
		return true
	}
	if answer.failed == .None && answer.status == 400 {
		doc: Json
		root, ok := json_open(&doc, answer.body)
		defer json_close(&doc)
		name, _ := text_member(root, "error")
		if ok && name == "invalid_token" {
			r.confirmed = true
			tell(env, "Google no longer knew this sign-in.")
			return true
		}
	}
	tell(env, "Google did not confirm. The local sign-in of \"", r.account, "\" is kept. Try again, or remove only the local copy: noko google auth logout --account ", r.account)
	return false
}

// States Google's answer before the local record changes, and keeps the record
// unless Google confirmed or no longer knew the token.
revoke :: proc(env: ^Env, account: string) -> Status {
	sum, st := usable(env, account)
	defer auth.summary_destroy(&sum)
	return revoke_seen(env, account, {sum.state, sum.generation, sum.login}, st)
}

// Said by auth.revoke under the lock, after it accepted the rejected record and
// before it rewrites it. ctx is the Revocation of revoke_seen.
@(private)
say_refused :: proc(ctx: rawptr) {
	r := (^Revocation)(ctx)
	tell(r.env, "Google already refuses the sign-in of \"", r.account, "\", so there is nothing to revoke there.")
}

// The rest of revoke, for the record as usable saw it. The store compares it
// under the lock: a sign-in that replaced it is left alone, Google is not asked
// about it and nothing is said about it.
@(private)
revoke_seen :: proc(env: ^Env, account: string, seen: auth.Observed, st: Status) -> Status {
	// lifetime: env and account outlive this frame, and auth.revoke calls back
	// only before it returns.
	r := Revocation{env = env, account = account}
	env.unidentified = false
	// The store left the record alone; why decides what the user can do.
	left :: proc(env: ^Env, account: string) -> Status {
		now, read := read_seen(env, account)
		defer delete(now.scopes)
		env.unidentified = read && nameless(now)
		return .Replaced
	}
	#partial switch st {
	case .Ok:
	case .Sign_In_Again:
		#partial switch auth.revoke(env.store, SERVICE, account, nil, &r, observed = seen, rejected_notice = say_refused) {
		case .Ok:
			return .Ok
		case .Busy:     return .Busy
		case .Conflict: return left(env, account)
		case .Absent:   return .Not_Signed_In
		}
		return .Store_Failed
	case:
		return st
	}
	keep := true
	when MUTANT == "revoke_forgets" {
		keep = false
	}
	#partial switch auth.revoke(env.store, SERVICE, account, revoke_remote, &r, keep, seen) {
	case .Ok:
		return .Ok
	case .Conflict:
		return left(env, account)
	case .Remote_Revoke_Failed:
		return .Revoke_Failed
	case .Busy:
		return .Busy
	case .Absent:
		return .Not_Signed_In
	}
	if r.confirmed {
		tell(env, "Google ended the access, but the local record of \"", account, "\" could not be changed.")
	}
	return .Store_Failed
}

@(private)
write_needs :: proc(b: ^strings.Builder, needs: []Need) {
	for n in needs {
		buf: [32]u8
		strings.write_string(b, " --service ")
		strings.write_string(b, need_text(n, buf[:]))
	}
}

// For a .Changed or .Replaced that Env.unidentified marks. Running the command
// again meets the same record, so the user removes the local copy and signs in
// anew. Nothing is removed for them.
unidentified_message :: proc(b: ^strings.Builder, account: string, needs: []Need) {
	w :: strings.write_string
	w(b, "The saved sign-in of \"")
	w(b, account)
	w(b, "\" has no login identity, because an earlier noko wrote it, so noko cannot tell whether it is the one this command started with. It was left unchanged, and another try gives the same answer. Check the account: noko google auth accounts. Then remove the local copy: noko google auth logout --account ")
	w(b, account)
	w(b, ". Then sign in again: noko google auth login --account ")
	w(b, account)
	write_needs(b, needs)
	w(b, ". Logout does not end the access that Google granted: noko stays listed at https://myaccount.google.com/permissions")
}

// The text for a failure, naming the command that helps.
message :: proc(b: ^strings.Builder, st: Status, account: string, needs: []Need) {
	login :: proc(b: ^strings.Builder, account: string, needs: []Need) {
		strings.write_string(b, "Run: noko google auth login --account ")
		strings.write_string(b, account)
		write_needs(b, needs)
	}
	quoted :: proc(b: ^strings.Builder, account: string) {
		strings.write_byte(b, '"')
		strings.write_string(b, account)
		strings.write_byte(b, '"')
	}
	w :: strings.write_string
	switch st {
	case .Ok:
		w(b, "ok")
	case .Store_Failed:
		w(b, "The credential store could not be used.")
	case .Unsaved:
		w(b, "Google signed you in, but the result could not be saved. Google still lists noko: remove it at https://myaccount.google.com/permissions")
	case .Changed:
		w(b, "The sign-in of ")
		quoted(b, account)
		w(b, " changed while you signed in, so it was left as it is. ")
		login(b, account, needs)
	case .Memory:
		w(b, "Out of memory.")
	case .Unsupported:
		w(b, "Google sign-in is not supported on this system.")
	case .No_Client:
		w(b, "There is no client file.")
	case .Client_Unsafe:
		w(b, "The client file is not private.")
	case .Client_Invalid:
		w(b, "The client file is not a Google OAuth client file.")
	case .Client_Redirect:
		w(b, "The client file has no usable redirect address. Register http://127.0.0.1:PORT/PATH for a Web client.")
	case .Client_Refused:
		w(b, "Google refused the OAuth client. Check the client file.")
	case .Listen_Failed:
		w(b, "The callback port on 127.0.0.1 could not be opened.")
	case .Browser_Failed:
		w(b, "The browser could not be opened. Try --no-browser.")
	case .Not_Signed_In:
		w(b, "There is no Google sign-in for ")
		quoted(b, account)
		w(b, ". ")
		login(b, account, needs)
	case .Sign_In_Again:
		w(b, "Google no longer accepts the sign-in of ")
		quoted(b, account)
		w(b, ". ")
		login(b, account, nil)
	case .Revoked:
		w(b, "The access of ")
		quoted(b, account)
		w(b, " was revoked. ")
		login(b, account, needs)
	case .Scope_Missing:
		w(b, "The Google account ")
		quoted(b, account)
		w(b, " has not allowed ")
		for n, i in needs {
			buf: [32]u8
			if i > 0 {w(b, ", ")}
			w(b, need_text(n, buf[:]))
		}
		w(b, ". ")
		login(b, account, needs)
	case .Denied:
		w(b, "The sign-in was refused in the browser.")
	case .Consent_Failed:
		w(b, "Google did not complete the sign-in.")
	case .Nothing_Granted:
		w(b, "Google granted none of the requested services. Nothing was changed.")
	case .Code_Refused:
		w(b, "Google refused the sign-in code. Sign in again.")
	case .Network:
		w(b, "Google was not reached. The sign-in of ")
		quoted(b, account)
		w(b, " is unchanged. Try again.")
	case .Service_Failed:
		w(b, "Google could not answer. Nothing was changed. Try again later.")
	case .Bad_Response:
		w(b, "Google sent an answer that noko does not understand. Nothing was changed.")
	case .Timed_Out:
		w(b, "No answer arrived from the browser in time.")
	case .Busy:
		w(b, "Another noko process is using this account. Try again.")
	case .Too_Many_Answers:
		w(b, "Too many wrong answers arrived at the callback address. Sign in again.")
	case .Revoke_Failed:
		w(b, "Google did not confirm the revoke. The local sign-in of ")
		quoted(b, account)
		w(b, " is kept.")
	case .Partial:
		w(b, "Saved, but Google did not allow every service. ")
		login(b, account, needs)
	case .Cancelled:
		w(b, "Cancelled.")
	case .Replaced:
		w(b, "Another sign-in of ")
		quoted(b, account)
		w(b, " replaced the one this command started with, so it was left alone. Run the command again.")
	}
}
