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
import "core:strings"
import "core:sync"
import "core:sys/posix"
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
	// Optional storage/job and current bearer fences for a stored workflow.
	// Both borrow user. live may update the caller's clock state. lease_valid
	// is read-only and can be called by the transport watchdog with a lease.
	live:         proc(env: ^Env) -> bool,
	lease_valid:  proc(env: ^Env) -> bool,
	// lifetime: owned by the host, may be nil, set from a signal handler
	cancel:       ^transport.Cancel,
	invocation:   time.Duration, // 0: INVOCATION_LIMIT
	request:      time.Duration, // 0: REQUEST_LIMIT
	deadline:     time.Tick, // absolute workflow deadline, zero for direct callers
	bind_mailbox: bool, // a collection checks the mailbox
	http:         int, // status of the last answer, 0 if none
	reason:       Reason, // why the last failure happened, if known
	// Holds the staged page of a collection. Zero is context.temp_allocator; a
	// test fails it to prove that nothing staged is lost silently.
	staging:      mem.Allocator,
	// Holds the target of a read that names an id. Zero is
	// context.temp_allocator; a test refuses one.
	targets:      mem.Allocator,
	// Holds an answer while it is put together. Zero is context.allocator; a
	// test fails it to prove that a lost answer is never reported as whole.
	answer:       mem.Allocator,
	// The clock of the collection deadline. nil is the monotonic clock; a test
	// advances its own.
	clock:        proc(env: ^Env) -> time.Duration,
	limits:       transport.Limits, // of the last request that left; tests read it
	// Backs the scratch arenas of a request. Zero is context.allocator; a test
	// measures what they hold.
	scratch:      mem.Allocator,
	// Take the place of the read arena for the two temporary copies of one text
	// part: the full normalization and its lowercase copy. Zero is that arena; a
	// test fails one of them.
	full_scratch:  mem.Allocator,
	lower_scratch: mem.Allocator,
	// The hosts of the families this command has used, filled by endpoint.
	endpoints:     [Side]Endpoint,
	// Finds a family by its id. nil is registry.find; a test counts or refuses.
	find_family:   proc(id: string) -> (^registry.Family, bool),
}

// The two registry families of Gmail: reads, and drafts and sending.
Side :: enum u8 {
	Read,
	Write,
}

// The first host of a family and the host that may receive the token.
Endpoint :: struct {
	host, authority: string, // of the static rows of the registry
}

// The checked hosts of one family, looked up at most once per Env, which lives
// for one command: the lookup validates the whole table. false, and nothing is
// kept, for a family that is missing or names no host for the token.
endpoint :: proc(env: ^Env, side: Side) -> (Endpoint, bool) {
	if env.endpoints[side].host != "" {return env.endpoints[side], true}
	find := env.find_family if env.find_family != nil else registry.find
	family, found := find("gmail" if side == .Read else "gmail-write")
	if !found || len(family.hosts) == 0 || len(family.credential_hosts) == 0 {return {}, false}
	env.endpoints[side] = {family.hosts[0], family.credential_hosts[0]}
	return env.endpoints[side], true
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

// The time on the clock of a collection deadline.
@(private)
monotonic :: proc(env: ^Env) -> time.Duration {
	if env.clock != nil {return env.clock(env)}
	return time.tick_diff(time.Tick{}, time.tick_now())
}

// A deadline of 0 is none.
@(private)
expired :: proc(env: ^Env, deadline: time.Duration) -> bool {
	if deadline == 0 {return false}
	now := monotonic(env)
	return now > deadline || (now == deadline && env.live != nil)
}

// Reads the body of a 200 while its response is alive. body and every slice of
// it end with the call.
Take :: #type proc(env: ^Env, data: rawptr, body: []u8) -> Status

// One read, its body copied into allocator. See fetch_with.
fetch :: proc(env: ^Env, target: string, cap: int, allocator: mem.Allocator, exact := false, ledger: ^Ledger = nil, deadline: time.Duration = 0) -> (body: []u8, st: Status) {
	Copy :: struct {
		allocator: mem.Allocator,
		body:      []u8,
	}
	take :: proc(env: ^Env, data: rawptr, body: []u8) -> Status {
		c := (^Copy)(data)
		copied := make([]u8, len(body), c.allocator)
		if copied == nil && len(body) > 0 {return .Storage}
		copy(copied, body)
		c.body = copied
		return .Ok
	}
	into := Copy{allocator = allocator}
	st = fetch_with(env, target, cap, &into, take, exact, ledger, deadline)
	return into.body, st
}

// One read, its body given to take once, without a copy. A host with a sign-in
// renews the token when it is due, and once more after a 401. A 403 never renews
// and never repeats. Each attempt is one request with its own reservation.
// After deadline, on the clock of monotonic, nothing is renewed or sent.
fetch_with :: proc(env: ^Env, target: string, cap: int, data: rawptr, take: Take, exact := false, ledger: ^Ledger = nil, deadline: time.Duration = 0) -> (st: Status) {
	if !transport_present(env) {return .Unimplemented}
	end := deadline
	if end == 0 && env.lease_valid != nil {
		// Bound standalone saved reads and original observations on the same
		// monotonic clock as collection reads and their transport admission.
		left := invocation_limit(env)
		if env.deadline != {} {left = min(left, time.tick_diff(time.tick_now(), env.deadline))}
		now := monotonic(env)
		if left <= 0 || now > max(time.Duration) - left {return .Timeout}
		end = now + left
	}
	for attempt in 0 ..< 2 {
		if expired(env, end) {return .Timeout}
		if env.live != nil && !collection_live(env) {return .Cancelled}
		if env.renew != nil {
			if rst := env.renew(env, attempt == 1); rst != .Ok {return rst}
			// A renewal is a request of its own and can take any time.
			if expired(env, end) {return .Timeout}
		}
		st = fetch_once(env, target, cap, data, take, exact, ledger, end)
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
fetch_once :: proc(env: ^Env, target: string, cap: int, data: rawptr, take: Take, exact: bool, ledger: ^Ledger, deadline: time.Duration) -> Status {
	env.http = 0
	env.reason = .None
	if is_cancelled(env) || !collection_lease_live(env) {return .Cancelled}
	client := env.client
	// Read here and nowhere else, after any renewal.
	bearer := env.bearer
	base, authority: string
	if client != nil {
		read, found := endpoint(env, .Read)
		if !found {return .Unimplemented}
		authority = read.authority
		base = fmt.tprintf("https://%s", read.host)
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
			if env.port > int(max(u16)) {return .Unimplemented}
			if transport.client_open(&local, {hosts = hosts[:], test = &setup}) != .None {return .Transport}
			client = &local
			authority = fmt.tprintf("127.0.0.1:%d", env.port)
			base = fmt.tprintf("http://%s", authority)
			local_bearer, _ = secret.make_secret(env.token)
			bearer = local_bearer
		}
	}
	if env.requests >= MAX_REQUESTS {return .Limit}
	// The total budget bounds every body while it is read.
	remaining := MAX_RESPONSE_TOTAL - env.bytes
	if remaining <= 0 || (exact && cap > remaining) {return .Limit}
	limit := min(cap, remaining)
	idle: Ledger
	budget := ledger if ledger != nil else &idle
	// The durable reservation commits before the request leaves.
	granted, rst := ledger_reserve(budget, limit, exact, env, deadline)
	if rst != .Ok {return rst}
	// The commit of the reservation takes time too. Nothing has left yet, so
	// the reservation is cleared without counting a request.
	if expired(env, deadline) || !collection_lease_live(env) {
		if cst := ledger_release(budget); cst != .Ok {return cst}
		return .Timeout if expired(env, deadline) else .Cancelled
	}
	limit = granted
	env.requests += 1
	if env.ctx != nil {env.ctx.now += env.step}
	wait := env.request if env.request != 0 else REQUEST_LIMIT
	limits := transport.default_limits()
	limits.body = u64(limit)
	// Read so that the reason of a refusal is known. It is never printed.
	// A collection may not receive more than it reserved, whatever the status.
	limits.error_body = u64(min(MAX_ERROR_BODY, granted)) if budget.active else MAX_ERROR_BODY
	limits.connect, limits.head, limits.idle = wait, wait, wait
	req := transport.Request {
		method     = .GET,
		url        = fmt.tprintf("%s%s", base, target),
		limits     = limits,
		cancel     = env.cancel,
		credential = transport.Credential{host = authority, header = "Authorization", prefix = "Bearer ", value = bearer},
	}
	if env.lease_valid != nil {
		// With a workflow, the whole request also fits in the remaining
		// invocation time. The transport checks the fence before send and in IO.
		left := deadline - monotonic(env)
		if left <= 0 {
			if cst := ledger_release(budget); cst != .Ok {return cst}
			return .Timeout
		}
		req.limits.total = min(wait, left)
		req.admission = {env, proc(raw: rawptr) -> bool {return collection_lease_live((^Env)(raw))}}
	}
	env.limits = limits
	resp, fail := transport.perform(client, req)
	defer transport.response_destroy(&resp)
	if fail.code != .None {
		env.http = fail.status
		// Bytes seen are unknown, so the whole reservation is charged.
		if sst := ledger_settle(budget, 0, true); sst != .Ok {return sst}
		if fail.code == .Rate_Limited || fail.status == 429 {env.reason = .Rate}
		switch {
		case fail.code == .Cancelled:
			return .Cancelled
		case fail.code == .Timeout:
			return .Timeout
		case fail.status == 401 || fail.status == 403:
			return .Auth
		case fail.status >= 400:
			return .Http
		case fail.code == .Too_Large:
			return .Limit
		case fail.code == .Encoding:
			return .Bad_Response
		}
		return .Transport
	}
	env.http = resp.status
	if sst := ledger_settle(budget, len(resp.body), false); sst != .Ok {return sst}
	if resp.status != 200 {
		env.reason = reason_of_body(resp.status, resp.body)
		switch resp.status {
		case 401:
			return .Auth
		case 403:
			// A rate limit is not a matter of signing in again.
			return .Http if env.reason == .Rate else .Auth
		}
		return .Http
	}
	// Charged whether or not the bytes may be used.
	env.bytes += len(resp.body)
	if !collection_lease_live(env) {return .Cancelled}
	// Checked here, while the bearer of this attempt is still alive.
	found, scanned := echoed(resp.body, secret.expose(bearer))
	if !scanned {return .Storage}
	if found && MUTANT != "echo_passed" {return .Bad_Response}
	return take(env, data, resp.body)
}

// The check of fetch for text that is derived from an answer, such as a decoded
// attachment. Call it before the next request, which may renew the token.
refuse_echo :: proc(env: ^Env, data: []u8) -> Status {
	token := secret.expose(env.bearer) if env.client != nil else env.token
	found, scanned := echoed(data, token)
	if !scanned {return .Storage}
	return .Bad_Response if found && MUTANT != "echo_passed" else .Ok
}

// Empty without memory, which no store operation takes for a name.
@(private)
store_path :: proc(env: ^Env) -> string {
	path, err := strings.concatenate({env.store_root, "/gmail.db"}, context.temp_allocator)
	return path if err == nil else ""
}

// Where an answer is put together.
answer_allocator :: proc(env: ^Env) -> mem.Allocator {
	return env.answer if env.answer.procedure != nil else context.allocator
}

// Where the target of a read that names an id is put together.
@(private)
target_allocator :: proc(env: ^Env) -> mem.Allocator {
	return env.targets if env.targets.procedure != nil else context.temp_allocator
}

// Starts an arena of temporary memory over env.scratch. The caller destroys it.
@(private)
scratch_init :: proc(env: ^Env, a: ^mem.Dynamic_Arena) {
	backing := env.scratch if env.scratch.procedure != nil else context.allocator
	mem.dynamic_arena_init(a, backing, backing)
}

// execute runs one request. Its temporary memory is its own: the temporary
// allocator of the caller is neither used nor reset, so what the caller and the
// host keep there stays. out receives the JSON result of a success, whole;
// on every other status it is as before. A save or a collection that finished
// stays when its answer is lost, and env.reason then says Answer_Lost.
execute :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	if st := admit(env.ctx, req, transport_present(env)); st != .Ok {return st}
	// Released with the request. A request that has no memory here fails at the
	// allocation that needed it.
	scratch: mem.Dynamic_Arena
	scratch_init(env, &scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	line: Output
	if !output_init(&line, answer_allocator(env)) {return .Storage}
	defer output_destroy(&line)
	st := dispatch(env, req, &line.text)
	if st != .Ok {return st}
	// Output is never truncated into success.
	if strings.builder_len(line.text) > MAX_OUTPUT {return .Limit}
	if !output_commit(&line, out) {
		env.reason = .Answer_Lost
		return .Storage
	}
	return .Ok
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
	tst := Status.Ok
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
		target = PROFILE_TARGET
	case .Labels:
		target = LABELS_TARGET
	case .Thread_Get:
		target, tst = thread_target(req.id, target_allocator(env))
	case .Threads_List:
		target, tst = threads_target(req.first, req.after, req.q, req.has_q, target_allocator(env))
	case .Attachment_Get:
		target, tst = attachment_target(req.message, req.id, target_allocator(env))
		cap = MAX_ENVELOPE
	case:
		return .Unimplemented
	}
	// Nothing is sent without the whole target.
	if tst != .Ok {return tst}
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

// The one release of decoded attachment bytes. Bytes that the echo scan refused,
// or could not clear, may hold the token and are zeroed first.
@(private)
release_decoded :: proc(data: []u8, cleared: bool, allocator: mem.Allocator) {
	if !cleared {mem.zero_explicit(raw_data(data), len(data))}
	delete(data, allocator)
}

// Decodes the whole attachment and writes it to the new file of --save.
@(private)
save_attachment :: proc(env: ^Env, req: Request, body: []u8, out: ^strings.Builder) -> Status {
	// There is no message detail here to state a size.
	data, dst := decode_envelope(body, -1, context.allocator, MAX_ATTACHMENT)
	if dst != .Ok {return dst}
	cleared := false
	defer release_decoded(data, cleared, context.allocator)
	if est := refuse_echo(env, data); est != .Ok {return est}
	cleared = true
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
	target, tst := message_target(req.id, target_allocator(env))
	if tst != .Ok {return tst}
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
	target, tst := list_target(req.first, req.after, req.q, req.has_q, context.temp_allocator)
	if tst != .Ok {return tst}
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
DIGEST_HEAD :: "{\"ok\":true,\"data\":"

@(private)
run_digest :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	// Only a store that is not there means that nothing was collected. One that
	// cannot be looked at or opened is a failure, and no advice to collect.
	path := store_path(env)
	present, known := store_present(path)
	if path == "" || !known {return .Storage}
	if !present {
		env.reason = .Not_Collected
		return .Invalid
	}
	store: Store
	st: Status
	if env.live == nil {
		store, st = store_open(path, false)
	} else {
		if !collection_live(env) {return .Cancelled}
		store, st = store_open_flags(path, OPEN_READONLY | OPEN_NOFOLLOW, false, env, time.Duration(env.deadline._nsec))
	}
	if st != .Ok {return st}
	defer if store.db != nil {store_close(&store)}
	key := collection_key(env.ctx.principal, req, context.temp_allocator)
	if key == "" {return .Storage}
	c, found, lst := store_load(&store, key, context.allocator)
	if lst != .Ok {return lst}
	closed := store_close_checked(&store)
	if !closed {
		collection_destroy(&c)
		return .Storage
	}
	if !found {
		env.reason = .Not_Collected
		return .Invalid
	}
	defer collection_destroy(&c)
	// execute refuses an answer over MAX_OUTPUT, so no more than that is
	// rendered, the envelope counted.
	text, dst := digest_within(&c, MAX_OUTPUT - len(DIGEST_HEAD) - len("}"), context.temp_allocator)
	if dst != .Ok {return dst}
	if env.live != nil && !collection_live(env) {return .Cancelled}
	strings.write_string(out, DIGEST_HEAD)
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
// store whether the uncertain page landed. Only a proven commit returns Ok. A
// head that was read and never moved returns Storage, or Timeout once deadline
// has passed: the late commit. A head that cannot be read is Storage, and any
// other state is Stale. All of them stop the run and a resume starts from the
// durable head. The ledger borrow is detached while the handle is closed and
// returns, epoch intact, only with Ok. A deadline of 0 is none.
@(private)
reconcile_commit :: proc(env: ^Env, store: ^Store, ledger: ^Ledger, key: string, before: u64, after: ^Collection, deadline: time.Duration = 0) -> Status {
	borrow := ledger^
	ledger^ = {}
	if !store_close_checked(store) {return .Storage}
	fresh, ost := store_open_collection(env, false, deadline)
	if ost != .Ok {return .Storage}
	store^ = fresh
	st, unchanged := reconcile_head(store, key, before, after)
	if st == .Ok {ledger^ = borrow}
	if unchanged && expired(env, deadline) {return .Timeout}
	return st
}

// What one collection run carries from response to response.
@(private)
Run_State :: struct {
	// lifetime: all three are owned by run_collect, which outlives this value.
	env:    ^Env,
	store:  ^Store,
	ledger: ^Ledger,
	req:    Request,
	deadline: time.Duration, // of every read, on the clock of monotonic
	bound:   int, // env.renewals of the lease proved to read the bound mailbox
	// What the staged page keeps of an answer. Each page has its own arena, which
	// is released after the commit or reconciliation of that page.
	staging: mem.Allocator,
}

// One collection read. The lease that served it is bound to the mailbox before
// any byte is used. When that check itself renews the token, the earlier lease
// was never proved, so the bytes are dropped and the run stops as Stale. The
// profile is not checked again, so there is no recursion.
@(private)
fetch_bound :: proc(rs: ^Run_State, target: string, cap: int, allocator: mem.Allocator, exact := false) -> (body: []u8, st: Status) {
	body, st = fetch(rs.env, target, cap, allocator, exact, rs.ledger, rs.deadline)
	if st != .Ok {return}
	lease := rs.env.renewals
	st = bind_current(rs)
	if st == .Ok && rs.env.bind_mailbox && rs.env.renewals != lease && MUTANT != "lease_unchecked" {st = .Stale}
	if st != .Ok {
		delete(body, allocator)
		return nil, st
	}
	return
}

// Reads, stages and commits the next page of c. Everything it takes from the two
// arenas is released on return, after the commit or its reconciliation, or with
// nothing of the page applied.
@(private)
collect_page :: proc(rs: ^Run_State, c: ^Collection, key: string, page, read: ^mem.Dynamic_Arena, committed: int) -> Status {
	env, req := rs.env, rs.req
	defer mem.dynamic_arena_free_all(page)
	context.temp_allocator = mem.dynamic_arena_allocator(page)
	rs.staging = env.staging if env.staging.procedure != nil else context.temp_allocator
	staging := rs.staging
	if mst := bind_current(rs); mst != .Ok {return mst}
	before := c.gen
	// The page borrows this copy, because the commit replaces c.cursor.
	cursor, cerr := strings.clone(c.cursor, staging)
	if cerr != nil {return .Storage}
	target, tst := list_target(req.first, cursor, req.q, true, staging)
	if tst != .Ok {return tst}
	// Authority and the deadline are rechecked before each request.
	if authority_of(env.ctx, req) != .Granted {return .Denied}
	refs, next, lst := read_list(rs, target, read)
	if lst != .Ok {return lst}
	// References are charged as soon as they are projected, repeats included.
	if rst := ledger_refs(rs.ledger, len(refs)); rst != .Ok {return rst}
	staged, serr := make([dynamic]Item, 0, len(refs), staging)
	staged_att, aerr := make([dynamic]Attachment, 0, 0, staging)
	if serr != nil || aerr != nil {return .Storage}
	for r in refs {
		// A message keeps its first projection and is read once. The same id
		// in another thread refuses the page: the two cannot both be true.
		if at, have := find_row(c, r.id); have {
			if c.rows[at].thread != r.thread {return .Duplicate}
			continue
		}
		dup := false
		for s in staged {
			if s.id != r.id {continue}
			if s.thread != r.thread {return .Duplicate}
			dup = true
		}
		if dup {continue}
		item, parts, dst := read_detail(rs, r, read)
		if dst != .Ok {return dst}
		if _, err := append(&staged, item); err != nil {return .Storage}
		// Every attachment of this message is staged before the page can
		// commit. Any failure returns here and nothing of the page lands.
		for p in parts {
			if ast := stage_part(rs, r.id, p, &staged_att, committed, read); ast != .Ok {return ast}
		}
	}
	pg := Page{gen = before, cursor = cursor, items = staged[:], next = next, attachments = staged_att[:]}
	// The last reply can arrive after the deadline. Its page is not applied.
	if expired(env, rs.deadline) {return .Timeout}
	if !collection_lease_live(env) {return .Cancelled}
	if cst := page_commit(c, pg, authority_of(env.ctx, req), cancelled_at(env, committed)); cst != .Ok {return cst}
	if wst, uncertain := store_commit_page(rs.store, key, before, pg, c, env, rs.deadline); wst != .Ok {
		if !uncertain {return wst}
		// The reply was lost. Reopen and read the head before anything else.
		if rst := reconcile_commit(env, rs.store, rs.ledger, key, before, c, rs.deadline); rst != .Ok {return rst}
	}
	rs.ledger.gen = c.gen
	return .Ok
}

// One list page. The answer and its parse are released on return; refs and next
// are projected straight into the temporary allocator of the caller, which is
// the page. Nothing fallible follows a successful projection, so the caller can
// charge every reference of it.
// lifetime: refs and next are borrowed from the page until it is released.
@(private)
read_list :: proc(rs: ^Run_State, target: string, read: ^mem.Dynamic_Arena) -> (refs: []Ref, next: string, st: Status) {
	kept := context.temp_allocator
	defer mem.dynamic_arena_free_all(read)
	context.temp_allocator = mem.dynamic_arena_allocator(read)
	body, fst := fetch_bound(rs, target, MAX_LIST_BODY, context.temp_allocator)
	if fst != .Ok {return nil, "", fst}
	found, token, pst := project_refs(body, rs.req.first, kept)
	if pst != .Ok {return nil, "", pst}
	return found[:], token, .Ok
}

// One message detail. As read_list: the answer and its parse are released on
// return, and the projection is in the page.
// lifetime: item and parts are borrowed from the page until it is released.
@(private)
read_detail :: proc(rs: ^Run_State, r: Ref, read: ^mem.Dynamic_Arena) -> (item: Item, parts: []Part, st: Status) {
	env := rs.env
	kept := context.temp_allocator
	defer mem.dynamic_arena_free_all(read)
	context.temp_allocator = mem.dynamic_arena_allocator(read)
	target, dst := detail_target(r.id, context.temp_allocator)
	if dst != .Ok {return {}, nil, dst}
	if authority_of(env.ctx, rs.req) != .Granted {return {}, nil, .Denied}
	if expired(env, rs.deadline) {return {}, nil, .Timeout}
	body, fst := fetch_bound(rs, target, MAX_DETAIL, context.temp_allocator)
	if fst != .Ok {return {}, nil, fst}
	m, found, pst := project_detail(body, r.id, kept)
	if pst != .Ok {return {}, nil, pst}
	if m.thread != r.thread {return {}, nil, .Bad_Response}
	// A lowered type can spell the token, and a type that is only recorded is
	// stored and printed. All of them are checked here, while the lease of the
	// detail lasts: a download may renew it.
	for p in found {
		if est := refuse_echo(env, transmute([]u8)p.mime); est != .Ok {return {}, nil, est}
	}
	return Item{m.id, m.thread, m.snippet}, found[:], .Ok
}

// stage_part plans one part and downloads it only when it is a known text part
// that fits the cap. The reservation of the whole envelope is charged inside
// fetch before the request leaves. The decoded bytes are never held, only the
// bounded prefix, and it is freed before return.
@(private)
stage_part :: proc(rs: ^Run_State, message: string, p: Part, staged: ^[dynamic]Attachment, committed: int, read: ^mem.Dynamic_Arena) -> Status {
	env := rs.env
	if len(staged) >= MAX_PAGE_ATTACHMENTS {return .Limit}
	status, download := plan_part(p)
	if !download {
		if _, err := append(staged, attachment_of(message, p, status)); err != nil {return .Storage}
		return .Ok
	}
	// What the download needs besides its envelope ends with this part.
	defer mem.dynamic_arena_free_all(read)
	context.temp_allocator = mem.dynamic_arena_allocator(read)
	// An id of the provider that may not enter a path is its bad answer.
	target, tst := attachment_target(message, p.key, target_allocator(env))
	if tst != .Ok {return .Bad_Response if tst == .Invalid else tst}
	if authority_of(env.ctx, rs.req) != .Granted {return .Denied}
	if cancelled_at(env, committed) {return .Cancelled}
	if expired(env, rs.deadline) {return .Timeout}
	body, fst := fetch_bound(rs, target, envelope_cap(p.size), context.allocator, true)
	if fst != .Ok {return fst}
	return stage_body(rs, message, p, body, staged)
}

// Stages the projection of one downloaded envelope. Takes body, which comes from
// context.allocator. The lease is unchanged since the bytes arrived, so the scan
// is for their bearer.
@(private)
stage_body :: proc(rs: ^Run_State, message: string, p: Part, body: []u8, staged: ^[dynamic]Attachment) -> Status {
	prefix, dst := decode_envelope(body, p.size, context.allocator)
	delete(body, context.allocator)
	if dst != .Ok {return dst}
	cleared := false
	defer release_decoded(prefix, cleared, context.allocator)
	if st := refuse_echo(rs.env, prefix); st != .Ok {return st}
	cleared = true
	// The whole normalized text only decides the category and is not staged.
	env := rs.env
	full := env.full_scratch if env.full_scratch.procedure != nil else context.temp_allocator
	lower := env.lower_scratch if env.lower_scratch.procedure != nil else context.temp_allocator
	extract, extracted := attachment_extract(message, p, prefix, rs.staging, full, lower)
	if !extracted {return .Storage}
	if _, err := append(staged, extract); err != nil {return .Storage}
	return .Ok
}

// The mailbox behind the current token must be the one that was first bound to
// the account name. It is read again only after a renewal, which may have
// brought the token of another user. The request is budgeted like every other.
@(private)
bind_current :: proc(rs: ^Run_State) -> Status {
	env := rs.env
	if !env.bind_mailbox || rs.bound == env.renewals {return .Ok}
	if authority_of(env.ctx, rs.req) != .Granted {return .Denied}
	if expired(env, rs.deadline) {return .Timeout}
	// The profile answer and its parse end here.
	scratch: mem.Dynamic_Arena
	scratch_init(env, &scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	body, fst := fetch(env, PROFILE_TARGET, MAX_METADATA, context.temp_allocator, ledger = rs.ledger, deadline = rs.deadline)
	if fst != .Ok {return fst}
	value, o, ok := parse_object(body, MAX_METADATA, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	p, pst := profile_fields(o)
	if pst != .Ok {return pst}
	if !p.has_address {return .Bad_Response}
	// The address is stored in lower case, and lowering can turn other text into
	// the token. These are the bytes that are checked and written.
	lower, lerr := strings.to_lower(p.address, context.temp_allocator)
	if lerr != nil {return .Storage}
	if st := refuse_echo(env, transmute([]u8)lower); st != .Ok {return st}
	if !collection_lease_live(env) {return .Cancelled}
	if st := collection_bind(rs.store, rs.req.account, lower, env, rs.deadline); st != .Ok {
		if st == .Denied {env.reason = .Other_Mailbox}
		return st
	}
	// Set after the read: the answer belongs to the token of its last attempt.
	rs.bound = env.renewals
	return .Ok
}

@(private)
run_collect :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	report, st := collect_run(env, req)
	if st != .Ok {return st}
	fmt.sbprintf(out, "{{\"ok\":true,\"data\":{{\"pages\":%d,\"messages\":%d,\"complete\":true}}}}", report.pages, report.messages)
	return .Ok
}

// run parses, executes and prints. It is the one entry for a host. The host
// ignores SIGPIPE; an answer that cannot be written ends nonzero.
run :: proc(env: ^Env, args: []string) -> int {
	req, pst := parse(args)
	if pst != .Ok {return report(pst)}
	line: Output
	if !output_init(&line) {return report(.Storage)}
	defer output_destroy(&line)
	st := execute(env, req, &line.text)
	if st != .Ok {return report(st)}
	strings.write_byte(&line.text, '\n')
	if line.short {return report(.Storage)}
	if !deliver(fd_sink(posix.STDOUT_FILENO), strings.to_string(line.text)) {return exit_code(.Storage)}
	return 0
}

@(private)
report :: proc(st: Status) -> int {
	b := strings.builder_make(context.temp_allocator)
	code := write_failure(&b, st)
	deliver(fd_sink(posix.STDOUT_FILENO), strings.to_string(b))
	return code
}
