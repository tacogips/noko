// The one HTTPS client for service connectors (odin/connectors/transport).
//
// TLS and HTTP are the pinned vendor/odin-http-client. This package supplies
// its dialer (checked addresses, cancel, total time) and adds what that client
// leaves to its caller: allowed hosts, redirects, retries, pagination limits
// and streaming to a file. No URL, header, body or secret appears in any
// failure value. docs/migration/noko-connector-base.md holds the invariants.
package connector_transport

import "core:crypto/cert_store"
import "core:mem"
import "core:sync"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import secret "../secret"

// Empty in every shipped build. A value selects one seeded defect.
MUTANT :: #config(CONNECTOR_MUTANT, "")

Cancel :: struct {
	flag: u32, // atomic
}

// Callable from any thread or signal handler.
cancel :: proc "contextless" (c: ^Cancel) {
	if c != nil {sync.atomic_store(&c.flag, 1)}
}

cancelled :: proc "contextless" (c: ^Cancel) -> bool {return is_cancelled(c)}

@(private)
is_cancelled :: proc "contextless" (c: ^Cancel) -> bool {
	return c != nil && sync.atomic_load(&c.flag) != 0
}

// Test only. Never filled by a command; the gate checks this.
Test_Grant :: struct {
	host:    string,
	address: [4]u8, // must be in 127.0.0.0/8
	port:    u16,
	plain:   bool,
}

Test_Setup :: struct {
	grants:  []Test_Grant,
	roots:   ^cert_store.Store, // private CA; nil keeps the system roots
	ctx:     rawptr,
	resolve: proc(ctx: rawptr, host: string, out: []Address) -> int, // replaces DNS, not the address check
	sleep:   proc(ctx: rawptr, d: time.Duration), // replaces the retry wait
	wall:    proc(ctx: rawptr) -> i64, // Unix seconds, for HTTP dates
	dialed:  proc(ctx: rawptr, a: Address, port: u16), // observes each connect
	first_write_admitted: proc(ctx: rawptr), // observes a successful foreground send gate
}

when ODIN_OS == .Darwin && (#config(NOKO_DOCS_FIXTURE, false) || #config(DOCUMENT_OCR_OFFLINE_FIXTURE, false)) {
	@(private)
	Dedicated_Kind :: enum u8 {Invalid, Pair, Single}

	// Keep this storage stationary and its roots and names live through
	// all requests (including cancellation and join) and every client close.
	Dedicated_Peer :: struct($N: int) {
		kind: Dedicated_Kind,
		grants: [N]Test_Grant,
		setup: Test_Setup,
	}

	when #config(NOKO_DOCS_FIXTURE, false) {
		@(private)
		dedicated_pair_resolve :: proc(_: rawptr, _: string, out: []Address) -> int {
			// The dialer handles matching grants first. Ungranted names never
			// reach native DNS and the address policy refuses this answer.
			if len(out) == 0 {return 0}
			out[0] = ipv4(127, 0, 0, 1)
			return 1
		}

		dedicated_pair :: proc(p: ^Dedicated_Peer(2), names: [2]string, ports: [2]u16,
		                       roots: ^cert_store.Store) -> bool {
			return dedicated_init(p, .Pair, names, ports, roots)
		}
	}

	when #config(DOCUMENT_OCR_OFFLINE_FIXTURE, false) {
		@(private)
		dedicated_single_resolve :: proc(_: rawptr, _: string, _: []Address) -> int {
			return 0
		}

		dedicated_single :: proc(p: ^Dedicated_Peer(1), name: string, port: u16,
		                         roots: ^cert_store.Store) -> bool {
			return dedicated_init(p, .Single, [1]string{name}, [1]u16{port}, roots)
		}
	}

	@(private)
	dedicated_init :: proc(p: ^Dedicated_Peer($N), kind: Dedicated_Kind, names: [N]string,
	                       ports: [N]u16, roots: ^cert_store.Store) -> bool {
		if p == nil || roots == nil || !mem.check_zero_ptr(p, size_of(p^)) {
			return false
		}
		resolve: proc(rawptr, string, []Address) -> int
		when #config(NOKO_DOCS_FIXTURE, false) && N == 2 {
			if kind == .Pair {resolve = dedicated_pair_resolve}
		}
		when #config(DOCUMENT_OCR_OFFLINE_FIXTURE, false) && N == 1 {
			if kind == .Single {resolve = dedicated_single_resolve}
		}
		if resolve == nil {return false}
		when N == 2 {
			if names[0] == names[1] {return false}
		}
		for name, i in names {
			if name == "" || ports[i] == 0 {return false}
		}
		for name, i in names {
			p.grants[i] = {host = name, address = {127, 0, 0, 1}, port = ports[i]}
		}
		p.setup = {grants = p.grants[:], roots = roots, resolve = resolve}
		p.kind = kind
		return true
	}

	dedicated_open :: proc(p: ^Dedicated_Peer($N), client: ^Client, hosts: []string,
	                       allocator: mem.Allocator) -> Code {
		if p == nil || client == nil || len(hosts) != 1 ||
		   !mem.check_zero_ptr(client, size_of(client^)) {return .Invalid_Request}
		resolve: proc(rawptr, string, []Address) -> int
		when #config(NOKO_DOCS_FIXTURE, false) && N == 2 {
			if p.kind == .Pair {resolve = dedicated_pair_resolve}
		}
		when #config(DOCUMENT_OCR_OFFLINE_FIXTURE, false) && N == 1 {
			if p.kind == .Single {resolve = dedicated_single_resolve}
		}
		if resolve == nil {return .Invalid_Request}
		if len(p.setup.grants) != N || raw_data(p.setup.grants) != raw_data(p.grants[:]) {
			return .Invalid_Request
		}
		if p.setup.roots == nil || p.setup.resolve != resolve || p.setup.ctx != nil ||
		   p.setup.sleep != nil || p.setup.wall != nil || p.setup.dialed != nil ||
		   p.setup.first_write_admitted != nil {return .Invalid_Request}
		when N == 2 {
			if p.grants[0].host == p.grants[1].host {return .Invalid_Request}
		}
		allowed := false
		for &g in p.grants {
			if g.host == "" || g.port == 0 || g.plain || g.address != ([4]u8{127, 0, 0, 1}) {
				return .Invalid_Request
			}
			if g.host == hosts[0] {allowed = true}
		}
		if !allowed {return .Invalid_Request}
		return client_open(client, {hosts = hosts, test = &p.setup}, allocator)
	}
}

Options :: struct {
	hosts:    []string, // lower-case names the client may contact, borrowed
	any_host: bool, // public web reader; credentials are then refused
	test:     ^Test_Setup,
	endpoint: ^Endpoint, // borrowed until client_close; excludes hosts and any_host
}

@(private)
Wipe :: struct {
	backing: mem.Allocator,
}

Client :: struct {
	options:   Options,
	wipe:      Wipe,
	allocator: mem.Allocator, // zeroes every block before release
	ready:     bool,
}

@(private)
wipe_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	w := (^Wipe)(data)
	#partial switch mode {
	case .Free:
		if old_memory != nil && old_size > 0 {mem.zero_explicit(old_memory, old_size)}
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil || old_size <= 0 {break}
		alloc_mode := mem.Allocator_Mode.Alloc if mode == .Resize else .Alloc_Non_Zeroed
		fresh, err := w.backing.procedure(w.backing.data, alloc_mode, size, alignment, nil, 0, loc)
		if err != nil {return nil, err}
		copy(fresh, mem.byte_slice(old_memory, old_size))
		mem.zero_explicit(old_memory, old_size)
		w.backing.procedure(w.backing.data, .Free, 0, alignment, old_memory, old_size, loc)
		return fresh, nil
	}
	return w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Fills c in place; do not move it afterwards. options.hosts and options.test
// are borrowed until client_close. allocator must be thread safe.
client_open :: proc(c: ^Client, o: Options, allocator := context.allocator) -> Code {
	c^ = {}
	if !SUPPORTED {return .Unsupported}
	if o.endpoint != nil && (len(o.hosts) != 0 || o.any_host) {return .Invalid_Request}
	for h in o.hosts {
		if len(h) == 0 || len(h) > MAX_HOST {return .Invalid_Request}
		for i in 0 ..< len(h) {
			if h[i] >= 'A' && h[i] <= 'Z' {return .Invalid_Request}
		}
	}
	if o.test != nil {
		for g in o.test.grants {
			if g.address[0] != 127 || g.port == 0 || len(g.host) == 0 {return .Invalid_Request}
		}
	}
	c.options = o
	c.wipe = {allocator}
	c.allocator = {wipe_proc, &c.wipe}
	c.ready = true
	return .None
}

client_close :: proc(c: ^Client) {
	c^ = {}
}

Credential :: struct {
	host:   string, // the one authority that may receive it
	header: string, // for example "Authorization"
	prefix: string, // for example "Bearer "
	value:  secret.Secret,
}

Limits :: struct {
	body, error_body:           u64, // 16 MiB, 64 KiB
	connect, head, idle, total: time.Duration, // 10 s, 30 s, 30 s, 120 s; total at most 1 h
	redirects:                  int, // 0 returns a 3xx as an ordinary response; at most 10
	attempts:                   int, // 1 to 5
	max_retry_wait:             time.Duration, // 30 s
}

MAX_REDIRECTS :: 10
MAX_ATTEMPTS :: 5
MAX_TOTAL :: time.Hour

default_limits :: proc() -> Limits {
	return Limits {
		body           = 16 * 1024 * 1024,
		error_body     = 64 * 1024,
		connect        = 10 * time.Second,
		head           = 30 * time.Second,
		idle           = 30 * time.Second,
		total          = 120 * time.Second,
		redirects      = 0,
		attempts       = 1,
		max_retry_wait = 30 * time.Second,
	}
}

// Zero fields select the defaults.
@(private)
normalize :: proc(l: Limits) -> (Limits, bool) {
	r, d := l, default_limits()
	if r.connect < 0 || r.head < 0 || r.idle < 0 || r.total < 0 || r.max_retry_wait < 0 {return r, false}
	if r.redirects < 0 || r.redirects > MAX_REDIRECTS || r.attempts < 0 || r.attempts > MAX_ATTEMPTS {return r, false}
	if r.total > MAX_TOTAL {return r, false}
	if r.body == 0 {r.body = d.body}
	if r.error_body == 0 {r.error_body = d.error_body}
	if r.connect == 0 {r.connect = d.connect}
	if r.head == 0 {r.head = d.head}
	if r.idle == 0 {r.idle = d.idle}
	if r.total == 0 {r.total = d.total}
	if r.attempts == 0 {r.attempts = 1}
	if r.max_retry_wait == 0 {r.max_retry_wait = d.max_retry_wait}
	return r, true
}

// An optional revocable admission check for a synchronous request. The
// callback and context are borrowed through perform and used on its thread.
Live_Admission :: struct {
	ctx: rawptr,
	allowed: proc(ctx: rawptr) -> bool,
}

Request :: struct {
	admission: Live_Admission,
	// Foreground admission can use the caller's thread-confined store. Its
	// guard polls only the atomic cancellation predicate and the deadline.
	foreground_admission: bool,
	interrupted: proc "contextless" () -> bool,
	before_send: Live_Admission, // optional one-shot gate at the first HTTP write
	method:          http.Method,
	url:             string, // https://host/path?query; never put a secret here
	headers:         []http.Field,
	body:            http.Source,
	credential:      Maybe(Credential),
	idempotency_key: string, // sent as Idempotency-Key when not empty
	limits:          Limits,
	stream:          http.Stream_Proc, // optional; receives only a 2xx body
	stream_user:     rawptr,
	whole:           bool, // a framed 200 without Content-Range
	cancel:          ^Cancel, // may be nil
	gzip:            bool, // asks for gzip and returns the body still compressed; the caller must bound the output
	repeatable:      bool, // a POST that only reads and may be sent again, as a GET may
	repeat_refused:  bool, // any method may be sent again after 429, which says that it was not carried out
}

Delivery :: enum u8 {
	Not_Sent,
	Answered,
	Unknown, // a write may have happened
}

Failure :: struct {
	code:        Code,
	delivery:    Delivery,
	status:      int, // last HTTP status, 0 if none
	attempts:    int,
	hops:        int,
	retry_after: i64, // seconds; set with Rate_Limited
	published:   bool, // download: the whole file has its name, but its folder was not synced
}

Save_Result :: enum u8 {
	Failed, // nothing was published
	Exists, // something else has the name; nothing was published
	Unsynced, // published whole, but the folder could not be synced
	Ok,
}

Save_Step :: enum u8 {
	Write,
	Close,
	Publish,
	Sync_Dir,
	// The steps that create the part file, before Write.
	Open_Folder, // the staging folder exists and is not open yet
	Identify,    // the part file exists and is not identified yet
	Chmod,       // the part file is identified
}

// For tests: called before each step, and false makes that step fail.
Save_Probe :: struct {
	at:   proc(data: rawptr, step: Save_Step) -> bool,
	data: rawptr, // lifetime: the caller of save_exclusive or download
}

@(private)
probe_passes :: proc(probe: Save_Probe, step: Save_Step) -> bool {
	return probe.at == nil || probe.at(probe.data, step)
}

Response :: struct {
	status: int,
	body:   []u8,
	count:  u64,
	inner:  http.Response,
}

// A header field of a request or of a response.
Field :: http.Field

// The first field of the name, for a header of which a repeat changes nothing.
header :: proc(r: ^Response, name: string) -> (string, bool) {
	return http.head_get(&r.inner.head, name)
}

// The value of a header and how often it occurs, for a header of which a repeat
// makes the answer ambiguous: value is the last one and means something only
// with count 1. The name is matched without case and the value is trimmed.
// lifetime: value borrows r.
header_counted :: proc(r: ^Response, name: string) -> (value: string, count: int) {
	for f in r.inner.head.fields {
		if fold_equal(f.name, name) {
			value = http.trim_ows(f.value)
			count += 1
		}
	}
	return
}

response_destroy :: proc(r: ^Response) {
	if r.inner.allocator.procedure != nil {http.response_destroy(&r.inner)}
	r^ = {}
}

perform :: proc(c: ^Client, r: Request) -> (Response, Failure) {
	resp, f := run(c, r, -1)
	return resp, f
}

// Streams a 200 body into a new file at path (mode 0600). The target must not
// exist, unless replace is set and it is a regular file; it then stays whole
// until the body is complete. Any other status is returned with code None and
// leaves no file; any other 2xx is Protocol. A File failure with published set
// left the whole body at path. probe is for tests.
download :: proc(c: ^Client, r: Request, path: string, replace := false, probe: Save_Probe = {}) -> (bytes: u64, status: int, f: Failure) {
	if !c.ready {return 0, 0, {code = .Invalid_Request}}
	if r.stream != nil {return 0, 0, {code = .Invalid_Request}}
	part: Part
	if !part_create(&part, path, replace, probe) {return 0, 0, {code = .File}}
	defer part_abort(&part)
	resp, failure := run(c, r, part.fd)
	defer response_destroy(&resp)
	if failure.code != .None {return 0, failure.status, failure}
	if resp.status != 200 {
		if resp.status >= 200 && resp.status < 300 {
			failure.code, failure.delivery, failure.status = .Protocol, .Answered, resp.status
		}
		return 0, resp.status, failure
	}
	if saved := part_commit(&part, probe); saved != .Ok {
		return 0, resp.status, {code = .File, delivery = .Answered, status = resp.status, published = saved == .Unsynced}
	}
	return resp.count, resp.status, {}
}

// State of one exchange; also the dialer's and the client callbacks' user.
@(private)
Hop_Ctx :: struct {
	admission, before_send: Live_Admission,
	foreground_admission: bool,
	interrupted: proc "contextless" () -> bool,
	send_conn: http.Conn,
	send_started, send_refused: bool,
	client:      ^Client,
	cancel:      ^Cancel,
	total_end:   i64, // monotonic ns
	refusal:     Code,
	file:        i32,
	limits:      Limits,
	stream:      http.Stream_Proc,
	stream_user: rawptr,
	whole: bool,
	follow:      bool, // redirects are enabled
	repeatable:  bool,
	repeat_refused: bool,
	delivered:   bool, // a stream callback received data
	gzip:        bool, // one Content-Encoding: gzip is accepted
	attempt:     int,
	// Set by decide when it rejects a head.
	redirect:    bool,
	retry:       Retry,
	retry_after: i64,
	location_n:  int,
	location:    [MAX_LOCATION]u8,
}

@(private)
now_ns :: proc "contextless" () -> i64 {
	return time.tick_now()._nsec
}

@(private)
admission_live :: proc(a: Live_Admission) -> bool {
	return a.allowed == nil || a.allowed(a.ctx)
}

// The clock of the pinned client's guard: it jumps past every deadline once the
// caller cancelled or the total time ended, so the guard shuts the socket down.
@(private)
hop_clock :: proc(user: rawptr) -> i64 {
	c := (^Hop_Ctx)(user)
	now := now_ns()
	if is_cancelled(c.cancel) || now >= c.total_end ||
	   c.interrupted != nil && c.interrupted() ||
	   !c.foreground_admission && !admission_live(c.admission) {return max(i64)}
	return now
}

@(private)
remaining_ms :: proc(total_end: i64) -> i64 {
	return max(total_end - now_ns(), 0) / i64(time.Millisecond)
}

@(private)
wall_seconds :: proc(c: ^Client) -> i64 {
	if t := c.options.test; t != nil && t.wall != nil {return t.wall(t.ctx)}
	return time.time_to_unix(time.now())
}

@(private)
is_redirect :: proc "contextless" (status: int) -> bool {
	return status == 301 || status == 302 || status == 303 || status == 307 || status == 308
}

@(private)
fold_equal :: proc "contextless" (a, b: string) -> bool {
	return http.eq_fold(a, b)
}

@(private)
stream_relay :: proc(user: rawptr, data: []u8) -> http.Stream_Action {
	c := (^Hop_Ctx)(user)
	c.delivered = true
	return c.stream(c.stream_user, data)
}

@(private)
decide :: proc(user: rawptr, head: ^http.Head) -> http.Decision {
	c := (^Hop_Ctx)(user)
	status := head.status
	locations, encoded, after := 0, false, ""
	range_header, lengths, encodings := false, 0, 0
	gzipped := 0
	location: string
	for f in head.fields {
		switch {
		case fold_equal(f.name, "location"):
			locations += 1
			location = http.trim_ows(f.value)
		case fold_equal(f.name, "content-encoding"):
			value := http.trim_ows(f.value)
			switch {
			case fold_equal(value, "identity"):
			case c.gzip && fold_equal(value, "gzip"):
				gzipped += 1
			case:
				encoded = true
			}
		case fold_equal(f.name, "retry-after"):
			after = http.trim_ows(f.value)
		case fold_equal(f.name, "content-range"):
			range_header = true
		case fold_equal(f.name, "content-length"):
			lengths += 1
		case fold_equal(f.name, "transfer-encoding"):
			encodings += 1
		}
	}
	if c.follow && is_redirect(status) && locations > 0 {
		if locations > 1 || len(location) > MAX_LOCATION {
			c.refusal = .Redirect_Refused
		} else {
			c.location_n = copy(c.location[:], location)
			c.redirect = true
		}
		return {action = .Reject}
	}
	if (c.repeatable || (c.repeat_refused && status == 429)) && c.attempt < c.limits.attempts {
		seconds := parse_retry_after(after, wall_seconds(c.client))
		next := retry_next(
			{
				repeatable   = true,
				delivered    = c.delivered,
				status       = status,
				attempt      = c.attempt,
				attempts     = c.limits.attempts,
				retry_after  = seconds,
				max_wait_ms  = i64(c.limits.max_retry_wait / time.Millisecond),
				remaining_ms = remaining_ms(c.total_end),
			},
		)
		if next.again || next.limited {
			c.retry = next
			c.retry_after = seconds
			return {action = .Reject}
		}
	}
	if encoded || gzipped > 1 {
		c.refusal = .Encoding
		return {action = .Reject}
	}
	if status < 200 || status >= 300 {return {action = .Memory, limit = c.limits.error_body}}
	if c.whole && (status != 200 || range_header || lengths + encodings != 1) {
		c.refusal = .Protocol
		return {action = .Reject}
	}
	if c.stream != nil {return {action = .Stream, limit = c.limits.body, stream = stream_relay}}
	if c.file >= 0 {
		return {action = .File, limit = c.limits.body, region = {fd = c.file, offset = 0, length = c.limits.body}}
	}
	return {action = .Memory, limit = c.limits.body}
}

@(private)
map_error :: proc(e: http.Error) -> Code {
	switch e {
	case .None:                                  return .None
	case .Invalid_Input:                         return .Invalid_Request
	case .Policy_Denied:                         return .Host_Refused
	case .Resolution:                            return .Resolution
	case .Connect:                               return .Connect
	case .Tls_Validation:                        return .Tls_Validation
	case .Tls_Protocol:                          return .Tls_Protocol
	case .Timeout:                               return .Timeout
	case .Socket_Io, .Truncated:                 return .Io
	case .Invalid_Framing, .Unsupported_Framing, .Length_Mismatch:
		return .Protocol
	case .Limit:                                 return .Too_Large
	case .Head_Rejected:                         return .Protocol
	case .File_Io:                               return .File
	case .Allocation:                            return .Memory
	case .Cancelled:                             return .Stopped
	}
	return .Protocol
}

@(private)
grant_match :: proc(c: ^Client, a: ^Authority) -> ^Test_Grant {
	t := c.options.test
	if t == nil {return nil}
	for &g in t.grants {
		host, ok := authority_of(a.https, g.host, a.port)
		if !ok || authority_host(&host) != authority_host(a) || g.plain == a.https {continue}
		if g.port == a.port || (!g.plain && a.port == 443) {return &g}
	}
	return nil
}

@(private)
host_allowed :: proc(c: ^Client, a: ^Authority, kind: http.Host_Kind) -> bool {
	if e := c.options.endpoint; e != nil {return same_authority(a, &e.authority)}
	listed := c.options.any_host
	for h in c.options.hosts {
		if h == authority_host(a) {listed = true}
	}
	if !listed {return false}
	if grant_match(c, a) != nil {return true}
	return a.https && a.port == 443 && kind == .Dns
}

// Fields a caller must not set: they belong in the typed request fields.
@(private)
reserved_header :: proc(name, credential_header: string) -> bool {
	for r in ([]string{"authorization", "proxy-authorization", "cookie", "host", "idempotency-key"}) {
		if fold_equal(name, r) {return true}
	}
	return credential_header != "" && fold_equal(name, credential_header)
}

@(private)
travels :: proc(name: string) -> bool {
	return fold_equal(name, "accept") || fold_equal(name, "accept-language") || fold_equal(name, "user-agent")
}

@(private)
valid_value :: proc(s: string) -> bool {
	return http.valid_field_value(s)
}

@(private)
run :: proc(c: ^Client, r: Request, file: i32, signed: secret.Secret = nil) -> (Response, Failure) {
	if !c.ready {return {}, {code = .Invalid_Request}}
	limits, lok := normalize(r.limits)
	if !lok || r.method < .GET || r.method > .PATCH {return {}, {code = .Invalid_Request}}

	target, terr := http.parse_uri(r.url, true)
	if terr == .Policy_Denied {return {}, {code = .Host_Refused}}
	if terr != .None {return {}, {code = .Invalid_Request}}
	stated, aok := authority_of(target.tls, target.host, target.port)
	if !aok {return {}, {code = .Invalid_Request}}
	if !host_allowed(c, &stated, target.kind) {return {}, {code = .Host_Refused}}

	credential, has_credential := r.credential.?
	credential_header := has_credential ? credential.header : ""
	for h in r.headers {
		if reserved_header(h.name, credential_header) {return {}, {code = .Invalid_Request}}
	}
	if has_credential {
		if c.options.any_host || c.options.endpoint != nil || !http.is_token(credential.header) || !valid_value(credential.prefix) ||
		   !secret.visible(secret.expose(credential.value)) || credential.value == nil ||
		   !authority_named(credential.host, &stated) {
			return {}, {code = .Invalid_Request}
		}
	}
	if r.before_send.allowed != nil && (!r.foreground_admission || limits.attempts != 1 || limits.redirects != 0) {
		return {}, {code = .Invalid_Request}
	}
	if r.idempotency_key != "" && !valid_value(r.idempotency_key) {return {}, {code = .Invalid_Request}}
	if is_cancelled(r.cancel) || !admission_live(r.admission) {return {}, {code = .Cancelled}}

	// The Authorization value is built once and zeroed by the client allocator.
	credential_value: string
	if has_credential {
		text := secret.expose(credential.value)
		buf, err := make([]u8, len(credential.prefix) + len(text), c.allocator)
		if err != nil {return {}, {code = .Memory}}
		copy(buf, credential.prefix)
		copy(buf[len(credential.prefix):], text)
		credential_value = string(buf)
	}
	defer if has_credential {delete(credential_value, c.allocator)}

	ctx, cerr := new(Hop_Ctx, c.allocator)
	if cerr != nil {return {}, {code = .Memory}}
	defer free_with(ctx, c.allocator)
	ctx.client, ctx.cancel, ctx.limits = c, r.cancel, limits
	ctx.total_end = now_ns() + i64(limits.total)
	ctx.gzip, ctx.whole = r.gzip, r.whole
	ctx.admission, ctx.before_send = r.admission, r.before_send
	ctx.foreground_admission, ctx.interrupted = r.foreground_admission, r.interrupted
	ctx.file, ctx.stream, ctx.stream_user = file, r.stream, r.stream_user
	ctx.follow = limits.redirects > 0
	ctx.repeatable = r.method == .GET || r.method == .HEAD || r.idempotency_key != "" || r.repeatable
	ctx.repeat_refused = r.repeat_refused

	failure: Failure
	sent := false
	for attempt in 1 ..= limits.attempts {
		failure.attempts = attempt
		ctx.attempt = attempt
		method, body := r.method, r.body
		url := r.url
		owned_url: string
		defer delete(owned_url, c.allocator)
		current := stated
		live, filtered := has_credential, false
		hops := 0
		retry_wait: i64 = -1

		hop_loop: for {
			failure.hops = hops
			if is_cancelled(r.cancel) || !admission_live(r.admission) {return fail(failure, .Cancelled, sent)}
			now := now_ns()
			if now >= ctx.total_end {return fail(failure, .Timeout, sent)}
			if file >= 0 && !part_reset(file) {return fail(failure, .File, sent)}

			fields, ferr := make([dynamic]http.Field, 0, len(r.headers) + 3, c.allocator)
			if ferr != nil {return fail(failure, .Memory, sent)}
			defer delete(fields)
			for h in r.headers {
				if !filtered || travels(h.name) {append(&fields, h)}
			}
			if !filtered && r.idempotency_key != "" {append(&fields, http.Field{"Idempotency-Key", r.idempotency_key})}
			if live {append(&fields, http.Field{credential.header, credential_value})}
			if r.gzip {append(&fields, http.Field{"Accept-Encoding", "gzip"})}

			wire_uri := url
			signed_copy: []u8
			if signed != nil {
				variant, ok := signed_uri_copy(c, url, signed)
				if !ok {return fail(failure, .Memory, sent)}
				signed_copy = variant
				wire_uri = string(variant)
			}
			defer delete(signed_copy, c.allocator)
			left := time.Duration(ctx.total_end - now)
			req := http.Request {
				method      = method,
				uri         = wire_uri,
				headers     = fields[:],
				source      = body,
				allow_plain = true,
				auto_host   = true,
				decide      = decide,
				user        = ctx,
				limits      = {
					max_upload   = max(u64),
					max_response = limits.body,
					max_error    = limits.error_body,
					max_meta     = http.DEFAULT_META_CAP,
					connect      = min(limits.connect, left),
					request      = min(limits.head, left),
					idle         = min(limits.idle, left),
				},
			}
			ctx.refusal, ctx.redirect, ctx.retry, ctx.retry_after = .None, false, {}, -1
			response, hf := http.perform_with(req, dialer_for(ctx), c.allocator)
			if ctx.send_refused {return fail(failure, .Cancelled, false)}
			if hf.status != 0 {failure.status = hf.status}
			if hf.err != .None && hf.phase > .Handshake {sent = true}
			if hf.err == .None {
				// A request that was cancelled while it completed is still cancelled.
				failure.status = response.head.status
				return Response{status = response.head.status, body = response.body, count = response.count, inner = response},
					{status = response.head.status, attempts = attempt, hops = hops}
			}
			if is_cancelled(r.cancel) {return fail(failure, .Cancelled, sent)}
			if ctx.refusal != .None {return fail(failure, ctx.refusal, sent)}
			if now_ns() >= ctx.total_end {return fail(failure, .Timeout, sent)}
			if hf.err == .Head_Rejected {
				if ctx.redirect {
					next, ok := resolve_location(url, string(ctx.location[:ctx.location_n]), c.allocator)
					if !ok {return fail(failure, .Redirect_Refused, sent)}
					delete(owned_url, c.allocator)
					owned_url = next
					goal, gerr := http.parse_uri(next, true)
					if gerr != .None && gerr != .Policy_Denied {return fail(failure, .Redirect_Refused, sent)}
					facts := Hop_Facts {
						status   = hf.status,
						has_body = body_length(body) > 0,
						live     = live,
						hop      = hops,
						max_hops = limits.redirects,
					}
					to: Authority
					if gerr == .None {
						to, ok = authority_of(goal.tls, goal.host, goal.port)
						if !ok {return fail(failure, .Redirect_Refused, sent)}
						facts.target_https = goal.tls || grant_match(c, &to) != nil
						facts.target_allowed = host_allowed(c, &to, goal.kind)
						facts.same_authority = same_authority(&to, &stated)
					}
					step := hop_next(facts)
					if step.refuse != .None {return fail(failure, step.refuse, sent)}
					live = step.keep_credential
					if !same_authority(&to, &current) {filtered = true}
					current = to
					url = next
					if step.to_get && method != .HEAD {method, body = .GET, nil}
					hops += 1
					continue hop_loop
				}
				if ctx.retry.limited {
					failure.retry_after = ctx.retry_after
					return fail(failure, .Rate_Limited, sent)
				}
				if ctx.retry.again {
					retry_wait = ctx.retry.wait_ms
					// Only after a 429: that attempt changed nothing, so it must not speak for the next one.
					if !ctx.repeatable {sent, failure.status = false, 0}
					break hop_loop
				}
				return fail(failure, .Protocol, sent)
			}
			code := map_error(hf.err)
			next := retry_next(
				{
					repeatable   = ctx.repeatable,
					delivered    = ctx.delivered,
					code         = code,
					attempt      = attempt,
					attempts     = limits.attempts,
					retry_after  = -1,
					max_wait_ms  = i64(limits.max_retry_wait / time.Millisecond),
					remaining_ms = remaining_ms(ctx.total_end),
				},
			)
			if !next.again {return fail(failure, code, sent)}
			retry_wait = next.wait_ms
			break hop_loop
		}

		if !pause(c, r.cancel, time.Duration(retry_wait) * time.Millisecond) {return fail(failure, .Cancelled, sent)}
	}
	// retry_next never asks for an attempt past the limit.
	return fail(failure, .Protocol, sent)
}

@(private)
free_with :: proc(ctx: ^Hop_Ctx, allocator: mem.Allocator) {
	mem.free_with_size(ctx, size_of(Hop_Ctx), allocator)
}

@(private)
body_length :: proc(s: http.Source) -> u64 {
	return http.source_len(s)
}

@(private)
fail :: proc(f: Failure, code: Code, sent: bool) -> (Response, Failure) {
	f := f
	f.code = code
	f.delivery = f.status != 0 ? .Answered : sent ? .Unknown : .Not_Sent
	return {}, f
}

// Waits before the next attempt. False once the caller cancelled.
@(private)
pause :: proc(c: ^Client, stop: ^Cancel, d: time.Duration) -> bool {
	if t := c.options.test; t != nil && t.sleep != nil {
		t.sleep(t.ctx, d)
		return !is_cancelled(stop)
	}
	end := now_ns() + i64(d)
	for {
		if is_cancelled(stop) {return false}
		left := end - now_ns()
		if left <= 0 {return true}
		time.sleep(min(time.Duration(left), 10 * time.Millisecond))
	}
}
