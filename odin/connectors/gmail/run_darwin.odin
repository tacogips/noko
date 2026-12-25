#+build darwin
package gmail

// Bounded execution of one admitted read. The host builds Env. A shipping
// Env has no context and no transport, so every route is refused before any
// effect. A host that holds a sign-in gives Env a connector transport client,
// a bearer and renew; only a build with GMAIL_FIXTURE set can instead carry a
// loopback port, and only the test harness fills it.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import registry "../registry"
import secret "../secret"
import transport "../transport"

INVOCATION_LIMIT ::30 * time.Second
REQUEST_LIMIT :: 5 * time.Second

// Trusted host state. Nothing in it comes from arguments or mail.
Env :: struct {
	ctx:        ^Context,
	port:       int, // numeric loopback listener, zero means no transport
	token:      string, // synthetic bearer
	store_root: string, // private directory
	stop_after: int, // fixture cancellation after this many committed pages
	step:       i64, // fixture clock advance per request
	requests:   int,
	bytes:      int, // response bytes received this invocation
	ledger:     Ledger, // stays empty, a running collection keeps its borrow local
	client:     ^transport.Client, // owned by the host; nil means no sign-in
	// lifetime: borrowed from the host, which owns the token until it replaces it
	// through renew or ends the run. Never freed here.
	bearer:     secret.Secret,
	// The rest is zero in the fixture configuration, which then behaves as
	// before.
	renew:        proc(env: ^Env, rejected: bool) -> Status, // nil: the bearer is fixed
	// lifetime: owned by the host, which keeps it alive while env is used
	user:         rawptr,
	renewals:     int, // counts new bearers; written by renew
	// lifetime: owned by the host, may be nil, set from a signal handler
	cancel:       ^transport.Cancel,
	invocation:   time.Duration, // 0: INVOCATION_LIMIT
	request:      time.Duration, // 0: REQUEST_LIMIT
	bind_mailbox: bool, // a collection checks the mailbox
	http:         int, // status of the last answer, 0 if none
	reason:       Reason, // why the last failure happened, if known
}

transport_present :: proc(env: ^Env) -> bool {
	return env.client != nil || (FIXTURE && env.port > 0)
}

@(private)
is_cancelled :: proc(env: ^Env) -> bool {
	return env.cancel != nil && sync.atomic_load(&env.cancel.flag) != 0
}

@(private)
invocation_limit :: proc(env: ^Env) -> time.Duration {
	return env.invocation if env.invocation != 0 else INVOCATION_LIMIT
}

// One read. A host with a sign-in renews the token when it is due, and once
// more after a 401. A 403 never renews and never repeats. Each attempt is one
// request with its own reservation.
fetch :: proc(env: ^Env, target: string, cap: int, allocator: mem.Allocator, exact := false, ledger: ^Ledger = nil) -> (body: []u8, st: Status) {
	if !transport_present(env) {return nil, .Unimplemented}
	for attempt in 0 ..< 2 {
		if env.renew != nil {
			if rst := env.renew(env, attempt == 1); rst != .Ok {return nil, rst}
		}
		body, st = fetch_once(env, target, cap, allocator, exact, ledger)
		when MUTANT == "renew_never" {
			return
		}
		again := env.http == 401
		when MUTANT == "renew_forbidden" {
			again = env.http == 401 || env.http == 403
		}
		if st != .Auth || !again || env.renew == nil {return}
	}
	return
}

// One bounded GET with no redirect and one attempt, so that one reservation
// pays for exactly one request.
// exact asks for the whole cap. A shorter allowance is refused as Limit before
// any request leaves, so a part is never read under a cap that could cut it.
// Only a collection passes a ledger. Other reads have no durable budget.
@(private)
fetch_once :: proc(env: ^Env, target: string, cap: int, allocator: mem.Allocator, exact: bool, ledger: ^Ledger) -> (body: []u8, st: Status) {
	env.http = 0
	env.reason = .None
	if is_cancelled(env) {return nil, .Cancelled}
	client := env.client
	// Read here and nowhere else, after any renewal.
	bearer := env.bearer
	base, authority: string
	if client != nil {
		family, found := registry.find("gmail")
		if !found {return nil, .Unimplemented}
		authority = family.credential_hosts[0]
		base = fmt.tprintf("https://%s", family.hosts[0])
	}
	// The fixture client lives only for this request.
	local: transport.Client
	local_bearer: secret.Secret
	defer {
		transport.client_close(&local)
		secret.destroy(&local_bearer)
	}
	when FIXTURE {
		grants := [1]transport.Test_Grant{{host = "127.0.0.1", address = {127, 0, 0, 1}, port = u16(env.port), plain = true}}
		setup := transport.Test_Setup{grants = grants[:]}
		hosts := [1]string{"127.0.0.1"}
		if client == nil {
			if env.port > int(max(u16)) {return nil, .Unimplemented}
			if transport.client_open(&local, {hosts = hosts[:], test = &setup}) != .None {return nil, .Transport}
			client = &local
			authority = fmt.tprintf("127.0.0.1:%d", env.port)
			base = fmt.tprintf("http://%s", authority)
			local_bearer, _ = secret.make_secret(env.token)
			bearer = local_bearer
		}
	}
	if env.requests >= MAX_REQUESTS {return nil, .Limit}
	// The total budget bounds every body while it is read.
	remaining := MAX_RESPONSE_TOTAL - env.bytes
	if remaining <= 0 || (exact && cap > remaining) {return nil, .Limit}
	limit := min(cap, remaining)
	idle: Ledger
	budget := ledger if ledger != nil else &idle
	// The durable reservation commits before the request leaves.
	granted, rst := ledger_reserve(budget, limit, exact)
	if rst != .Ok {return nil, rst}
	limit = granted
	env.requests += 1
	if env.ctx != nil {env.ctx.now += env.step}
	wait := env.request if env.request != 0 else REQUEST_LIMIT
	limits := transport.default_limits()
	limits.body = u64(limit)
	// Read so that the reason of a refusal is known. It is never printed.
	limits.error_body = MAX_ERROR_BODY
	limits.connect, limits.head, limits.idle = wait, wait, wait
	req := transport.Request {
		method     = .GET,
		url        = fmt.tprintf("%s%s", base, target),
		limits     = limits,
		cancel     = env.cancel,
		credential = transport.Credential{host = authority, header = "Authorization", prefix = "Bearer ", value = bearer},
	}
	resp, fail := transport.perform(client, req)
	defer transport.response_destroy(&resp)
	if fail.code != .None {
		env.http = fail.status
		// Bytes seen are unknown, so the whole reservation is charged.
		if sst := ledger_settle(budget, 0, true); sst != .Ok {return nil, sst}
		if fail.code == .Rate_Limited || fail.status == 429 {env.reason = .Rate}
		switch {
		case fail.code == .Cancelled:
			return nil, .Cancelled
		case fail.code == .Timeout:
			return nil, .Timeout
		case fail.status == 401 || fail.status == 403:
			return nil, .Auth
		case fail.status >= 400:
			return nil, .Http
		case fail.code == .Too_Large:
			return nil, .Limit
		case fail.code == .Encoding:
			return nil, .Bad_Response
		}
		return nil, .Transport
	}
	env.http = resp.status
	if sst := ledger_settle(budget, len(resp.body), false); sst != .Ok {return nil, sst}
	if resp.status != 200 {
		env.reason = reason_of_body(resp.status, resp.body)
		switch resp.status {
		case 401:
			return nil, .Auth
		case 403:
			// A rate limit is not a matter of signing in again.
			return nil, .Http if env.reason == .Rate else .Auth
		}
		return nil, .Http
	}
	copied := make([]u8, len(resp.body), allocator)
	if copied == nil && len(resp.body) > 0 {return nil, .Storage}
	copy(copied, resp.body)
	env.bytes += len(copied)
	return copied, .Ok
}

@(private)
store_path :: proc(env: ^Env) -> string {
	return fmt.tprintf("%s/gmail.db", env.store_root)
}

// execute runs one request. out receives the JSON result of a success.
execute :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	if st := admit(env.ctx, req, transport_present(env)); st != .Ok {return st}
	defer free_all(context.temp_allocator)
	st := dispatch(env, req, out)
	// Output is never truncated into success.
	if st == .Ok && strings.builder_len(out^) > MAX_OUTPUT {
		strings.builder_reset(out)
		return .Limit
	}
	return st
}

@(private)
dispatch :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	switch req.op {
	case .Message_Get:
		return run_message_get(env, req, out)
	case .Messages_List, .Messages_Search:
		return run_list(env, req, out)
	case .Collect, .Resume:
		return run_collect(env, req, out)
	case .Digest:
		return run_digest(env, req, out)
	case .Profile, .Labels, .Thread_Get, .Threads_List, .Attachment_Get:
		return run_route(env, req, out)
	case .None:
	}
	return .Unimplemented
}

// run_route performs one masked GET for a single page read and projects it.
@(private)
run_route :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	target: string
	cap := MAX_LIST_BODY
	ok := true
	if req.op == .Attachment_Get && len(req.save) > 0 {
		exists := !save_absent(req.save)
		when MUTANT == "save_replaces" {
			exists = false
		}
		// Refused before any request, so nothing is downloaded in vain.
		if exists {
			env.reason = .File_Exists
			return .Invalid
		}
	}
	#partial switch req.op {
	case .Profile:
		target = profile_target(context.temp_allocator)
	case .Labels:
		target = labels_target(context.temp_allocator)
	case .Thread_Get:
		target, ok = thread_target(req.id, context.temp_allocator)
	case .Threads_List:
		target, ok = threads_target(req.first, req.after, req.q, req.has_q, context.temp_allocator)
	case .Attachment_Get:
		target, ok = attachment_target(req.message, req.id, context.temp_allocator)
		cap = MAX_ENVELOPE
	case:
		return .Unimplemented
	}
	if !ok {return .Invalid}
	body, st := fetch(env, target, cap, context.temp_allocator)
	if st != .Ok {return st}
	if req.op == .Attachment_Get && len(req.save) > 0 {return save_attachment(env, req, body, out)}
	strings.write_string(out, "{\"ok\":true,\"data\":")
	pst: Status
	#partial switch req.op {
	case .Profile:
		pst = project_profile(body, out)
	case .Labels:
		pst = project_labels(body, out)
	case .Thread_Get:
		pst = project_thread(body, req.id, out)
	case .Threads_List:
		pst = project_threads(body, req.first, out)
	case .Attachment_Get:
		pst = project_attachment(body, req.message, req.id, out)
	}
	if pst != .Ok {return pst}
	strings.write_byte(out, '}')
	return .Ok
}

// Decodes the whole attachment and writes it to the new file of --save.
@(private)
save_attachment :: proc(env: ^Env, req: Request, body: []u8, out: ^strings.Builder) -> Status {
	// There is no message detail here to state a size.
	data, dst := decode_envelope(body, -1, context.allocator, MAX_ATTACHMENT)
	if dst != .Ok {return dst}
	defer delete(data, context.allocator)
	st, reason := save_new(req.save, data)
	if st != .Ok {
		env.reason = reason
		return st
	}
	strings.write_string(out, "{\"ok\":true,\"data\":{\"messageId\":")
	write_json_string(out, req.message)
	strings.write_string(out, ",\"id\":")
	write_json_string(out, req.id)
	strings.write_byte(out, ',')
	write_count_pair(out, "size", len(data))
	strings.write_string(out, ",\"path\":")
	write_json_string(out, req.save)
	strings.write_string(out, "}}")
	return .Ok
}

@(private)
run_message_get :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	target, ok := message_target(req.id, context.temp_allocator)
	if !ok {return .Invalid}
	body, st := fetch(env, target, MAX_METADATA, context.temp_allocator)
	if st != .Ok {return st}
	m, pst := project_message(body, req.id, context.temp_allocator)
	if pst != .Ok {return pst}
	strings.write_string(out, "{\"ok\":true,\"data\":")
	message_json(out, m)
	strings.write_byte(out, '}')
	return .Ok
}

@(private)
run_list :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	target, ok := list_target(req.first, req.after, req.q, req.has_q, context.temp_allocator)
	if !ok {return .Invalid}
	body, st := fetch(env, target, MAX_LIST_BODY, context.temp_allocator)
	if st != .Ok {return st}
	refs, next, pst := project_refs(body, req.first, context.temp_allocator)
	if pst != .Ok {return pst}
	strings.write_string(out, "{\"ok\":true,\"data\":{\"messages\":[")
	for r, i in refs {
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_string(out, "{\"id\":")
		write_json_string(out, r.id)
		strings.write_string(out, ",\"threadId\":")
		write_json_string(out, r.thread)
		strings.write_byte(out, '}')
	}
	strings.write_byte(out, ']')
	if len(next) > 0 {
		strings.write_string(out, ",\"nextPageToken\":")
		write_json_string(out, next)
	}
	strings.write_string(out, "}}")
	return .Ok
}

@(private)
run_digest :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	store, st := store_open(store_path(env), false)
	if st != .Ok {
		env.reason = .Not_Collected
		return .Invalid
	}
	defer store_close(&store)
	key := collection_key(env.ctx.principal, req, context.temp_allocator)
	c, found, lst := store_load(&store, key, context.allocator)
	if lst != .Ok {return lst}
	if !found {
		env.reason = .Not_Collected
		return .Invalid
	}
	defer collection_destroy(&c)
	text := digest(&c, context.temp_allocator)
	strings.write_string(out, "{\"ok\":true,\"data\":")
	strings.write_string(out, text)
	strings.write_byte(out, '}')
	return .Ok
}

@(private)
cancelled_at :: proc(env: ^Env, committed: int) -> bool {
	if is_cancelled(env) {return true}
	return env.stop_after > 0 && committed >= env.stop_after
}

// reconcile_commit closes the handle, opens a fresh one in place and asks the
// head whether the uncertain page landed. Only a proven commit returns Ok. A
// head that never moved returns Storage and a moved one returns Stale. Both
// stop the run and a resume starts from the durable head. The ledger borrow is
// detached while the handle is closed and returns, epoch intact, only with Ok.
@(private)
reconcile_commit :: proc(env: ^Env, store: ^Store, ledger: ^Ledger, key: string, before: u64, pg: Page) -> Status {
	borrow := ledger^
	ledger^ = {}
	store_close(store)
	fresh, ost := store_open(store_path(env), true)
	if ost != .Ok {return .Storage}
	store^ = fresh
	st := store_reconcile(store, key, before, pg)
	if st == .Ok {ledger^ = borrow}
	return st
}

// stage_part plans one part and downloads it only when it is a known text part
// that fits the cap. The reservation of the whole envelope is charged inside
// fetch before the request leaves. The decoded bytes are never held, only the
// bounded prefix, and it is freed before return.
@(private)
stage_part :: proc(env: ^Env, ledger: ^Ledger, req: Request, message: string, p: Part, staged: ^[dynamic]Attachment, start: time.Tick, committed: int) -> Status {
	if len(staged) >= MAX_PAGE_ATTACHMENTS {return .Limit}
	status, download := plan_part(p)
	if !download {
		append(staged, attachment_of(message, p, status))
		return .Ok
	}
	target, tok := attachment_target(message, p.key, context.temp_allocator)
	if !tok {return .Bad_Response}
	if authority_of(env.ctx, req) != .Granted {return .Denied}
	if cancelled_at(env, committed) {return .Cancelled}
	if time.tick_since(start) > invocation_limit(env) {return .Timeout}
	body, fst := fetch(env, target, envelope_cap(p.size), context.allocator, true, ledger)
	if fst != .Ok {return fst}
	prefix, dst := decode_envelope(body, p.size, context.allocator)
	delete(body, context.allocator)
	if dst != .Ok {return dst}
	defer delete(prefix, context.allocator)
	append(staged, attachment_extract(message, p, prefix, context.temp_allocator))
	return .Ok
}

// The mailbox behind the current token must be the one that was first bound to
// the account name. It is read again only after a renewal, which may have
// brought the token of another user. The request is budgeted like every other.
@(private)
bind_current :: proc(env: ^Env, store: ^Store, ledger: ^Ledger, req: Request, start: time.Tick, bound: ^int) -> Status {
	if !env.bind_mailbox || bound^ == env.renewals {return .Ok}
	if authority_of(env.ctx, req) != .Granted {return .Denied}
	if time.tick_since(start) > invocation_limit(env) {return .Timeout}
	body, fst := fetch(env, profile_target(context.temp_allocator), MAX_METADATA, context.temp_allocator, ledger = ledger)
	if fst != .Ok {return fst}
	value, o, ok := parse_object(body, MAX_METADATA, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	p, pst := profile_fields(o)
	if pst != .Ok {return pst}
	if !p.has_address {return .Bad_Response}
	if st := store_bind_mailbox(store, req.account, p.address); st != .Ok {
		if st == .Denied {env.reason = .Other_Mailbox}
		return st
	}
	// Set after the read: the answer belongs to the token of its last attempt.
	bound^ = env.renewals
	return .Ok
}

@(private)
run_collect :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	store, sst := store_open(store_path(env), true)
	if sst != .Ok {return sst}
	defer store_close(&store)
	key := collection_key(env.ctx.principal, req, context.temp_allocator)
	if req.op == .Collect {
		if st := store_create(&store, key); st != .Ok {
			if st == .Invalid {env.reason = .Already_Collected}
			return st
		}
	}
	c, found, lst := store_load(&store, key, context.allocator)
	if lst != .Ok {return lst}
	if !found {
		env.reason = .Not_Collected
		return .Invalid
	}
	defer collection_destroy(&c)
	// Budgets are durable. Recovery charges a reservation that a crash left.
	// The ledger borrows store and key, so it lives and ends in this frame.
	ledger: Ledger
	if bst := ledger_begin(&ledger, &store, key, c.gen); bst != .Ok {return bst}
	defer ledger = {}
	start := time.tick_now()
	committed := 0
	bound := -1
	for !c.done {
		// Committed pages of the whole collection, so a restart cannot reset it.
		if c.gen >= MAX_PAGES {return .Limit}
		if time.tick_since(start) > invocation_limit(env) {return .Timeout}
		if st := page_admit(&c, authority_of(env.ctx, req), cancelled_at(env, committed)); st != .Ok {return st}
		if mst := bind_current(env, &store, &ledger, req, start, &bound); mst != .Ok {return mst}
		before, cursor := c.gen, strings.clone(c.cursor, context.temp_allocator)
		target, tok := list_target(req.first, cursor, req.q, true, context.temp_allocator)
		if !tok {return .Invalid}
		// Authority and the deadline are rechecked before each request.
		if authority_of(env.ctx, req) != .Granted {return .Denied}
		body, st := fetch(env, target, MAX_LIST_BODY, context.temp_allocator, ledger = &ledger)
		if st != .Ok {return st}
		refs, next, pst := project_refs(body, req.first, context.temp_allocator)
		if pst != .Ok {return pst}
		// References are charged as soon as they are projected, repeats included.
		if rst := ledger_refs(&ledger, len(refs)); rst != .Ok {return rst}
		staged := make([dynamic]Item, 0, len(refs), context.temp_allocator)
		staged_att := make([dynamic]Attachment, 0, 0, context.temp_allocator)
		for r in refs {
			if _, have := find_row(&c, r.id); have {continue}
			dup := false
			for s in staged {
				if s.id == r.id {dup = true}
			}
			if dup {continue}
			mt, mok := detail_target(r.id, context.temp_allocator)
			if !mok {return .Bad_Response}
			if authority_of(env.ctx, req) != .Granted {return .Denied}
			if time.tick_since(start) > invocation_limit(env) {return .Timeout}
			mbody, mst := fetch(env, mt, MAX_DETAIL, context.temp_allocator, ledger = &ledger)
			if mst != .Ok {return mst}
			m, parts, mpst := project_detail(mbody, r.id, context.temp_allocator)
			if mpst != .Ok {return mpst}
			if m.thread != r.thread {return .Bad_Response}
			append(&staged, Item{m.id, m.thread, m.snippet})
			// Every attachment of this message is staged before the page can
			// commit. Any failure returns here and nothing of the page lands.
			for p in parts {
				if ast := stage_part(env, &ledger, req, r.id, p, &staged_att, start, committed); ast != .Ok {return ast}
			}
		}
		// A renewal inside this page may have changed the mailbox.
		if mst := bind_current(env, &store, &ledger, req, start, &bound); mst != .Ok {return mst}
		pg := Page{gen = before, cursor = cursor, items = staged[:], next = next, attachments = staged_att[:]}
		if cst := page_commit(&c, pg, authority_of(env.ctx, req), cancelled_at(env, committed)); cst != .Ok {return cst}
		if wst, uncertain := store_commit_page(&store, key, before, pg, &c); wst != .Ok {
			if !uncertain {return wst}
			// The reply was lost. Reopen and read the head before anything else.
			if rst := reconcile_commit(env, &store, &ledger, key, before, pg); rst != .Ok {return rst}
		}
		ledger.gen = c.gen
		committed += 1
	}
	fmt.sbprintf(out, "{{\"ok\":true,\"data\":{{\"pages\":%d,\"messages\":%d,\"complete\":true}}}}", committed, len(c.rows))
	return .Ok
}

// run parses, executes and prints. It is the one entry for a host.
run :: proc(env: ^Env, args: []string) -> int {
	req, pst := parse(args)
	if pst != .Ok {return report(pst)}
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	st := execute(env, req, &b)
	if st != .Ok {return report(st)}
	strings.write_byte(&b, '\n')
	os.write_string(os.stdout, strings.to_string(b))
	return 0
}

@(private)
report :: proc(st: Status) -> int {
	b := strings.builder_make(context.temp_allocator)
	code := write_failure(&b, st)
	os.write_string(os.stdout, strings.to_string(b))
	return code
}
