// Test driver for the connector base, built with the shipped configuration
// (no GMAIL_FIXTURE). check.py gives it one operation and one JSON file;
// secrets arrive on standard input only and are never printed.
package main

import "core:crypto/cert_store"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import auth "../../../odin/connectors/auth"
import canceller "../canceller"
import gmail "../../../odin/connectors/gmail"
import registry "../../../odin/connectors/registry"
import secret "../../../odin/connectors/secret"
import transport "../../../odin/connectors/transport"
import http "../../../vendor/odin-http-client/odin/http"

foreign import libc_usage "system:c"

@(default_calling_convention = "c")
foreign libc_usage {
	getrusage :: proc(who: i32, usage: ^Usage) -> i32 ---
}

Usage :: struct {
	user_time, system_time: [2]i64,
	max_rss:                i64,
	rest:                   [13]i64,
}

Grant_Config :: struct {
	host:  string,
	port:  int,
	plain: bool,
}

Config :: struct {
	hosts:           []string,
	any_host:        bool,
	grants:          []Grant_Config,
	roots:           []string,
	system_roots:    bool,
	resolve:         map[string][]string,
	wall:            i64,
	record_waits:    bool,
	cancel_ms:       int,
	cancel_after:    string, // count cancel_ms from the moment this file exists
	method:          string,
	url:             string,
	headers:         [][]string,
	body:            string,
	key:             string,
	credential_host: string,
	body_limit:      u64,
	total_ms:        int,
	head_ms:         int,
	idle_ms:         int,
	redirects:       int,
	attempts:        int,
	max_wait_ms:     int,
	stream:          bool,
	download:        string,
	max_pages:       int,
	root:            string,
	service:         string,
	account:         string,
	subject:         string,
	expires_at:      i64,
	expect:          i64, // -1 for none
	now:             i64,
	rejected:        u64,
	wait_ms:         int,
	rendezvous:      string, // path prefix of the markers of spin_put and spin_inspect
	wrong_scope_read: int, // spin_inspect: the read, from 1, that shows other scopes; 0 none
	token_url:       string,
	revoke_url:      string,
	count:           int,
}

Secrets :: struct {
	access, refresh, client_private: string,
}

Result :: struct {
	code, delivery, status_text:          string,
	status, attempts, hops:               int,
	retry_after:                          i64,
	body:                                 string,
	body_len, stream_bytes, bytes:        u64,
	elapsed_ms:                           i64,
	cancel_lag_ms:                        i64, // from the cancellation to the result; -1 without one
	rss_growth:                           i64,
	waits:                                [dynamic]i64,
	dialed:                               [dynamic]string,
	steps:                                [dynamic]string,
	generation:                           u64,
	state, subject, access_sha:           string,
	expires_at:                           i64,
	accounts:                             []string,
	reads:                                int,
	met:                                  bool, // the other client of the rendezvous came
	observed:                             [dynamic]Observation,
}

// One record as a read saw it; a new one for each change.
Observation :: struct {
	generation:     u64,
	state, subject: string,
	expires_at:     i64,
}

config: Config
secrets: Secrets
result: Result
cancel: transport.Cancel
watcher: canceller.Watcher
cancelled_at: i64 // atomic; nanoseconds of the monotonic clock, 0 before the cancellation
roots: cert_store.Store
setup: transport.Test_Setup
grants: [dynamic]transport.Test_Grant
client: transport.Client

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(2)
}

// Releases the subjects that the observations own, and their array.
observations_destroy :: proc() {
	for o in result.observed {delete(o.subject)}
	delete(result.observed)
	result.observed = nil
}

emit :: proc() {
	out, err := json.marshal(result)
	observations_destroy()
	if err != nil {die("marshal")}
	os.write_string(os.stdout, string(out))
	os.write_string(os.stdout, "\n")
}

resolver :: proc(ctx: rawptr, host: string, out: []transport.Address) -> int {
	list, has := config.resolve[host]
	if !has {return 0}
	n := 0
	for text in list {
		if n == len(out) {break}
		address: transport.Address
		switch a in net.parse_address(text) {
		case net.IP4_Address:
			address = transport.ipv4(a[0], a[1], a[2], a[3])
		case net.IP6_Address:
			address.v6 = true
			address.b = transmute([16]u8)a
		case:
			die("bad address")
		}
		out[n] = address
		n += 1
	}
	return n
}

open_client :: proc() {
	cert_store.init(&roots)
	for path in config.roots {
		pem, err := os.read_entire_file(path, context.allocator)
		if err != nil || cert_store.append_pem(&roots, pem) != nil {die("roots")}
	}
	for g in config.grants {
		append(&grants, transport.Test_Grant{host = g.host, address = {127, 0, 0, 1}, port = u16(g.port), plain = g.plain})
	}
	setup.grants = grants[:]
	setup.roots = config.system_roots ? nil : &roots
	if len(config.resolve) > 0 {setup.resolve = resolver}
	if config.record_waits {
		setup.sleep = proc(_: rawptr, d: time.Duration) {append(&result.waits, i64(d / time.Millisecond))}
	}
	if config.wall != 0 {
		setup.wall = proc(_: rawptr) -> i64 {return config.wall}
	}
	setup.dialed = proc(_: rawptr, a: transport.Address, port: u16) {
		append(&result.dialed, a.v6 ? fmt.aprintf("v6:%d", port) : fmt.aprintf("%d.%d.%d.%d:%d", a.b[0], a.b[1], a.b[2], a.b[3], port))
	}
	if code := transport.client_open(&client, {hosts = config.hosts, any_host = config.any_host, test = &setup}); code != .None {
		die(transport.code_text(code))
	}
}

method_of :: proc(name: string) -> http.Method {
	switch name {
	case "HEAD":   return .HEAD
	case "POST":   return .POST
	case "PUT":    return .PUT
	case "DELETE": return .DELETE
	case "PATCH":  return .PATCH
	}
	return .GET
}

limits_of :: proc() -> transport.Limits {
	l := transport.default_limits()
	if config.body_limit != 0 {l.body = config.body_limit}
	if config.total_ms != 0 {l.total = time.Duration(config.total_ms) * time.Millisecond}
	if config.head_ms != 0 {l.head = time.Duration(config.head_ms) * time.Millisecond}
	if config.idle_ms != 0 {l.idle = time.Duration(config.idle_ms) * time.Millisecond}
	if config.max_wait_ms != 0 {l.max_retry_wait = time.Duration(config.max_wait_ms) * time.Millisecond}
	l.redirects = config.redirects
	if config.attempts != 0 {l.attempts = config.attempts}
	return l
}

request_of :: proc(token: secret.Secret) -> transport.Request {
	fields := make([dynamic]http.Field)
	for pair in config.headers {append(&fields, http.Field{pair[0], pair[1]})}
	r := transport.Request {
		method          = method_of(config.method),
		url             = config.url,
		headers         = fields[:],
		idempotency_key = config.key,
		limits          = limits_of(),
		cancel          = &cancel,
	}
	if config.body != "" {r.body = transmute([]u8)config.body}
	if config.credential_host != "" {
		r.credential = transport.Credential{host = config.credential_host, header = "Authorization", prefix = "Bearer ", value = token}
	}
	if config.stream {
		r.stream = proc(_: rawptr, data: []u8) -> http.Stream_Action {
			result.stream_bytes += u64(len(data))
			return .Continue
		}
	}
	return r
}

record :: proc(f: transport.Failure) {
	result.code = fmt.aprintf("%v", f.code)
	result.delivery = fmt.aprintf("%v", f.delivery)
	result.status, result.attempts, result.hops, result.retry_after = f.status, f.attempts, f.hops, f.retry_after
}

peak_rss :: proc() -> i64 {
	u: Usage
	getrusage(0, &u)
	return u.max_rss
}

// The caller ends the watcher with canceller.stop once the operation is over.
start_cancel :: proc() {
	if config.cancel_ms == 0 {return}
	job := canceller.Job {
		marker = config.cancel_after,
		delay = time.Duration(config.cancel_ms) * time.Millisecond,
		wait = canceller.MARKER_WAIT,
		cancel = &cancel,
		cancelled_at = &cancelled_at,
	}
	if !canceller.start(&watcher, job) {die("no thread for the cancellation")}
}

record_elapsed :: proc(start: time.Tick) {
	result.elapsed_ms = i64(time.tick_since(start) / time.Millisecond)
	at := sync.atomic_load(&cancelled_at)
	result.cancel_lag_ms = at == 0 ? -1 : i64(time.tick_since(time.Tick{at}) / time.Millisecond)
}

fetch :: proc() {
	open_client()
	token, _ := secret.make_secret(secrets.access)
	r := request_of(token)
	start_cancel()
	before := peak_rss()
	start := time.tick_now()
	if config.download != "" {
		bytes, status, f := transport.download(&client, r, config.download)
		record(f)
		result.bytes, result.status = bytes, status
	} else {
		resp, f := transport.perform(&client, r)
		record(f)
		result.body_len = resp.count
		result.body = strings.clone(string(resp.body[:min(len(resp.body), 200)]))
		transport.response_destroy(&resp)
	}
	record_elapsed(start)
	canceller.stop(&watcher)
	result.rss_growth = peak_rss() - before
}

pages :: proc() {
	open_client()
	pager: transport.Pager
	transport.pager_open(&pager, config.max_pages, 1 << 20)
	defer transport.pager_close(&pager)
	cursor: string
	token, _ := secret.make_secret(secrets.access)
	for {
		r := request_of(token)
		r.url = fmt.aprintf("%s?cursor=%s", config.url, cursor)
		resp, f := transport.perform(&client, r)
		if f.code != .None {
			record(f)
			return
		}
		cursor = strings.clone(string(resp.body))
		step := transport.pager_advance(&pager, cursor, resp.count)
		append(&result.steps, fmt.aprintf("%v", step))
		transport.response_destroy(&resp)
		if step != .More {return}
	}
}

store_open :: proc() -> auth.Store {
	s, st := auth.open(config.root, true)
	if st != .Ok {
		result.status_text = auth.status_text(st)
		emit()
		os.exit(0)
	}
	return s
}

// The token endpoint: POST the refresh token, take the new access token.
refresh :: proc(ctx: rawptr, g: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	body := fmt.aprintf("grant_type=refresh&token=%s", secret.expose(g.refresh_key))
	defer delete(body)
	r := transport.Request{method = .POST, url = config.token_url, body = transmute([]u8)body, limits = limits_of(), cancel = &cancel}
	resp, f := transport.perform(&client, r)
	defer transport.response_destroy(&resp)
	if f.code == .Cancelled {return .Cancelled}
	if f.code != .None {return .Failed}
	if resp.status == 400 {return .Rejected}
	if resp.status != 200 {return .Failed}
	Token :: struct {
		access_token, refresh_token: string,
		expires_in:                  i64,
	}
	t: Token
	if json.unmarshal(resp.body, &t) != nil {return .Failed}
	out.access, _ = secret.make_secret(t.access_token)
	out.refresh_key, _ = secret.make_secret(t.refresh_token)
	out.expires_at = config.now + t.expires_in
	return .Ok
}

remote_revoke :: proc(ctx: rawptr, g: ^auth.Grant) -> bool {
	body := fmt.aprintf("token=%s", secret.expose(g.refresh_key))
	defer delete(body)
	resp, f := transport.perform(&client, {method = .POST, url = config.revoke_url, body = transmute([]u8)body, limits = limits_of()})
	defer transport.response_destroy(&resp)
	return f.code == .None && resp.status == 200
}

acquisition :: proc() -> auth.Acquire {
	return auth.Acquire {
		service = config.service,
		account = config.account,
		now = proc(_: rawptr) -> i64 {return config.now},
		refresh = refresh,
		cancelled = proc(_: rawptr) -> bool {return sync.atomic_load(&cancel.flag) != 0},
		rejected = config.rejected,
		wait = i64(config.wait_ms) * i64(time.Millisecond),
	}
}

sha :: proc(text: string) -> string {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, text, digest[:])
	b := strings.builder_make()
	for x in digest {fmt.sbprintf(&b, "%02x", x)}
	return strings.to_string(b)
}

// An absent value stays absent; a supplied one that cannot become a secret is
// refused.
supplied :: proc(value: string, out: ^secret.Secret) -> bool {
	if value == "" {return true}
	ok: bool
	out^, ok = secret.make_secret(value)
	return ok
}

grant_destroy :: proc(g: ^auth.Grant) {
	secret.destroy(&g.access)
	secret.destroy(&g.refresh_key)
	secret.destroy(&g.client_private)
}

// The caller releases the secrets with grant_destroy. Refusal ends the driver
// with nothing owned.
make_grant :: proc(subject: string) -> auth.Grant {
	g := auth.Grant{subject = subject, scopes = "read", client_id = "fixture-client", expires_at = config.expires_at}
	if !supplied(secrets.access, &g.access) || !supplied(secrets.refresh, &g.refresh_key) || !supplied(secrets.client_private, &g.client_private) {
		grant_destroy(&g)
		die("a supplied secret was refused")
	}
	return g
}

RENDEZVOUS_LIMIT :: 2 * time.Minute

marker_of :: proc(name: string) -> string {
	return fmt.tprintf("%s.%s", config.rendezvous, name)
}

mark :: proc(name: string) -> bool {
	return os.write_entire_file(marker_of(name), "") == nil
}

// False when the other client does not come in time.
await :: proc(name: string) -> bool {
	path := marker_of(name)
	start := time.tick_now()
	for !os.exists(path) {
		if time.tick_since(start) >= RENDEZVOUS_LIMIT {return false}
		time.sleep(time.Millisecond)
	}
	return true
}

// Reads count times between the writes of spin_put. Every read is judged for
// its scopes, and each changed record keeps its subject in result.observed
// until emit. A refusal says that the run shows nothing; the caller releases
// the observations.
spin_inspect :: proc(s: ^auth.Store) -> (st: auth.Status, refusal: string) {
	if !await("halfway") {return .Ok, "rendezvous"}
	for i in 0 ..< config.count {
		sum, ist := auth.inspect(s, config.service, config.account)
		if ist != .Ok {return ist, ""}
		defer auth.summary_destroy(&sum)
		scopes := sum.scopes
		if i + 1 == config.wrong_scope_read {scopes = "other"}
		if scopes != "read" {return .Ok, "a read with other scopes"}
		state := sum.state == .Active ? "Active" : "other"
		changed := true
		if n := len(result.observed); n > 0 {
			last := &result.observed[n - 1]
			changed = sum.generation != last.generation || state != last.state || sum.subject != last.subject || sum.expires_at != last.expires_at
		}
		if changed {
			if _, err := append(&result.observed, Observation{sum.generation, state, sum.subject, sum.expires_at}); err != nil {return .Ok, "memory"}
			sum.subject = "" // the observation owns it now
		}
		result.reads += 1
		if i == 0 {
			if !mark("seen") {return .Ok, "marker"}
			result.met = true
		}
	}
	return .Ok, ""
}

store_command :: proc(op: string) {
	s := store_open()
	defer auth.close(&s)
	st := auth.Status.Ok
	switch op {
	case "put":
		expect: Maybe(u64)
		if config.expect >= 0 {expect = u64(config.expect)}
		g := make_grant(config.subject)
		result.generation, st = auth.put(&s, config.service, config.account, g, expect)
		grant_destroy(&g)
	case "inspect":
		sum: auth.Summary
		sum, st = auth.inspect(&s, config.service, config.account)
		result.state = fmt.aprintf("%v", sum.state)
		result.generation, result.expires_at, result.subject = sum.generation, sum.expires_at, sum.subject
	case "list":
		result.accounts, st = auth.list(&s, config.service)
	case "delete":
		st = auth.delete_account(&s, config.service, config.account)
	case "revoke":
		open_client()
		st = auth.revoke(&s, config.service, config.account, config.revoke_url != "" ? remote_revoke : nil, nil)
	case "acquire", "crash":
		open_client()
		start_cancel()
		start := time.tick_now()
		lease: auth.Lease
		lease, st = auth.acquire(&s, acquisition())
		record_elapsed(start)
		canceller.stop(&watcher)
		if st == .Ok {
			result.generation, result.expires_at = lease.generation, lease.expires_at
			result.access_sha = sha(secret.expose(lease.access))
		}
		if op == "crash" {
			assert(st != .Ok, "deliberate assertion while holding a lease")
		}
		auth.lease_destroy(&lease)
	case "spin_put":
		// Half way it stops until the reader has read between two writes.
		for i in 0 ..< config.count {
			subject := fmt.aprintf("subject-%d", i)
			g := make_grant(subject)
			result.generation, st = auth.put(&s, config.service, config.account, g)
			grant_destroy(&g)
			delete(subject)
			if st != .Ok {break}
			if i + 1 == config.count / 2 {
				if !mark("halfway") {die("marker")}
				if !await("seen") {die("rendezvous")}
				result.met = true
			}
		}
	case "spin_inspect":
		refusal: string
		st, refusal = spin_inspect(&s)
		if refusal != "" {
			observations_destroy()
			auth.close(&s) // die runs no deferred release
			die(refusal)
		}
		if n := len(result.observed); n > 0 {result.generation = result.observed[n - 1].generation}
	case:
		die("unknown operation")
	}
	result.status_text = auth.status_text(st)
}

// Every value that may hold a secret, printed through fmt to both streams.
format_values :: proc() {
	// The one owner; every value below borrows it.
	value, ok := secret.make_secret(secrets.access)
	if !ok {die("no secret to format")}
	defer secret.destroy(&value)
	credential := transport.Credential{host = "api.connector.test", header = "Authorization", prefix = "Bearer ", value = value}
	grant := auth.Grant{subject = "me", access = value, refresh_key = value, client_private = value}
	lease := auth.Lease{access = value, generation = 1}
	request := transport.Request{url = "https://api.connector.test/", credential = credential}
	failure := transport.Failure{code = .Io}
	fmt.println(value, credential, grant, lease, request, failure)
	fmt.printfln("%#v %#v %#v %#v %#v %#v", value, credential, grant, lease, request, failure)
	fmt.eprintln(value, credential, grant, lease, request, failure)
}

// Gmail as the consumer: a lease from the store, a client for the registered
// family and the shipped read path.
gmail_profile :: proc() -> int {
	s := store_open()
	defer auth.close(&s)
	family, found := registry.find("gmail")
	if !found {die("no gmail family")}
	hosts := make([dynamic]string)
	append(&hosts, ..family.hosts)
	append(&hosts, ..config.hosts) // the token endpoint of the fixture
	config.hosts = hosts[:]
	open_client()
	lease, st := auth.acquire(&s, acquisition())
	if st != .Ok {die(auth.status_text(st))}
	defer auth.lease_destroy(&lease)
	allowed := [?]gmail.Grant{{account = config.account, op = .Profile, readonly = true, expires = config.now + 100, store_read = true}}
	context_value := gmail.Context{principal = "driver", grants = allowed[:], now = config.now}
	env := gmail.Env{ctx = &context_value, client = &client, bearer = lease.access}
	return gmail.run(&env, {"profile", "--account", config.account})
}

main :: proc() {
	if len(os.args) != 3 {die("usage: driver <operation> <config.json>")}
	data, err := os.read_entire_file(os.args[2], context.allocator)
	config.expect = -1
	if err != nil || json.unmarshal(data, &config) != nil {die("config")}
	input: [dynamic]u8
	buf: [4096]u8
	for {
		n, rerr := os.read(os.stdin, buf[:])
		if n <= 0 || rerr != nil {break}
		append(&input, ..buf[:n])
	}
	if len(input) > 0 && json.unmarshal(input[:], &secrets) != nil {die("secrets")}
	switch os.args[1] {
	case "fetch":
		fetch()
	case "pages":
		pages()
	case "format":
		format_values()
		return
	case "gmail":
		code := gmail_profile()
		os.exit(code)
	case:
		store_command(os.args[1])
	}
	emit()
}
