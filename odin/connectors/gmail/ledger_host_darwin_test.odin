#+test
#+build darwin
package gmail

// Collection runs on a reused host, with and without a loopback provider: the
// host ledger is empty after each one and the durable charges are exact. The
// tests in ledger_darwin_test.odin call these.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private)
HOST_NOW :: 10
@(private = "file")
HOST_EXPIRY :: 1_000_000
@(private = "file")
HOST_OPS := [?]Operation{.Collect, .Resume, .Messages_List, .Message_Get}

@(private)
host_grants :: proc() -> (grants: [len(HOST_OPS)]Grant) {
	for op, i in HOST_OPS {
		grants[i] = Grant{account = "acct1", op = op, readonly = true, expires = HOST_EXPIRY, store_read = true, store_write = true}
	}
	return
}

// Runs the request of args. Arguments that do not parse are reported once and
// nothing is dispatched.
@(private = "file")
dispatched :: proc(args: []string, env: ^Env, out: ^strings.Builder, run: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status, data: rawptr, report: Report, loc := #caller_location) -> (Status, bool) {
	req, ok := reported_request(args, data, report, loc)
	if !ok {return .Invalid, false}
	return run(env, req, out), true
}

// Arguments that do not parse reach no run and send nothing.
@(private = "file")
check_unparsed_dispatch :: proc(t: ^testing.T) {
	// A run that was reached leaves a request behind.
	reached :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
		env.requests += 1
		return .Ok
	}
	env: Env
	out: strings.Builder
	reports := 0
	_, sent := dispatched({"nonsense", "--account", "acct1"}, &env, &out, reached, &reports, count_report)
	testing.expect(t, !sent, "arguments that do not parse were dispatched")
	testing.expect_value(t, reports, 1)
	testing.expect_value(t, env.requests, 0)
}

// One collection run on a reused host. The host ledger must be empty after it.
@(private)
host_run :: proc(t: ^testing.T, env: ^Env, command, q: string, want: Status, output := "", loc := #caller_location) {
	out := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&out)
	st, sent := dispatched({command, "--account", "acct1", "--q", q}, env, &out, run_collect, t, report_to_test, loc)
	if !sent {return}
	testing.expect_value(t, st, want, loc = loc)
	testing.expect_value(t, env.ledger, Ledger{}, loc = loc)
	got := strings.to_string(out)
	testing.expectf(t, strings.contains(got, output) && (len(output) > 0 || len(got) == 0), "output %q", got, loc = loc)
}

// A second connection that holds a read lock. A writer can run every statement
// and then fails at COMMIT after the busy timeout. On false there is no lock and
// no handle, and the run that needs them may not start.
@(private = "file")
hold_reader :: proc(calls: ^Calls, path: string) -> (Store, bool) {
	s, st := calls_open(calls, path, true)
	if !needed(st == .Ok, "the reader does not open", calls.data, calls.report) {return {}, false}
	if !needed(calls_lock(calls, &s), "the reader holds no lock", calls.data, calls.report) {
		store_close(&s)
		return {}, false
	}
	return s, true
}

// Ends the read lock and closes the handle, also when the rollback fails.
@(private = "file")
release_reader :: proc(calls: ^Calls, s: ^Store) -> bool {
	ended := exec(s, "ROLLBACK")
	store_close(s)
	return needed(ended, "the read lock was not released", calls.data, calls.report)
}

// host_run counted as one dispatched run.
@(private = "file")
calls_run :: proc(t: ^testing.T, calls: ^Calls, env: ^Env, command, q: string, want: Status, output := "", loc := #caller_location) {
	calls.runs += 1
	host_run(t, env, command, q, want, output, loc)
}

// Exits that need no provider. They hold in both build configurations. A refused
// prerequisite is one report and no later step runs.
@(private)
reused_host_stays_empty_without_a_provider :: proc(t: ^testing.T) {
	check_unparsed_dispatch(t)
	clean := Calls{report = report_to_test, data = t}
	unprovided_runs(t, &clean)
	testing.expect(t, clean.opens == 3 && clean.creates == 1 && clean.locks == 1 && clean.runs == 6 && clean.loads == 1 && clean.begins == 1 && clean.rollbacks == 1, "another number of steps")
	Row :: struct {
		fault:                                           Fault,
		at, opens, creates, locks, runs, loads, begins: int,
	}
	rows := [?]Row {
		{.Open_Failed, 1, 1, 0, 0, 0, 0, 0},
		{.Create_Refused, 1, 1, 1, 0, 1, 0, 0},
		// Without a reader the locks are still checked, by a third open.
		{.Open_Failed, 2, 3, 1, 0, 1, 0, 1},
		{.Lock_Refused, 1, 3, 1, 1, 1, 0, 1},
		{.Open_Failed, 3, 3, 1, 1, 6, 1, 0},
		{.Begin_Refused, 1, 3, 1, 1, 6, 1, 1},
	}
	for row in rows {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = row.fault, at = row.at}
		unprovided_runs(t, &calls)
		testing.expectf(t, reports == 1 && calls.opens == row.opens && calls.creates == row.creates && calls.locks == row.locks && calls.runs == row.runs && calls.loads == row.loads && calls.begins == row.begins,
			"%v at %d: %d reports, %d opens, %d creates, %d locks, %d runs, %d loads, %d begins", row.fault, row.at, reports, calls.opens, calls.creates, calls.locks, calls.runs, calls.loads, calls.begins)
	}
}

@(private = "file")
unprovided_runs :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	grants := host_grants()
	ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
	env := Env{ctx = &ctx, store_root = root}
	s, st := calls_open(calls, path, true)
	if !needed(st == .Ok, "the store does not open", calls.data, calls.report) {return}
	defer store_close(&s)

	calls_run(t, calls, &env, "resume", "x", .Invalid)
	if !needed(calls_create(calls, &s, key) == .Ok, "there is no new head", calls.data, calls.report) {return}
	// The first budget row cannot commit.
	reader, held := hold_reader(calls, path)
	if !held {
		expect_unlocked(calls, path)
		return
	}
	calls_run(t, calls, &env, "resume", "x", .Storage)
	if !release_reader(calls, &reader) {return}
	if !no_budget(&s, key, calls.data, calls.report) {return}
	ctx.grants = nil
	calls_run(t, calls, &env, "resume", "x", .Denied)
	ctx.grants = grants[:]
	// No port means the first fetch fails after the ledger began.
	calls_run(t, calls, &env, "resume", "x", .Unimplemented)
	calls_run(t, calls, &env, "collect", "x", .Invalid)
	c, found, lst := calls_load(calls, &s, key)
	defer collection_destroy(&c)
	if !loaded_head(found, lst, calls.data, calls.report) {return}
	if !published(t, &s, key, &c, {"A"}, "") {return}
	calls_run(t, calls, &env, "resume", "x", .Ok, `"pages":0,"messages":1,"complete":true`)
	testing.expect_value(t, env.requests, 0)
	testing.expect_value(t, env.bytes, 0)
	testing.expect_value(t, ctx.now, i64(HOST_NOW))
	expect_usage(t, &s, key, 0, 0, 0, 0, 0)
	expect_unlocked(calls, path)
}

// Keeps the imports used when the provider is excluded.
@(private = "file")
_Socket :: net.TCP_Socket
@(private = "file")
_Worker :: thread.Thread
@(private = "file")
_Lock :: sync.Mutex
@(private = "file")
_Arena :: mem.Dynamic_Arena
@(private = "file")
_Span :: time.Duration
@(private = "file")
_Count :: c.int
@(private = "file")
_Fd :: posix.FD
_ :: fmt
_ :: os.read_entire_file

when FIXTURE {
	// Synthetic loopback provider. Page one lists ma and mb, page two mb and mc.
	// ma carries one three byte text attachment.
	@(private = "file")
	PAGE_ONE := `{"messages":[{"id":"ma","threadId":"t1"},{"id":"mb","threadId":"t1"}],"nextPageToken":"p2"}`
	@(private = "file")
	PAGE_TWO := `{"messages":[{"id":"mb","threadId":"t1"},{"id":"mc","threadId":"t2"}]}`
	@(private = "file")
	DETAIL_A := `{"id":"ma","threadId":"t1","snippet":"a","payload":{"partId":"","mimeType":"multipart/mixed","filename":"","body":{"size":0},"parts":[{"partId":"1","mimeType":"text/plain","filename":"n.txt","body":{"attachmentId":"a1","size":3}}]}}`
	@(private = "file")
	DETAIL_B := `{"id":"mb","threadId":"t1","snippet":"b"}`
	@(private = "file")
	DETAIL_C := `{"id":"mc","threadId":"t2","snippet":"c"}`
	// Final pages with a downloaded text part and a part that is only recorded.
	// Attachments are staged in part id order, so md stages the text first and
	// me the recorded part first.
	@(private = "file")
	PAGE_FINAL := `{"messages":[{"id":"md","threadId":"t3"}]}`
	@(private = "file")
	PAGE_SWAPPED := `{"messages":[{"id":"me","threadId":"t3"}]}`
	@(private = "file")
	DETAIL_E := `{"id":"me","threadId":"t3","snippet":"e","payload":{"partId":"","mimeType":"multipart/mixed","filename":"","body":{"size":0},"parts":[{"partId":"1","mimeType":"application/pdf","filename":"d.pdf","body":{"attachmentId":"a2","size":9}},{"partId":"2","mimeType":"text/plain","filename":"n.txt","body":{"attachmentId":"a1","size":3}}]}}`
	@(private = "file")
	DETAIL_D := `{"id":"md","threadId":"t3","snippet":"d","payload":{"partId":"","mimeType":"multipart/mixed","filename":"","body":{"size":0},"parts":[{"partId":"1","mimeType":"text/plain","filename":"n.txt","body":{"attachmentId":"a1","size":3}},{"partId":"2","mimeType":"application/pdf","filename":"d.pdf","body":{"attachmentId":"a2","size":9}}]}}`
	@(private = "file")
	PAGE_EMPTY := `{}`
	@(private = "file")
	ENVELOPE := `{"size":3,"data":"YWJj"}`
	@(private = "file")
	FAILURE := `{}`
	@(private = "file")
	PROFILE := `{"emailAddress":"reader@example.test","messagesTotal":1,"threadsTotal":1,"historyId":"1"}`

	// The live cursor of a seeded collection. It has bytes that only an escaped
	// request carries whole, and a length that no other staged copy has.
	@(private = "file")
	CURSOR := "p 3% the live cursor of page three"
	// CURSOR as a request has to spell it, written out and not computed.
	@(private = "file")
	LIVE_PAGE := "pageToken=p%203%25%20the%20live%20cursor%20of%20page%20three"

	// A client that stalls this long loses its connection.
	@(private = "file")
	IO_LIMIT :: 30 * time.Second

	// The bound of each wait of the test client and of the test itself: connect,
	// the whole send, the whole receive and each state of the worker. Progress
	// does not restart it.
	@(private = "file")
	CLIENT_LIMIT :: 10 * time.Second

	// One worker answers loopback connections until provider_stop. Every socket
	// is non-blocking and every wait looks at stop, so no state of a client can
	// keep the worker. The thread that started the provider owns it.
	@(private = "file")
	Provider :: struct {
		listener:  net.TCP_Socket,
		listening: bool, // the listener is open; only the owner uses it
		port:      int,
		worker:    ^thread.Thread,
		joins:     int, // workers destroyed; only the owner uses it
		stop:      bool, // atomic
		hold:      bool, // atomic: leave connections queued
		broken:    bool, // atomic: make the next accept fail
		failed:    bool, // atomic: the worker gave up and serves nothing more
		accepted:  int, // atomic
		closed:    int, // atomic
		consumed:  int, // atomic: bytes of request heads read
		lock:      sync.Mutex, // guards the fields below
		fail_from: string, // a target holding this text answers 500; lifetime: a literal
		status:    int, // not zero: every answer has this status and filler bytes
		declared:  int, // the Content-Length of that answer
		written:   int, // the bytes of it that are sent, at most 4096
		requests:  int,
		bytes:     int,
		listed:    [512]u8, // the request line of the last message list
		listed_n:  int,
	}

	@(private = "file")
	provider_fail :: proc(p: ^Provider, target: string) {
		sync.guard(&p.lock)
		p.fail_from = target
	}

	@(private = "file")
	provider_reply :: proc(p: ^Provider, status, declared, written: int) {
		sync.guard(&p.lock)
		p.status, p.declared, p.written = status, declared, written
	}

	@(private = "file")
	provider_totals :: proc(p: ^Provider) -> (requests, bytes: int) {
		sync.guard(&p.lock)
		return p.requests, p.bytes
	}

	@(private = "file")
	provider_failing :: proc(p: ^Provider) -> bool {
		sync.guard(&p.lock)
		return len(p.fail_from) > 0
	}

	@(private = "file")
	given_up :: proc(p: ^Provider, since: time.Tick) -> bool {
		return sync.atomic_load(&p.stop) || time.tick_since(since) > IO_LIMIT
	}

	// Reads one request head and answers it. A head that never completes is not
	// answered and not counted.
	@(private = "file")
	provider_answer :: proc(p: ^Provider, client: net.TCP_Socket) {
		buf: [8192]u8
		n := 0
		start := time.tick_now()
		for n < len(buf) && !strings.contains(string(buf[:n]), "\r\n\r\n") {
			if given_up(p, start) {return}
			got, rerr := net.recv_tcp(client, buf[n:])
			if rerr == .Would_Block {
				time.sleep(time.Millisecond)
				continue
			}
			if rerr != nil || got <= 0 {return}
			n += got
			sync.atomic_add(&p.consumed, got)
		}
		head := string(buf[:n])
		// A full buffer without the blank line is no head.
		if !strings.contains(head, "\r\n\r\n") {return}
		line := head[:max(strings.index(head, " HTTP/"), 0)]
		status, body := 200, FAILURE
		filler: [4096]u8
		for &b in filler {b = 'x'}
		declared := -1
		wide: [7600]u8
		sync.lock(&p.lock)
		if strings.contains(line, "/messages?") {p.listed_n = copy(p.listed[:], line)}
		switch {
		case p.status != 0:
			status, body, declared = p.status, string(filler[:p.written]), p.declared
		case strings.contains(line, "/profile?"):
			body = PROFILE
		case len(p.fail_from) > 0 && strings.contains(line, p.fail_from):
			status = 500
		case strings.contains(line, "q=wide") || strings.contains(line, "/messages/w"):
			body = wide_body(wide[:], line)
		case strings.contains(line, "/attachments/a1"):
			body = ENVELOPE
		case strings.contains(line, "/messages/ma?"):
			body = DETAIL_A
		case strings.contains(line, "/messages/mb?"):
			body = DETAIL_B
		case strings.contains(line, "/messages/mc?"):
			body = DETAIL_C
		case strings.contains(line, "/messages/md?"):
			body = DETAIL_D
		case strings.contains(line, "/messages/me?"):
			body = DETAIL_E
		case strings.contains(line, "q=emptylast") && strings.contains(line, LIVE_PAGE):
			body = PAGE_EMPTY
		// Only the live cursor of the seeded collection gets the final page.
		case strings.contains(line, "q=textfirst") && strings.contains(line, LIVE_PAGE):
			body = PAGE_FINAL
		case strings.contains(line, "q=metafirst") && strings.contains(line, LIVE_PAGE):
			body = PAGE_SWAPPED
		case strings.contains(line, "q=textfirst") || strings.contains(line, "q=metafirst"):
			status = 500
		// One message with a text part and a part that is only recorded.
		case strings.contains(line, "q=mixed"):
			body = PAGE_FINAL
		case strings.contains(line, "pageToken=p2"):
			body = PAGE_TWO
		case:
			body = PAGE_ONE
		}
		// Counted before the reply, so the client reads settled totals.
		p.requests += 1
		p.bytes += len(body)
		sync.unlock(&p.lock)
		reply: [8192]u8
		text := fmt.bprintf(reply[:], "HTTP/1.1 %d X\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, len(body) if declared < 0 else declared, body)
		data := transmute([]u8)text
		sent := 0
		for sent < len(data) {
			if given_up(p, start) {return}
			wrote, serr := net.send_tcp(client, data[sent:])
			sent += wrote
			if serr == .Would_Block {
				time.sleep(time.Millisecond)
				continue
			}
			if serr != nil {return}
		}
	}

	// The answers of a collection of as many pages as the digit after q=wide.
	// Page k lists wka, wkb and wkc of thread tk, and every message has a
	// snippet of the same length.
	@(private = "file")
	wide_body :: proc(buf: []u8, line: string) -> string {
		if at := strings.index(line, "/messages/w"); at >= 0 {
			id := line[at + len("/messages/"):][:3]
			snippet: [7000]u8
			for &b in snippet {b = 'x'}
			return fmt.bprintf(buf, `{{"id":"%s","threadId":"t%s","snippet":"%s"}}`, id, id[1:2], string(snippet[:]))
		}
		page := 1
		if at := strings.index(line, "pageToken=w"); at >= 0 {page = int(line[at + len("pageToken=w")] - '0')}
		pages := int(line[strings.index(line, "q=wide") + len("q=wide")] - '0')
		n := len(fmt.bprintf(buf, `{{"messages":[{{"id":"w%da","threadId":"t%d"}},{{"id":"w%db","threadId":"t%d"}},{{"id":"w%dc","threadId":"t%d"}}]`, page, page, page, page, page, page))
		if page < pages {n += len(fmt.bprintf(buf[n:], `,"nextPageToken":"w%d"`, page + 1))}
		n += len(fmt.bprintf(buf[n:], `}}`))
		return string(buf[:n])
	}

	@(private = "file")
	provider_serve :: proc(p: ^Provider) {
		for !sync.atomic_load(&p.stop) {
			broken := sync.atomic_load(&p.broken)
			if !broken && sync.atomic_load(&p.hold) {
				time.sleep(time.Millisecond)
				continue
			}
			client: net.TCP_Socket
			if !broken {
				aerr: net.Accept_Error
				client, _, aerr = net.accept_tcp(p.listener)
				if aerr == .Would_Block {
					time.sleep(time.Millisecond)
					continue
				}
				broken = aerr != nil
			}
			if broken {
				sync.atomic_store(&p.failed, true)
				return
			}
			sync.atomic_add(&p.accepted, 1)
			if net.set_blocking(client, false) == nil {provider_answer(p, client)}
			net.close(client)
			sync.atomic_add(&p.closed, 1)
		}
	}

	// A failed start leaves p as provider_stop accepts it.
	@(private = "file")
	provider_start :: proc(t: ^testing.T, p: ^Provider) {
		listener, lerr := net.listen_tcp({address = net.IP4_Loopback, port = 0})
		if lerr != nil {testing.fail_now(t, "cannot listen on loopback")}
		p.listener, p.listening = listener, true
		bound, berr := net.bound_endpoint(listener)
		if berr != nil || net.set_blocking(listener, false) != nil {
			provider_stop(p)
			testing.fail_now(t, "cannot set up the loopback listener")
		}
		p.port = bound.port
		// lifetime: p is the caller's, which joins the worker in provider_stop.
		p.worker = thread.create_and_start_with_poly_data(p, provider_serve)
		if p.worker == nil {
			provider_stop(p)
			testing.fail_now(t, "cannot start the provider")
		}
	}

	// Ends the worker from any state, then closes the listener. Safe twice and on
	// a provider that never started. It needs no connection of its own.
	@(private = "file")
	provider_stop :: proc(p: ^Provider) {
		sync.atomic_store(&p.stop, true)
		if p.worker != nil {
			thread.destroy(p.worker) // joins
			p.worker = nil
			p.joins += 1
		}
		if p.listening {
			net.close(p.listener)
			p.listening = false
		}
	}

	@(private = "file")
	Client_Status :: enum {
		Ok,
		Closed, // the peer closed in order
		Provider_Failed,
		Timeout,
		Broken,
	}

	// Waits until count reaches at least want, the worker gives up or the bound
	// passes.
	@(private = "file")
	await_count :: proc(p: ^Provider, count: ^int, want: int) -> Client_Status {
		start := time.tick_now()
		for sync.atomic_load(count) < want {
			if sync.atomic_load(&p.failed) {return .Provider_Failed}
			if time.tick_since(start) > CLIENT_LIMIT {return .Timeout}
			time.sleep(time.Millisecond)
		}
		return .Ok
	}

	// Waits until the client socket is ready, within the bound that began at start.
	@(private = "file")
	client_wait :: proc(p: ^Provider, client: net.TCP_Socket, events: posix.Poll_Event, start: time.Tick) -> Client_Status {
		for {
			if sync.atomic_load(&p.failed) {return .Provider_Failed}
			if time.tick_since(start) > CLIENT_LIMIT {return .Timeout}
			ready := posix.pollfd{fd = posix.FD(client), events = events}
			n := posix.poll(&ready, 1, c.int(10))
			if n > 0 {return .Ok}
			if n < 0 && posix.errno() != .EINTR {return .Broken}
		}
	}

	// A connected socket that never blocks. Only .Ok returns one to close.
	@(private = "file")
	client_connect :: proc(p: ^Provider) -> (net.TCP_Socket, Client_Status) {
		any_socket, cerr := net.create_socket(.IP4, .TCP)
		if cerr != nil {return {}, .Broken}
		client := any_socket.(net.TCP_Socket)
		if net.set_blocking(client, false) != nil {
			net.close(client)
			return {}, .Broken
		}
		address := posix.sockaddr_in {
			sin_len    = size_of(posix.sockaddr_in),
			sin_family = .INET,
			sin_port   = u16be(p.port),
			sin_addr   = transmute(posix.in_addr)[4]u8{127, 0, 0, 1},
		}
		start := time.tick_now()
		status := Client_Status.Ok
		if posix.connect(posix.FD(client), (^posix.sockaddr)(&address), posix.socklen_t(size_of(address))) != .OK {
			if e := posix.errno(); e != .EINPROGRESS && e != .EINTR {
				status = .Broken
			} else if status = client_wait(p, client, {.OUT}, start); status == .Ok {
				failure: c.int
				length := posix.socklen_t(size_of(failure))
				if posix.getsockopt(posix.FD(client), posix.SOL_SOCKET, .ERROR, &failure, &length) != .OK || failure != 0 {
					status = .Broken
				}
			}
		}
		if status != .Ok {
			net.close(client)
			return {}, status
		}
		return client, .Ok
	}

	@(private = "file")
	client_send :: proc(p: ^Provider, client: net.TCP_Socket, request: string) -> Client_Status {
		data := transmute([]u8)request
		start := time.tick_now()
		sent := 0
		for sent < len(data) {
			if time.tick_since(start) > CLIENT_LIMIT {return .Timeout}
			wrote, serr := net.send_tcp(client, data[sent:])
			sent += wrote
			if serr == .Would_Block || (serr == nil && wrote == 0) {
				if status := client_wait(p, client, {.OUT}, start); status != .Ok {return status}
				continue
			}
			if serr != nil {return .Broken}
		}
		return .Ok
	}

	// Reads until the peer closes. Only that is .Closed: a full buffer, a reset
	// and every other error are not.
	@(private = "file")
	client_receive :: proc(p: ^Provider, client: net.TCP_Socket, buf: []u8) -> (n: int, status: Client_Status) {
		start := time.tick_now()
		for n < len(buf) {
			if time.tick_since(start) > CLIENT_LIMIT {return n, .Timeout}
			got, rerr := net.recv_tcp(client, buf[n:])
			if rerr == .Would_Block {
				if waited := client_wait(p, client, {.IN}, start); waited != .Ok {return n, waited}
				continue
			}
			if rerr != nil {return n, .Broken}
			if got == 0 {return n, .Closed}
			n += got
		}
		return n, .Broken
	}

	// Stops a provider from one state of a client and checks what it accepted,
	// charged and released. The socket is closed on every path, after the stop.
	@(private = "file")
	stops_from :: proc(t: ^testing.T, name, sent: string, connect: bool) {
		p: Provider
		provider_start(t, &p)
		client: net.TCP_Socket
		connected := false
		defer {
			provider_stop(&p)
			if connected {net.close(client)}
		}
		if connect {
			status: Client_Status
			client, status = client_connect(&p)
			connected = status == .Ok
			if !testing.expectf(t, connected, "%s: connect %v", name, status) {return}
			testing.expect_value(t, client_send(&p, client, sent), Client_Status.Ok)
			testing.expect_value(t, await_count(&p, &p.accepted, 1), Client_Status.Ok)
			// The head is partly consumed, not only queued.
			testing.expect_value(t, await_count(&p, &p.consumed, len(sent)), Client_Status.Ok)
		}
		start := time.tick_now()
		provider_stop(&p)
		testing.expectf(t, time.tick_since(start) < 10 * time.Second, "%s: stop took too long", name)
		testing.expectf(t, p.worker == nil && !p.listening && p.joins == 1, "%s: not released", name)
		testing.expect_value(t, sync.atomic_load(&p.closed), sync.atomic_load(&p.accepted))
		testing.expect_value(t, sync.atomic_load(&p.accepted), 1 if connect else 0)
		requests, bytes := provider_totals(&p)
		testing.expectf(t, requests == 0 && bytes == 0, "%s: charged %d %d", name, requests, bytes)
		provider_stop(&p)
		testing.expect_value(t, p.joins, 1)
		if connected {
			buf: [16]u8
			got, status := client_receive(&p, client, buf[:])
			testing.expectf(t, got == 0 && status == .Closed, "%s: %d bytes, %v", name, got, status)
		}
	}

	// A client is queued and the accept then fails: the client hears of it instead
	// of waiting for a reply.
	@(private = "file")
	a_failed_accept_reaches_the_client :: proc(t: ^testing.T) {
		p := Provider{hold = true}
		provider_start(t, &p)
		defer provider_stop(&p)
		client, status := client_connect(&p)
		if !testing.expect_value(t, status, Client_Status.Ok) {return}
		defer net.close(client)
		testing.expect_value(t, client_send(&p, client, "GET /gmail/v1/users/me/messages/mb?x HTTP/1.1\r\n\r\n"), Client_Status.Ok)
		sync.atomic_store(&p.broken, true)
		buf: [16]u8
		got, received := client_receive(&p, client, buf[:])
		testing.expect_value(t, got, 0)
		testing.expect_value(t, received, Client_Status.Provider_Failed)
		provider_stop(&p)
		provider_stop(&p)
		testing.expect_value(t, p.joins, 1)
		testing.expect_value(t, sync.atomic_load(&p.accepted), 0)
		requests, bytes := provider_totals(&p)
		testing.expect(t, requests == 0 && bytes == 0)
	}

	// A head of exactly the request buffer. Without the blank line it is closed
	// unanswered and uncounted. With it, sent in two parts that split the
	// terminator, it gets one reply.
	@(private = "file")
	only_a_whole_head_is_answered :: proc(t: ^testing.T) {
		START :: "GET /gmail/v1/users/me/messages/mb?x HTTP/1.1\r\nX-Pad: "
		head: [8192]u8
		copy(head[:], START)
		for i in len(START) ..< len(head) {head[i] = 'a'}
		for terminated in ([]bool{false, true}) {
			if terminated {copy(head[len(head) - 4:], "\r\n\r\n")}
			p: Provider
			provider_start(t, &p)
			defer provider_stop(&p)
			client, status := client_connect(&p)
			if !testing.expect_value(t, status, Client_Status.Ok) {return}
			defer net.close(client)
			first := len(head) - 2 if terminated else len(head)
			if !testing.expect_value(t, client_send(&p, client, string(head[:first])), Client_Status.Ok) {return}
			if terminated {
				// The first half of the terminator is read before the rest leaves.
				if !testing.expect_value(t, await_count(&p, &p.consumed, first), Client_Status.Ok) {return}
				if !testing.expect_value(t, client_send(&p, client, string(head[first:])), Client_Status.Ok) {return}
			}
			reply: [1024]u8
			n, received := client_receive(&p, client, reply[:])
			testing.expect_value(t, received, Client_Status.Closed)
			testing.expect_value(t, sync.atomic_load(&p.consumed), len(head))
			requests, bytes := provider_totals(&p)
			if terminated {
				testing.expect(t, strings.has_suffix(string(reply[:n]), DETAIL_B))
				testing.expect_value(t, strings.count(string(reply[:n]), "HTTP/1.1 "), 1)
				testing.expect_value(t, requests, 1)
				testing.expect_value(t, bytes, len(DETAIL_B))
			} else {
				testing.expect_value(t, n, 0)
				testing.expect_value(t, requests, 0)
				testing.expect_value(t, bytes, 0)
			}
			start := time.tick_now()
			provider_stop(&p)
			testing.expect(t, time.tick_since(start) < 10 * time.Second)
			testing.expect_value(t, p.joins, 1)
		}
	}

	// Stops an idle provider, one with a half sent head and one with a silent
	// client, and one whose accept failed, then uses a new one. Each stop ends the
	// worker once, closes what it accepted and charges nothing for a head that
	// never completed.
	@(private)
	the_provider_stops_from_every_state :: proc(t: ^testing.T) {
		never: Provider
		provider_stop(&never)
		provider_stop(&never)
		testing.expect_value(t, never.joins, 0)

		stops_from(t, "idle", "", false)
		stops_from(t, "partial head", "GET /gmail/v1/users/me/messages/mb?", true)
		stops_from(t, "silent client", "", true)
		a_failed_accept_reaches_the_client(t)
		only_a_whole_head_is_answered(t)

		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		client, status := client_connect(&p)
		if !testing.expect_value(t, status, Client_Status.Ok) {return}
		defer net.close(client)
		testing.expect_value(t, client_send(&p, client, "GET /gmail/v1/users/me/messages/mb?x HTTP/1.1\r\n\r\n"), Client_Status.Ok)
		reply: [1024]u8
		n, received := client_receive(&p, client, reply[:])
		testing.expect_value(t, received, Client_Status.Closed)
		testing.expect(t, strings.has_suffix(string(reply[:n]), DETAIL_B))
		requests, bytes := provider_totals(&p)
		testing.expect_value(t, requests, 1)
		testing.expect_value(t, bytes, len(DETAIL_B))
	}

	// One reused host and the totals its durable row must hold.
	@(private = "file")
	Host :: struct {
		env:      Env,
		provider: Provider,
		requests: u64, // settled requests of collection x
		bytes:    u64,
		refs:     u64,
		// lifetime: owned by the scenario that owns this value.
		calls:    ^Calls,
	}

	// Runs once and checks dispatches, the host counters, the clock, the durable
	// row of collection x as a fresh handle reads it, and that no lock remains.
	// False after one report: the row was not read or the lock not checked, and
	// the scenario stops.
	@(private = "file")
	step_run :: proc(t: ^testing.T, h: ^Host, command: string, want: Status, dispatches: int, output := "", pending := 0, loc := #caller_location) -> bool {
		h.calls.steps += 1
		seen, sent := provider_totals(&h.provider)
		requests, now := h.env.requests, h.env.ctx.now
		received := h.env.bytes
		host_run(t, &h.env, command, "x", want, output, loc)
		after, body_bytes := provider_totals(&h.provider)
		testing.expect_value(t, after - seen, dispatches, loc = loc)
		testing.expect_value(t, h.env.requests - requests, dispatches, loc = loc)
		testing.expect_value(t, h.env.ctx.now - now, i64(dispatches), loc = loc)
		// The host counts only bodies that were both successful and settled.
		if !provider_failing(&h.provider) && pending == 0 {testing.expect_value(t, h.env.bytes - received, body_bytes - sent, loc = loc)}
		if pending == 0 {
			h.requests += u64(dispatches)
			h.bytes += u64(body_bytes - sent)
		}
		path := db_path(h.env.store_root)
		r, st := calls_open(h.calls, path, false)
		if !needed(st == .Ok, "the store does not open", h.calls.data, h.calls.report, loc) {return false}
		defer store_close(&r)
		key, keyed := test_key(t, loc)
		if !keyed {return false}
		u, read := calls_usage(h.calls, &r, key, loc)
		if !read {return false}
		testing.expect_value(t, u.requests, h.requests, loc = loc)
		testing.expect_value(t, u.bytes, h.bytes, loc = loc)
		testing.expect_value(t, u.refs, h.refs, loc = loc)
		testing.expect_value(t, u.pend_requests, u64(pending), loc = loc)
		return expect_unlocked(h.calls, path, loc)
	}

	// The clean host, then one refused prerequisite at a time: each setup
	// statement, and each open, read and lock of the first step.
	@(private)
	reused_host_stays_empty_with_a_provider :: proc(t: ^testing.T) {
		clean := Calls{report = report_to_test, data = t}
		provided_runs(t, &clean)
		testing.expect(t, clean.statements == 8 && clean.steps == 11 && clean.runs == 1, "another number of steps")
		Row :: struct {
			fault:                                       Fault,
			at, statements, steps, runs, reads, begins: int,
		}
		rows := [?]Row {
			{.Statement_Refused, 1, 1, 1, 0, 1, 1},
			{.Statement_Refused, 2, 2, 2, 0, 2, 2},
			{.Statement_Refused, 3, 3, 2, 1, 2, 2},
			{.Statement_Refused, 4, 4, 3, 1, 3, 3},
			{.Statement_Refused, 5, 5, 3, 1, 3, 3},
			{.Statement_Refused, 6, 6, 5, 1, 5, 5},
			{.Statement_Refused, 7, 7, 6, 1, 6, 6},
			{.Statement_Refused, 8, 8, 7, 1, 7, 7},
			// Opens 1 is the writer, 2 the read of the first step, 3 its lock.
			{.Open_Failed, 2, 0, 1, 0, 0, 0},
			{.Usage_Refused, 1, 0, 1, 0, 1, 0},
			{.Open_Failed, 3, 0, 1, 0, 1, 0},
			{.Begin_Refused, 1, 0, 1, 0, 1, 1},
		}
		for row in rows {
			reports := 0
			calls := Calls{report = count_report, data = &reports, fault = row.fault, at = row.at}
			provided_runs(t, &calls)
			testing.expectf(t, reports == 1 && calls.statements == row.statements && calls.steps == row.steps && calls.runs == row.runs && calls.reads == row.reads && calls.begins == row.begins,
				"%v at %d: %d reports, %d statements, %d steps, %d runs, %d reads, %d begins", row.fault, row.at, reports, calls.statements, calls.steps, calls.runs, calls.reads, calls.begins)
		}
	}

	// One reused host from its first run to the end of its collection. The clean
	// run goes on into the other host scenarios.
	@(private = "file")
	provided_runs :: proc(t: ^testing.T, calls: ^Calls) {
		root := make_root(t)
		defer drop_root(root)
		path := db_path(root)
		key, keyed := test_key(t)
		if !keyed {return}
		grants := host_grants()
		ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
		h := Host{env = {ctx = &ctx, token = "synthetic", store_root = root, step = 1}, calls = calls}
		provider_start(t, &h.provider)
		defer provider_stop(&h.provider)
		h.env.port = h.provider.port
		s, st := calls_open(calls, path, true)
		if !needed(st == .Ok, "the store does not open", calls.data, calls.report) {return}
		defer store_close(&s)
		if !needed(calls_create(calls, &s, key) == .Ok, "there is no new head", calls.data, calls.report) {return}
		// Creates the zero budget row.
		ctx.grants = nil
		if !step_run(t, &h, "resume", .Denied, 0) {return}
		ctx.grants = grants[:]

		// Budget refusal at the request ceiling.
		if !calls_statement(calls, &s, fmt.tprintf("UPDATE budgets SET requests=%d", MAX_REQUESTS)) {return}
		h.requests = MAX_REQUESTS
		if !step_run(t, &h, "resume", .Limit, 0) {return}
		if !calls_statement(calls, &s, "UPDATE budgets SET requests=0") {return}
		h.requests = 0

		// The reservation cannot commit, so nothing is sent.
		reader, held := hold_reader(calls, path)
		if !held {return}
		calls_run(t, calls, &h.env, "resume", "x", .Storage)
		if !release_reader(calls, &reader) {return}
		sent_now, _ := provider_totals(&h.provider)
		testing.expect_value(t, sent_now, 0)
		testing.expect_value(t, h.env.requests, 0)
		expect_usage(t, &s, key, 0, 0, 0, 0, 0)

		// The reference charge fails after the list reply was settled.
		if !calls_statement(calls, &s, "CREATE TRIGGER fail_refs BEFORE UPDATE OF refs ON budgets BEGIN SELECT RAISE(ABORT,'injected'); END") {return}
		if !step_run(t, &h, "resume", .Storage, 1) {return}
		if !calls_statement(calls, &s, "DROP TRIGGER fail_refs") {return}

		// Settlement fails and leaves the list reservation open. The next run then
		// fails in recovery and sends nothing.
		if !calls_statement(calls, &s, "CREATE TRIGGER fail_settle BEFORE UPDATE ON budgets WHEN OLD.pend_requests=1 AND NEW.pend_requests=0 BEGIN SELECT RAISE(ABORT,'injected'); END") {return}
		if !step_run(t, &h, "resume", .Storage, 1, pending = 1) {return}
		if !step_run(t, &h, "resume", .Storage, 0, pending = 1) {return}
		if !calls_statement(calls, &s, "DROP TRIGGER fail_settle") {return}

		// Recovery charges the whole list reservation once. Then the provider fails.
		h.requests += 1
		h.bytes += MAX_LIST_BODY
		provider_fail(&h.provider, "messages?")
		if !step_run(t, &h, "resume", .Http, 1) {return}
		provider_fail(&h.provider, "")

		// The page cannot be written. Its four reads and two references stay charged.
		if !calls_statement(calls, &s, "CREATE TRIGGER fail_page BEFORE INSERT ON rows BEGIN SELECT RAISE(ABORT,'injected'); END") {return}
		h.refs += 2
		if !step_run(t, &h, "resume", .Storage, 4) {return}
		expect_state(t, &s, key, 0, 0, 0, 0, "")
		if !calls_statement(calls, &s, "DROP TRIGGER fail_page") {return}

		// Cancellation after one committed page.
		h.env.stop_after = 1
		h.refs += 2
		if !step_run(t, &h, "resume", .Cancelled, 4) {return}
		h.env.stop_after = 0
		expect_state(t, &s, key, 1, 2, 1, 0, "p2")

		// A later read fails and the committed prefix stays.
		provider_fail(&h.provider, "/messages/mc?")
		h.refs += 2
		if !step_run(t, &h, "resume", .Http, 2) {return}
		provider_fail(&h.provider, "")
		expect_state(t, &s, key, 1, 2, 1, 0, "p2")

		h.refs += 2
		if !step_run(t, &h, "resume", .Ok, 2, `"pages":1,"messages":3,"complete":true`) {return}
		expect_state(t, &s, key, 2, 3, 1, 1, "")
		if !step_run(t, &h, "resume", .Ok, 0, `"pages":0,"messages":3,"complete":true`) {return}
		refuse_each_step(t, error_bodies_stay_inside_the_reservation)
		check_expiry_clock(t)
		check_unread_clock(t)
		refuse_each_step(t, nothing_leaves_after_the_deadline)
		check_commit_clock(t)
		no_page_is_committed_after_the_deadline(t)
		check_case_names(t)
		// The cases that call execute, which frees the temporary allocator, may
		// not reset the one that holds the names of this host.
		kept_root, rerr := strings.clone(root, context.allocator)
		defer delete(kept_root)
		kept_path, perr := strings.clone(path, context.allocator)
		defer delete(kept_path)
		if !testing.expect(t, rerr == nil && perr == nil) {return}
		resets := Resets{backing = context.temp_allocator}
		{
			context.temp_allocator = {resets_proc, &resets}
			nested_reads_stay_inside_the_collection_grants(t)
			lost_answers_keep_what_was_done(t)
		}
		testing.expect_value(t, resets.count, 0)
		testing.expect(t, root == kept_root && path == kept_path, "a name of the host changed")
		refuse_each_step(t, execute_leaves_caller_scratch)
		scratch_does_not_grow_with_pages(t)
		refuse_each_step(t, no_read_leaves_without_its_target, target_dispatch_counts)

		// Two pages in one run. Six reads cover both lists, three details and one part.
		seen, _ := provider_totals(&h.provider)
		host_run(t, &h.env, "collect", "y", .Ok, `"pages":2,"messages":3,"complete":true`)
		after, _ := provider_totals(&h.provider)
		testing.expect_value(t, after - seen, 6)
	}

	// Stands for the temporary allocator of a caller: counts the resets that it
	// is asked for and keeps them from happening.
	@(private = "file")
	Resets :: struct {
		backing: mem.Allocator,
		count:   int,
	}

	@(private = "file")
	resets_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		r := (^Resets)(data)
		if mode == .Free_All {
			r.count += 1
			return nil, nil
		}
		return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}

	// execute with scratch memory of its own, which it frees. The names of the
	// caller stay where they are.
	@(private = "file")
	execute_apart :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
		scratch: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch)
		defer mem.dynamic_arena_destroy(&scratch)
		context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
		return execute(env, req, out)
	}

	// execute called directly, with a reset counter and a marked allocation in the
	// temporary memory of the caller: after a success, a store that fails and a
	// cancellation the counter is zero, the mark is whole, and the output and the
	// collection are exact.
	@(private = "file")
	execute_leaves_caller_scratch :: proc(t: ^testing.T, calls: ^Calls) {
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		grants := host_grants()
		req, key, keyed := scenario(t, "collect", "x")
		if !keyed {return}
		MARK :: "kept in the scratch of the caller"
		Row :: struct {
			fail_page:             bool,
			stop_after:            int,
			want:                  Status,
			printed:               string,
			gen:                   u64,
			rows, atts, consumed:  int,
			cursor:                string,
		}
		rows := [?]Row {
			{want = .Ok, printed = `kept|{"ok":true,"data":{"pages":2,"messages":3,"complete":true}}`, gen = 2, rows = 3, atts = 1, consumed = 1},
			{fail_page = true, want = .Storage, printed = "kept|"},
			{stop_after = 1, want = .Cancelled, printed = "kept|", gen = 1, rows = 2, atts = 1, cursor = "p2"},
		}
		for row, i in rows {
			root := make_root(t)
			defer drop_root(root)
			s, sst := store_open(db_path(root), true)
			defer store_close(&s)
			if !calls_step(calls, sst == .Ok, "the store does not open") {return}
			if row.fail_page && !calls_step(calls, exec(&s, "CREATE TRIGGER fail_page BEFORE INSERT ON rows BEGIN SELECT RAISE(ABORT,'injected'); END"), "no trigger") {return}
			caller: mem.Dynamic_Arena
			mem.dynamic_arena_init(&caller)
			defer mem.dynamic_arena_destroy(&caller)
			resets := Resets{backing = mem.dynamic_arena_allocator(&caller)}
			ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
			env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, stop_after = row.stop_after}
			out := strings.builder_make(context.allocator)
			defer strings.builder_destroy(&out)
			if !calls_step(calls, strings.write_string(&out, "kept|") == len("kept|"), "there is no prefix") {return}
			mark: string
			st: Status
			{
				context.temp_allocator = {resets_proc, &resets}
				merr: mem.Allocator_Error
				mark, merr = strings.clone(MARK, context.temp_allocator)
				if !calls_step(calls, merr == nil, "there is no mark") {return}
				st = execute(&env, req, &out)
			}
			testing.expectf(t, st == row.want, "row %d: %v", i, st)
			testing.expectf(t, resets.count == 0, "row %d: %d resets of the caller scratch", i, resets.count)
			testing.expect_value(t, mark, MARK)
			testing.expect_value(t, strings.to_string(out), row.printed)
			expect_state(t, &s, key, row.gen, row.rows, row.atts, row.consumed, row.cursor)
		}
	}

	// The target of a read that names an id is refused: nothing is sent, charged
	// or printed. In a collection that is the attachment download, after the list
	// and the detail that stay charged. Every dispatch needs what was checked
	// before it, and the resume needs both observations of the refused run.
	@(private = "file")
	no_read_leaves_without_its_target :: proc(t: ^testing.T, calls: ^Calls) {
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		ops := [?]Operation{.Message_Get, .Thread_Get, .Attachment_Get}
		single: [len(ops)]Grant
		for op, i in ops {single[i] = Grant{account = "acct1", op = op, readonly = true, expires = HOST_EXPIRY}}
		root := make_root(t)
		defer drop_root(root)
		save, serr := strings.concatenate({root, "/saved.bin"}, context.temp_allocator)
		if !calls_step(calls, serr == nil && len(save) > 0, "there is no path to save to") {return}
		reads := [?][]string {
			{"message", "get", "--account", "acct1", "--id", "ma"},
			{"thread", "get", "--account", "acct1", "--id", "t1"},
			{"attachment", "get", "--account", "acct1", "--message", "ma", "--id", "a1"},
			{"attachment", "get", "--account", "acct1", "--message", "ma", "--id", "a1", "--save", save},
		}
		for args in reads {
			req, pst := parse(args)
			if !calls_step(calls, pst == .Ok, "the arguments do not parse") {return}
			ctx := Context{principal = "p1", grants = single[:], now = HOST_NOW}
			f := Flaky{backing = context.temp_allocator, fail_at = 1}
			env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, targets = flaky_allocator(&f)}
			out := strings.builder_make(context.allocator)
			defer strings.builder_destroy(&out)
			if !calls_step(calls, strings.write_string(&out, "kept|") == len("kept|"), "there is no prefix") {return}
			before, _ := provider_totals(&p)
			calls.runs += 1
			testing.expectf(t, execute(&env, req, &out) == .Storage, "%v", args)
			after, _ := provider_totals(&p)
			testing.expect_value(t, f.calls, 1)
			testing.expect_value(t, after, before)
			testing.expect_value(t, env.requests, 0)
			testing.expect_value(t, strings.to_string(out), "kept|")
		}
		if !confirmed_absent(save, calls.data, calls.report) {return}

		grants := host_grants()
		_, key, keyed := scenario(t, "collect", "x")
		if !keyed {return}
		ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
		f := Flaky{backing = context.temp_allocator, fail_at = 1}
		env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, targets = flaky_allocator(&f)}
		before, _ := provider_totals(&p)
		calls_run(t, calls, &env, "collect", "x", .Storage)
		after, _ := provider_totals(&p)
		testing.expect_value(t, f.calls, 1)
		testing.expect_value(t, after - before, 2)
		{
			s, sst := store_open(db_path(root), false)
			defer store_close(&s)
			if !calls_step(calls, sst == .Ok, "the store cannot be read") {return}
			if !calls_step(calls, expect_state(t, &s, key, 0, 0, 0, 0, ""), "the refused run left another head") {return}
			if !calls_step(calls, expect_usage(t, &s, key, 2, u64(len(PAGE_ONE) + len(DETAIL_A)), 2, 0, 0), "the refused run left other charges") {return}
		}
		env.targets = {}
		calls_run(t, calls, &env, "resume", "x", .Ok, `"pages":2,"messages":3,"complete":true`)
	}

	// The dispatches before step at was refused: the four reads each follow their
	// parse and their prefix, steps 2 to 9, the collection follows them and the
	// resume needs the reader and both observations, steps 10 to 12.
	@(private = "file")
	target_dispatch_counts :: proc(t: ^testing.T, calls: ^Calls, at: int) {
		runs: int
		switch {
		case at == 0:
			runs = 6
		case at == 1:
			runs = 0
		case at <= 9:
			runs = (at - 2) / 2
		case:
			runs = 5
		}
		testing.expectf(t, calls.runs == runs, "step %d refused: %d dispatches", at, calls.runs)
	}

	// Collections of one and of eight pages of the same size with distinct ids.
	// The scratch arenas hold no more at their peak for eight pages than for one,
	// less than a block apart, and nothing afterwards; the temporary memory of the
	// caller does not grow with the pages. A failure inside a page leaves the
	// committed pages, and a resume ends with the rows of an undisturbed run.
	@(private = "file")
	scratch_does_not_grow_with_pages :: proc(t: ^testing.T) {
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		grants := host_grants()
		check_wide_judge(t)
		Run :: struct {
			pages:  int, // of the script of q
			q:      string,
			fail:   string, // a detail that answers 500 on the first run
			peak:   i64,
			asked:  int, // bytes asked of the temporary memory of the caller
			digest: string,
		}
		runs := [?]Run{{pages = 1, q = "wide1"}, {pages = 8, q = "wide8"}, {pages = 8, q = "wide8", fail = "/messages/w3b?"}}
		defer for r in runs {delete(r.digest)}
		for &r in runs {
			root := make_root(t)
			defer drop_root(root)
			req, key, keyed := scenario(t, "collect", r.q)
			if !keyed {return}
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
			env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, scratch = mem.tracking_allocator(&track)}
			out := strings.builder_make(context.allocator)
			defer strings.builder_destroy(&out)
			provider_fail(&p, r.fail)
			caller := Asked{backing = context.temp_allocator}
			st: Status
			{
				context.temp_allocator = {asked_proc, &caller}
				st = run_collect(&env, req, &out)
			}
			testing.expect_value(t, st, Status.Http if r.fail != "" else Status.Ok)
			testing.expect_value(t, track.current_memory_allocated, 0)
			if r.fail != "" {
				testing.expect_value(t, strings.builder_len(out), 0)
				clean := Calls{report = report_to_test, data = t}
				if !interrupted_prefix(&clean, db_path(root), key) {return}
				provider_fail(&p, "")
				again, ast := parse({"resume", "--account", "acct1", "--q", r.q})
				if !testing.expect_value(t, ast, Status.Ok) {return}
				testing.expect_value(t, run_collect(&env, again, &out), Status.Ok)
				testing.expect_value(t, track.current_memory_allocated, 0)
			}
			testing.expect_value(t, len(track.bad_free_array), 0)
			r.peak, r.asked = track.peak_memory_allocated, caller.bytes
			s, sst := store_open(db_path(root), true)
			defer store_close(&s)
			if !testing.expect_value(t, sst, Status.Ok) {return}
			c, c_ok := loaded(t, &s, key)
			defer collection_destroy(&c)
			if !c_ok {return}
			if !testing.expectf(t, wide_holds(&c, r.pages, "", true), "%s: another collection than the script gives", r.q) {return}
			// Kept past the collection; released by the defer above.
			kept: bool
			r.digest, kept = kept_digest(&c, context.allocator, t, report_to_test)
			if !kept {return}
		}
		one, eight := runs[0], runs[1]
		testing.expectf(t, eight.peak < one.peak + i64(mem.DYNAMIC_ARENA_BLOCK_SIZE_DEFAULT), "peak scratch %d for one page, %d for eight", one.peak, eight.peak)
		testing.expect_value(t, eight.asked, one.asked)
		testing.expect_value(t, runs[2].digest, eight.digest)
	}

	// Whether c is what the first pages of a wide script give: page k holds the
	// messages wka, wkb and wkc of thread tk, one generation and, after the
	// first, one consumed cursor. Equal digests of two runs that ended early do
	// not show this.
	@(private = "file")
	wide_holds :: proc(c: ^Collection, pages: int, cursor: string, done: bool) -> bool {
		if c.gen != u64(pages) || c.done != done || c.cursor != cursor {return false}
		if len(c.rows) != 3 * pages || len(c.cursors) != pages - 1 || len(c.attachments) != 0 {return false}
		for row, i in c.rows {
			id_buf, thread_buf: [16]u8
			page := i / 3 + 1
			letters := [3]string{"a", "b", "c"}
			id := fmt.bprintf(id_buf[:], "w%d%s", page, letters[i % 3])
			thread := fmt.bprintf(thread_buf[:], "t%d", page)
			if row.id != id || row.thread != thread {return false}
		}
		return true
	}

	// The head that the run which failed in its third page left, read through a
	// handle of its own. The resume may only follow true.
	@(private = "file")
	interrupted_prefix :: proc(calls: ^Calls, path, key: string) -> bool {
		s, st := calls_open(calls, path, false)
		defer store_close(&s)
		if !needed(st == .Ok, "the store does not reopen", calls.data, calls.report) {return false}
		c, found, lst := calls_load(calls, &s, key)
		defer collection_destroy(&c)
		if !loaded_head(found, lst, calls.data, calls.report) {return false}
		return needed(wide_holds(&c, 2, "w3", false), "another prefix was left", calls.data, calls.report)
	}

	// pages of the wide script committed to c, the last one without missing of
	// its messages.
	@(private = "file")
	wide_stub :: proc(c: ^Collection, pages, missing: int, done: bool) -> bool {
		for page in 1 ..= pages {
			thread, tok := named(context.temp_allocator, "t%d", page)
			next, nok := named(context.temp_allocator, "w%d", page + 1)
			if !tok || !nok {return false}
			rows: [3]Item
			for letter, i in ([]string{"a", "b", "c"}) {
				id, ok := named(context.temp_allocator, "w%d%s", page, letter)
				if !ok {return false}
				rows[i] = Item{id, thread, "s"}
			}
			count := 3 - (missing if page == pages else 0)
			if commit_only(c, rows[:count], "" if done && page == pages else next, nil) != .Ok {return false}
		}
		return true
	}

	// The judge of a wide collection refuses an ending after three pages, one
	// missing row and, through interrupted_prefix, a reopen that fails.
	@(private = "file")
	check_wide_judge :: proc(t: ^testing.T) {
		for row in ([]struct {
			pages, missing: int,
			accepted:       bool,
		}{{8, 0, true}, {3, 0, false}, {8, 1, false}}) {
			c := collection_make(context.allocator)
			defer collection_destroy(&c)
			if !testing.expect(t, wide_stub(&c, row.pages, row.missing, true)) {return}
			testing.expect_value(t, wide_holds(&c, 8, "", true), row.accepted)
		}
		root := make_root(t)
		defer drop_root(root)
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = .Open_Failed, at = 1}
		testing.expect(t, !interrupted_prefix(&calls, db_path(root), "k"))
		testing.expect(t, reports == 1 && calls.loads == 0)
	}

	// Stands for the temporary memory of a caller: counts the bytes asked for.
	@(private = "file")
	Asked :: struct {
		backing: mem.Allocator,
		bytes:   int,
	}

	@(private = "file")
	asked_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		a := (^Asked)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed: a.bytes += size
		case .Resize, .Resize_Non_Zeroed: a.bytes += max(size - old_size, 0)
		}
		return a.backing.procedure(a.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}

	// The paths that a case needs under its root, and the answer that names one.
	@(private = "file")
	Names :: struct {
		db, saved, answer: string,
		csaved:            cstring,
	}

	@(private = "file")
	names_destroy :: proc(n: ^Names, allocator: mem.Allocator) {
		delete(n.db, allocator)
		delete(n.saved, allocator)
		delete(n.answer, allocator)
		delete(n.csaved, allocator)
		n^ = {}
	}

	// Nothing is formed from an empty root, and nothing stays when one name has
	// no memory.
	@(private = "file")
	case_names :: proc(root: string, allocator: mem.Allocator) -> (names: Names, ok: bool) {
		if len(root) == 0 {return}
		n: Names
		err: mem.Allocator_Error
		n.db, err = strings.concatenate({root, "/gmail.db"}, allocator)
		if err == nil {n.saved, err = strings.concatenate({root, "/saved"}, allocator)}
		if err == nil {n.csaved, err = strings.clone_to_cstring(n.saved, allocator)}
		if err == nil {n.answer, err = strings.concatenate({`{"ok":true,"data":{"messageId":"ma","id":"a1","size":3,"path":"`, n.saved, `"}}`}, allocator)}
		if err != nil {
			names_destroy(&n, allocator)
			return
		}
		return n, true
	}

	// Each of the four names refused in turn, and an empty root.
	@(private = "file")
	check_case_names :: proc(t: ^testing.T) {
		refused := 0
		for at in 0 ..< 8 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			refusal := Refused_At{backing = mem.tracking_allocator(&track), at = at}
			names, ok := case_names("/private/case", refused_at(&refusal))
			testing.expect_value(t, ok, !refusal.hit)
			if refusal.hit {
				refused += 1
				testing.expect_value(t, names, Names{})
			} else {
				testing.expect_value(t, names.db, "/private/case/gmail.db")
				testing.expect_value(t, names.saved, "/private/case/saved")
				names_destroy(&names, refused_at(&refusal))
			}
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			if !refusal.hit {break}
		}
		testing.expect_value(t, refused, 4)
		unused := Refused_At{backing = context.allocator}
		_, ok := case_names("", refused_at(&unused))
		testing.expect(t, !ok && unused.seen == 0)
	}

	// Without any one of its three grants, held twice or expired, a collection
	// and a resume send nothing and make no store. With them a collection reads
	// the profile to bind the mailbox and downloads the text part alone, and
	// neither read is allowed on its own.
	@(private = "file")
	nested_reads_stay_inside_the_collection_grants :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		names, named := case_names(root, context.allocator)
		if !testing.expect(t, named) {return}
		defer names_destroy(&names, context.allocator)
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		out := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out)
		ctx := Context{principal = "p1", now = HOST_NOW}
		env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, bind_mailbox = true}
		req: Request
		full: [3]Grant
		for command in ([]string{"collect", "resume"}) {
			parsed: bool
			req, parsed = reported_request({command, "--account", "acct1", "--q", "mixed"}, t, report_to_test)
			if !parsed {return}
			for op, i in ([]Operation{req.op, .Messages_List, .Message_Get}) {
				full[i] = Grant{account = "acct1", op = op, readonly = true, expires = HOST_EXPIRY, store_read = true, store_write = true}
			}
			for i in 0 ..< 3 {
				omitted := [2]Grant{full[(i + 1) % 3], full[(i + 2) % 3]}
				duplicate := [4]Grant{full[0], full[1], full[2], full[i]}
				stale := full
				stale[i].expires = HOST_NOW
				for grants in ([][]Grant{omitted[:], duplicate[:], stale[:]}) {
					ctx.grants = grants
					testing.expect_value(t, execute_apart(&env, req, &out), Status.Denied)
				}
			}
			ctx.grants = full[:]
			for args in ([][]string{
				{"profile", "--account", "acct1"},
				{"attachment", "get", "--account", "acct1", "--message", "md", "--id", "a1"},
			}) {
				st, sent := dispatched(args, &env, &out, execute_apart, t, report_to_test)
				if !sent {return}
				testing.expect_value(t, st, Status.Denied)
			}
		}
		refused, _ := provider_totals(&p)
		testing.expect_value(t, refused, 0)
		testing.expect_value(t, env.requests, 0)
		present, known := store_present(names.db)
		testing.expect(t, known && !present, "a refused collection made a store")
		testing.expect_value(t, strings.builder_len(out), 0)

		// Profile, list, detail and the text part. A download of the other part
		// would be a fifth request.
		parsed: bool
		req, parsed = reported_request({"collect", "--account", "acct1", "--q", "mixed"}, t, report_to_test)
		if !parsed {return}
		full[0].op = .Collect
		ctx.grants = full[:]
		testing.expect_value(t, execute_apart(&env, req, &out), Status.Ok)
		testing.expect_value(t, strings.to_string(out), `{"ok":true,"data":{"pages":1,"messages":1,"complete":true}}`)
		requests, _ := provider_totals(&p)
		testing.expect_value(t, requests, 4)
		testing.expect_value(t, env.requests, 4)
		s, st := store_open(names.db, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		testing.expect_value(t, store_bind_mailbox(&s, "acct1", "reader@example.test"), Status.Ok)
		testing.expect_value(t, store_bind_mailbox(&s, "acct1", "other@example.test"), Status.Denied)
	}

	// Each growth of an answer refused in turn, for a list, a saved file and a
	// collection: Storage, nothing printed, and what was done stays.
	@(private = "file")
	lost_answers_keep_what_was_done :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		names, named := case_names(root, context.allocator)
		if !testing.expect(t, named) {return}
		defer names_destroy(&names, context.allocator)
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		grants: [5]Grant
		for op, i in ([]Operation{.Collect, .Resume, .Messages_List, .Message_Get, .Attachment_Get}) {
			grants[i] = Grant{account = "acct1", op = op, readonly = true, expires = HOST_EXPIRY, store_read = true, store_write = true}
		}
		ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
		env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port}

		Row :: struct {
			first, again: []string,
			want:         string,
		}
		listed := `{"ok":true,"data":{"messages":[{"id":"ma","threadId":"t1"},{"id":"mb","threadId":"t1"}],"nextPageToken":"p2"}}`
		rows := []Row{
			{{"messages", "list", "--account", "acct1"}, {"messages", "list", "--account", "acct1"}, listed},
			{{"attachment", "get", "--account", "acct1", "--message", "ma", "--id", "a1", "--save", names.saved}, nil, names.answer},
			{{"collect", "--account", "acct1", "--q", "mixed"}, {"resume", "--account", "acct1", "--q", "mixed"}, `{"ok":true,"data":{"pages":0,"messages":1,"complete":true}}`},
		}
		for row, which in rows {
			done := false
			for at in 0 ..< 64 {
				refusal := Refused_At{backing = context.allocator, at = at}
				env.answer = refused_at(&refusal)
				args := row.first if at == 0 || row.again == nil else row.again
				req, pst := parse(args)
				testing.expect_value(t, pst, Status.Ok)
				out := strings.builder_make(context.allocator)
				defer strings.builder_destroy(&out)
				strings.write_string(&out, "kept|")
				sent, _ := provider_totals(&p)
				requests := env.requests
				st := execute_apart(&env, req, &out)
				printed := strings.to_string(out)
				// A list and a save read once each time. Only the first collection
				// reads: the list, one message and its text.
				cost := 1
				if which == 2 {cost = at == 0 ? 3 : 0}
				after, _ := provider_totals(&p)
				testing.expect_value(t, after - sent, cost)
				testing.expect_value(t, env.requests - requests, cost)
				if which == 1 {
					data, rerr := os.read_entire_file(names.saved, context.allocator)
					defer delete(data)
					testing.expect(t, rerr == nil && string(data) == "abc", "the saved file")
					testing.expect(t, posix.unlink(names.csaved) == .OK)
				}
				if refusal.hit {
					testing.expect_value(t, st, Status.Storage)
					testing.expect_value(t, env.reason, Reason.Answer_Lost)
					testing.expect_value(t, printed, "kept|")
					continue
				}
				testing.expect_value(t, st, Status.Ok)
				testing.expectf(t, at > 0, "row %d: no allocation was refused", which)
				testing.expect_value(t, strings.trim_prefix(printed, "kept|"), row.want)
				done = true
				break
			}
			testing.expectf(t, done, "row %d: the refusals never ended", which)
		}
		// The collection that lost its answer was committed once.
		_, key, keyed := scenario(t, "collect", "mixed")
		if !keyed {return}
		s, st := store_open(names.db, false)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		c, c_ok := loaded(t, &s, key)
		defer collection_destroy(&c)
		if !c_ok {return}
		testing.expect(t, c.gen == 1 && c.done)
	}

	// A refusal may carry no more bytes than the collection reserved, so what is
	// charged covers what was received.
	@(private = "file")
	error_bodies_stay_inside_the_reservation :: proc(t: ^testing.T, calls: ^Calls) {
		ALLOWANCE :: 260
		root := make_root(t)
		defer drop_root(root)
		path := db_path(root)
		key, keyed := test_key(t)
		if !keyed {return}
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		s, sst := store_open(path, true)
		defer store_close(&s)
		if !calls_step(calls, sst == .Ok, "the store does not open") {return}
		if !calls_step(calls, store_create(&s, key) == .Ok, "there is no new head") {return}
		l: Ledger
		if !calls_step(calls, ledger_begin(&l, &s, key, 0) == .Ok, "the ledger does not begin") {return}
		env := Env{token = "synthetic", store_root = root, port = p.port}
		cases := [?]struct {
			status, declared, written: int,
			want:                      Status,
			charged:                   u64,
		} {
			{401, 4096, 4096, .Auth, ALLOWANCE},
			{403, 200, 100, .Auth, ALLOWANCE},
			{500, 20, 20, .Http, 20},
		}
		for cs, i in cases {
			if !calls_step(calls, exec(&s, fmt.tprintf("UPDATE budgets SET requests=0,bytes=%d", MAX_RESPONSE_TOTAL - ALLOWANCE)), "no allowance") {return}
			provider_reply(&p, cs.status, cs.declared, cs.written)
			body, st := fetch(&env, PROFILE_TARGET, MAX_LIST_BODY, context.temp_allocator, ledger = &l)
			testing.expectf(t, st == cs.want && body == nil, "case %d: %v", i, st)
			testing.expect_value(t, env.limits.body, u64(ALLOWANCE))
			testing.expect_value(t, env.limits.error_body, u64(ALLOWANCE))
			requests, _ := provider_totals(&p)
			testing.expect_value(t, requests, i + 1)
			fresh, ost := store_open(path, false)
			defer store_close(&fresh)
			if !calls_step(calls, ost == .Ok, "the reader does not open") {return}
			expect_usage(t, &fresh, key, 1, u64(MAX_RESPONSE_TOTAL - ALLOWANCE) + cs.charged, 0, 0, 0)
		}
	}

	// The clock of one deadline test and what its procs need.
	@(private = "file")
	Expiry :: struct {
		reader:    ^Store, // lifetime: the test's, which outlives the Env
		successor: ^Store, // nil: nobody takes the collection over
		taken:     Ledger, // the successor's, borrowing successor
		begin:     Status,
		reserve:   Status,
		late:      bool,
		unread:    bool, // the budget row was not read, so nothing is known of it
		key:       string, // prepared by the test, which owns its memory
		calls:     ^Calls, // lifetime: the test's; reads and reports the budget row
		holder:    ^Ledger, // lifetime: the test's, the one fetch reserves on; nil: not watched
		open_at_refusal: bool, // holder had a reservation when the read was refused
	}

	@(private = "file")
	DEADLINE :: time.Second

	@(private = "file")
	late_after_dispatch :: proc(env: ^Env) -> time.Duration {
		return 2 * DEADLINE if env.requests > 0 else 0
	}

	@(private = "file")
	late_on_rejection :: proc(env: ^Env) -> time.Duration {
		return 2 * DEADLINE if (^Expiry)(env.user).late else 0
	}

	// Passes the deadline once a reservation is committed. A successor reserves
	// only after it took over. A row that is not read says nothing, so nothing may
	// be sent on it: that read is reported once, and it and every later call are
	// past the deadline without a takeover.
	@(private = "file")
	late_at_reservation :: proc(env: ^Env) -> time.Duration {
		x := (^Expiry)(env.user)
		if x.unread {return 2 * DEADLINE}
		u, ok := calls_usage(x.calls, x.reader, x.key)
		if !ok {
			x.unread = true
			x.open_at_refusal = x.holder != nil && x.holder.open
			return 2 * DEADLINE
		}
		if u.pend_requests == 0 {return 0}
		if x.successor != nil && !x.late {
			x.begin = ledger_begin(&x.taken, x.successor, x.key, 0)
			if x.begin == .Ok {_, x.reserve = ledger_reserve(&x.taken, 100)}
		}
		x.late = true
		return 2 * DEADLINE
	}

	// A takeover that fails reserves nothing, and an unread row stops the clock
	// for good. The clock is asked directly, so nothing is sent.
	@(private = "file")
	check_expiry_clock :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		path := db_path(root)
		key, keyed := test_key(t)
		if !keyed {return}
		s, sst := store_open(path, true)
		defer store_close(&s)
		other, ost := store_open(path, true)
		defer store_close(&other)
		if !testing.expect(t, sst == .Ok && ost == .Ok) {return}
		if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
		l: Ledger
		if !testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok) {return}
		_, rst := ledger_reserve(&l, 50)
		if !testing.expect_value(t, rst, Status.Ok) {return}

		reports := 0
		refused := Calls{report = count_report, data = &reports}
		missing := Expiry{reader = &s, successor = &other, key = "no-such-key", calls = &refused, begin = .Missing, reserve = .Missing}
		env := Env{user = &missing}
		testing.expect_value(t, late_at_reservation(&env), 2 * DEADLINE)
		testing.expect_value(t, late_at_reservation(&env), 2 * DEADLINE)
		testing.expect(t, missing.unread && !missing.late)
		testing.expect(t, reports == 1 && refused.reads == 1)
		testing.expect_value(t, missing.begin, Status.Missing)

		// The successor is inside a transaction, so its ledger cannot begin.
		if !testing.expect(t, exec(&other, "BEGIN")) {return}
		read := Calls{report = report_to_test, data = t}
		taken := Expiry{reader = &s, successor = &other, key = key, calls = &read, begin = .Missing, reserve = .Missing}
		env.user = &taken
		testing.expect_value(t, late_at_reservation(&env), 2 * DEADLINE)
		testing.expect_value(t, taken.begin, Status.Storage)
		testing.expect_value(t, taken.reserve, Status.Missing)
		testing.expect(t, exec(&other, "ROLLBACK"))
		expect_usage(t, &s, key, 0, 0, 0, 1, 50)
	}

	// Through a real read: a refused budget read, before the reservation and
	// after it commits, sends nothing, takes nothing over and leaves no
	// reservation and no charge.
	@(private = "file")
	check_unread_clock :: proc(t: ^testing.T) {
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		key, keyed := test_key(t)
		if !keyed {return}
		for at in 1 ..= 2 {
			root := make_root(t)
			defer drop_root(root)
			path := db_path(root)
			s, sst := store_open(path, true)
			defer store_close(&s)
			if !testing.expect_value(t, sst, Status.Ok) {return}
			if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
			reader, rst := store_open(path, false)
			defer store_close(&reader)
			other, ost := store_open(path, true)
			defer store_close(&other)
			if !testing.expect(t, rst == .Ok && ost == .Ok) {return}
			l: Ledger
			if !testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok) {return}
			initial, ist := usage_read(&reader, key)
			if !testing.expect_value(t, ist, Status.Ok) {return}
			reports := 0
			clock := Calls{report = count_report, data = &reports, fault = .Usage_Refused, at = at}
			x := Expiry{reader = &reader, successor = &other, key = key, calls = &clock, holder = &l, begin = .Missing, reserve = .Missing}
			env := Env{token = "synthetic", store_root = root, port = p.port, user = &x, clock = late_at_reservation}
			before, _ := provider_totals(&p)
			body, st := fetch(&env, PROFILE_TARGET, MAX_METADATA, context.temp_allocator, ledger = &l, deadline = DEADLINE)
			after, _ := provider_totals(&p)
			testing.expectf(t, st == .Timeout && body == nil, "read %d: %v", at, st)
			testing.expectf(t, reports == 1 && clock.reads == at, "read %d: %d reports, %d reads", at, reports, clock.reads)
			testing.expectf(t, x.unread && !x.late, "read %d: counted as a deadline observation", at)
			testing.expectf(t, x.open_at_refusal == (at == 2), "read %d: refused at another point", at)
			testing.expectf(t, x.begin == .Missing && x.reserve == .Missing && x.taken == Ledger{}, "read %d: taken over", at)
			testing.expectf(t, after == before && env.requests == 0, "read %d: a request left", at)
			testing.expectf(t, !l.open, "read %d: the reservation stays", at)
			fresh, fst := store_open(path, false)
			defer store_close(&fresh)
			if !testing.expect_value(t, fst, Status.Ok) {return}
			u, ust := usage_read(&fresh, key)
			testing.expect_value(t, ust, Status.Ok)
			testing.expect_value(t, u, Usage{epoch = initial.epoch})
		}
	}

	@(private = "file")
	expire_on_rejection :: proc(env: ^Env, rejected: bool) -> Status {
		if rejected {(^Expiry)(env.user).late = true}
		return .Ok
	}

	@(private = "file")
	keep_bearer :: proc(env: ^Env, rejected: bool) -> Status {
		return .Ok
	}

	// The deadline of a collection holds between its reads, after a renewal and
	// after a reservation commits.
	@(private = "file")
	nothing_leaves_after_the_deadline :: proc(t: ^testing.T, calls: ^Calls) {
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		key, keyed := test_key(t)
		if !keyed {return}
		grants := host_grants()

		// The profile answers after the deadline: no list follows.
		{
			root := make_root(t)
			defer drop_root(root)
			s, sst := store_open(db_path(root), true)
			defer store_close(&s)
			if !calls_step(calls, sst == .Ok, "the store does not open") {return}
			if !calls_step(calls, store_create(&s, key) == .Ok, "there is no new head") {return}
			ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
			env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, bind_mailbox = true, invocation = DEADLINE, clock = late_after_dispatch}
			host_run(t, &env, "resume", "x", .Timeout)
			requests, _ := provider_totals(&p)
			testing.expect_value(t, requests, 1)
			testing.expect_value(t, env.requests, 1)
			expect_usage(t, &s, key, 1, u64(len(PROFILE)), 0, 0, 0)
			expect_state(t, &s, key, 0, 0, 0, 0, "")
		}

		Row :: struct {
			name:       string,
			successor:  bool,
			rejection:  bool, // the renewal after a 401 takes too long
			in_time:    bool,
		}
		for row in ([]Row{{name = "renewal", rejection = true}, {name = "reservation"}, {name = "successor", successor = true}, {name = "in time", in_time = true}}) {
			root := make_root(t)
			defer drop_root(root)
			path := db_path(root)
			s, sst := store_open(path, true)
			defer store_close(&s)
			if !calls_step(calls, sst == .Ok, "the store does not open") {return}
			if !calls_step(calls, store_create(&s, key) == .Ok, "there is no new head") {return}
			reader, rst := store_open(path, false)
			defer store_close(&reader)
			if !calls_step(calls, rst == .Ok, "the reader does not open") {return}
			other, ost := store_open(path, true)
			defer store_close(&other)
			if !calls_step(calls, ost == .Ok, "the successor does not open") {return}
			l: Ledger
			if !calls_step(calls, ledger_begin(&l, &s, key, 0) == .Ok, "the ledger does not begin") {return}
			clock_calls := Calls{report = calls.report, data = calls.data}
			x := Expiry{reader = &reader, successor = &other if row.successor else nil, key = key, calls = &clock_calls, holder = &l, begin = .Missing, reserve = .Missing}
			env := Env{token = "synthetic", store_root = root, port = p.port, user = &x}
			status, sends := 401, 0
			want := Status.Timeout
			switch {
			case row.rejection:
				env.renew, env.clock, sends = expire_on_rejection, late_on_rejection, 1
			case row.in_time:
				env.renew, env.clock, sends, want = keep_bearer, late_on_rejection, 2, .Auth
			case:
				env.clock = late_at_reservation
				if row.successor {want = .Stale}
			}
			provider_reply(&p, status, 0, 0)
			before, _ := provider_totals(&p)
			_, st := fetch(&env, PROFILE_TARGET, MAX_METADATA, context.temp_allocator, ledger = &l, deadline = DEADLINE)
			// Already reported. The status of a stopped clock says nothing.
			if x.unread {return}
			testing.expectf(t, st == want, "%s: %v", row.name, st)
			after, _ := provider_totals(&p)
			testing.expectf(t, after - before == sends && env.requests == sends, "%s: %d sent", row.name, after - before)
			if row.successor {
				// The old holder was charged in full by the recovery, and its
				// release left the new reservation alone.
				testing.expect_value(t, x.begin, Status.Ok)
				testing.expect_value(t, x.reserve, Status.Ok)
				expect_usage(t, &s, key, 1, MAX_METADATA, 0, 1, 100)
			} else {
				expect_usage(t, &s, key, u64(sends), 0, 0, 0, 0)
			}
		}
	}

	// What kept the commit clock from telling contention from failure.
	@(private = "file")
	Probe_Fault :: enum u8 {
		None,
		Begin, // refused for another reason than a held database
		Rollback, // the probe could not give its lock back
		Holder, // the reader got no lock
	}

	@(private = "file")
	SQLITE_BUSY :: 5

	@(private = "file")
	Commit_Clock :: struct {
		probe:   ^Store, // lifetime: the test's, which outlives the Env; waits for no lock
		holder:  ^Store, // lifetime: the same; holds a read lock once late, nil: nobody
		missing: string, // lifetime: the test's temporary arena; once late, the store root, "": unchanged
		refuse_rollback: bool, // injected: the probe's ROLLBACK counts as refused
		late:    bool, // a writer's transaction was seen
		holding: bool, // holder has its read lock and has to release it
		broken:  Probe_Fault,
		held:    time.Tick,
	}

	// In time until a writer's transaction is open, which is where the page is
	// committed: no ledger transaction reads the clock. Only SQLITE_BUSY shows
	// that. A probe or holder that fails earns no late answer and ends probing.
	// With a holder, that one look still shows a little time left, so that
	// COMMIT has to wait.
	@(private = "file")
	late_in_commit :: proc(env: ^Env) -> time.Duration {
		x := (^Commit_Clock)(env.user)
		if x.late {return 2 * DEADLINE}
		if x.broken != .None {return 0}
		rc := sqlite3_exec(x.probe.db, "BEGIN IMMEDIATE", nil, nil, nil)
		if rc == SQLITE_OK {
			if !command(x.probe, "ROLLBACK") || x.refuse_rollback {x.broken = .Rollback}
			return 0
		}
		if rc != SQLITE_BUSY {
			x.broken = .Begin
			return 0
		}
		if x.holder != nil {
			if !command(x.holder, "BEGIN") {
				x.broken = .Holder
				return 0
			}
			if !command(x.holder, "SELECT count(*) FROM heads") {
				command(x.holder, "ROLLBACK")
				x.broken = .Holder
				return 0
			}
			x.holding = true
			x.held = time.tick_now()
		}
		x.late = true
		if x.holder == nil {return 2 * DEADLINE}
		// The run keeps its open handle. Only the reopen after COMMIT fails.
		if x.missing != "" {env.store_root = x.missing}
		return DEADLINE - 10 * time.Millisecond
	}

	// A probe error that is not contention, a refused ROLLBACK and a holder that
	// cannot lock get no late answer. Contention with a locked holder does.
	@(private = "file")
	check_commit_clock :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		path := db_path(root)
		writer, wst := store_open(path, true)
		defer store_close(&writer)
		probe, pst := store_open(path, true)
		defer store_close(&probe)
		holder, hst := store_open(path, true)
		defer store_close(&holder)
		if !testing.expect(t, wst == .Ok && pst == .Ok && hst == .Ok) {return}
		if !testing.expect(t, sqlite3_busy_timeout(probe.db, 0) == SQLITE_OK) {return}

		// A probe already inside a transaction: an error, and no contention.
		if !testing.expect(t, command(&probe, "BEGIN")) {return}
		x := Commit_Clock{probe = &probe, holder = &holder}
		env := Env{user = &x}
		testing.expect_value(t, late_in_commit(&env), time.Duration(0))
		testing.expect(t, x.broken == .Begin && !x.late && !x.holding)
		if !testing.expect(t, command(&probe, "ROLLBACK")) {return}

		x = Commit_Clock{probe = &probe, holder = &holder, refuse_rollback = true}
		testing.expect_value(t, late_in_commit(&env), time.Duration(0))
		testing.expect(t, x.broken == .Rollback && !x.late && !x.holding)

		if !testing.expect(t, command(&writer, "BEGIN IMMEDIATE")) {return}
		if !testing.expect(t, command(&holder, "BEGIN")) {return}
		x = Commit_Clock{probe = &probe, holder = &holder}
		testing.expect_value(t, late_in_commit(&env), time.Duration(0))
		testing.expect(t, x.broken == .Holder && !x.late && !x.holding)
		if !testing.expect(t, command(&holder, "ROLLBACK")) {return}

		x = Commit_Clock{probe = &probe, holder = &holder}
		testing.expect_value(t, late_in_commit(&env), DEADLINE - 10 * time.Millisecond)
		testing.expect(t, x.broken == .None && x.late && x.holding)
		testing.expect(t, command(&holder, "ROLLBACK"))
		testing.expect(t, command(&writer, "ROLLBACK"))
	}

	@(private = "file")
	Commit_Case :: enum u8 {
		Last_Reply, // the empty last list arrives late
		Transaction, // the deadline passes while the page is written
		Lock_Wait, // and while COMMIT waits for a reader
		Lost_Head, // as Lock_Wait, and the store cannot be opened again
	}

	// A page that is late is neither applied nor committed, its reads stay
	// charged and the next run in time completes it once.
	@(private = "file")
	no_page_is_committed_after_the_deadline :: proc(t: ^testing.T) {
		check_blocked_seed(t)
		grants := host_grants()
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		for late in Commit_Case {
			q := "emptylast" if late == .Last_Reply else "textfirst"
			_, key, keyed := scenario(t, "resume", q)
			if !keyed {return}
			reads, bytes, refs, rows := u64(1), u64(len(PAGE_EMPTY)), u64(0), 2
			if late != .Last_Reply {
				reads, bytes, refs, rows = 3, u64(len(PAGE_FINAL) + len(DETAIL_D) + len(ENVELOPE)), 1, 3
			}
			root := make_root(t)
			defer drop_root(root)
			path := db_path(root)
			clean := Calls{report = report_to_test, data = t}
			s, ready := seed_open(t, &clean, path, key)
			if !ready {return}
			defer store_close(&s)
			seed, seed_ok := loaded(t, &s, key)
			defer collection_destroy(&seed)
			if !seed_ok {return}
			probe, ost := store_open(path, true)
			if !testing.expect_value(t, ost, Status.Ok) {return}
			defer store_close(&probe)
			if !testing.expect(t, sqlite3_busy_timeout(probe.db, 0) == SQLITE_OK) {return}
			holder, hst := store_open(path, true)
			if !testing.expect_value(t, hst, Status.Ok) {return}
			defer store_close(&holder)

			ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
			waits := late == .Lock_Wait || late == .Lost_Head
			x := Commit_Clock{probe = &probe, holder = &holder if waits else nil}
			if late == .Lost_Head {x.missing = fmt.tprintf("%s/missing", root)}
			env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, invocation = DEADLINE, user = &x}
			env.clock = late_after_dispatch if late == .Last_Reply else late_in_commit
			before, _ := provider_totals(&p)
			// An unread head proves no late commit.
			host_run(t, &env, "resume", q, .Storage if late == .Lost_Head else .Timeout)
			env.store_root = root
			// A fixture that failed proves nothing about the deadline: no retry.
			if !testing.expectf(t, x.broken == .None, "%v: the commit clock failed: %v", late, x.broken) {return}
			after, _ := provider_totals(&p)
			testing.expectf(t, u64(after - before) == reads, "%v: %d sent", late, after - before)
			testing.expectf(t, x.late == (late != .Last_Reply), "%v: transaction seen %v", late, x.late)
			if waits {
				if !testing.expectf(t, x.holding, "%v: the reader held no lock", late) {return}
				// The wait for the reader ended with the deadline, not with the
				// longest wait for a lock.
				testing.expect(t, time.tick_since(x.held) < BUSY_WAIT * 3 / 4)
				if !testing.expect(t, exec(&holder, "ROLLBACK")) {return}
			}
			{
				fresh, fst := store_open(path, false)
				if !testing.expect_value(t, fst, Status.Ok) {return}
				defer store_close(&fresh)
				now, now_ok := loaded(t, &fresh, key)
				defer collection_destroy(&now)
				if !now_ok {return}
				testing.expectf(t, same_collection(&seed, &now) && !now.done, "%v moved the collection", late)
				expect_usage(t, &fresh, key, reads, bytes, refs, 0, 0)
			}
			env.clock = nil
			host_run(t, &env, "resume", q, .Ok, `"pages":1`)
			expect_usage(t, &s, key, 2 * reads, 2 * bytes, 2 * refs, 0, 0)
			expect_state(t, &s, key, 3, rows, 1 if late == .Last_Reply else 3, 2, "")
		}
	}

	@(private = "file")
	Staging_Step :: enum u8 {
		Cursor, // the copy of the live cursor
		Target, // the list request
		Lists, // the staged page
		Text, // the preview and the category
		Append, // the first growth of the staged attachments
	}

	@(private = "file")
	Seeding :: struct {
		tried, landed: int,
		status:        Status,
		uncertain:     bool,
		locked:        bool, // reader holds its lock and has to release it
	}

	// The two seed pages in order, ending at the first whose outcome is not a
	// known Ok. reader, when given, takes a shared lock before page number
	// blocked, so that only the COMMIT of that page is refused. Without that lock
	// the page is not offered.
	@(private = "file")
	seed_pages :: proc(t: ^testing.T, calls: ^Calls, s: ^Store, key: string, blocked := 0, reader: ^Store = nil) -> (r: Seeding) {
		first := [?]Attachment{att_of("A", "att1", "1")}
		for page in 1 ..= 2 {
			if page == blocked {
				r.locked = needed(calls_lock(calls, reader), "the reader holds no lock", calls.data, calls.report)
				if !r.locked {
					r.status = .Missing
					break
				}
			}
			r.tried += 1
			calls.commits += 1
			staged: bool
			if page == 1 {
				r.status, r.uncertain, staged = commit_staged(t, s, key, {item_of("A", "t1")}, "p2", first[:])
			} else {
				r.status, r.uncertain, staged = commit_staged(t, s, key, {item_of("B", "t1")}, CURSOR, nil)
			}
			// Never the Storage of a refused COMMIT: nothing was offered.
			if !staged {
				r.status = .Missing
				break
			}
			if !may_continue(r.status, r.uncertain, .Ok) {break}
			r.landed += 1
		}
		return
	}

	// A writer with two committed pages that end at the live cursor. On false
	// there is no handle to use or to close.
	@(private = "file")
	seed_open :: proc(t: ^testing.T, calls: ^Calls, path, key: string) -> (Store, bool) {
		s, st := calls_open(calls, path, true)
		if !needed(st == .Ok, "the store does not open", calls.data, calls.report) {return {}, false}
		ready := needed(calls_create(calls, &s, key) == .Ok, "there is no new head", calls.data, calls.report)
		if ready {
			r := seed_pages(t, calls, &s, key)
			testing.expect_value(t, r.status, Status.Ok)
			testing.expect(t, !r.uncertain, "the outcome of a seed commit is unknown")
			ready = r.landed == 2
		}
		if !ready {
			store_close(&s)
			return {}, false
		}
		return s, true
	}

	// A refused COMMIT of either seed page ends the seeding. A fresh handle
	// holds exactly the pages before it. A refused prerequisite, here and in
	// seed_open, is one report and nothing follows it.
	@(private = "file")
	check_blocked_seed :: proc(t: ^testing.T) {
		key, keyed := test_key(t)
		if !keyed {return}
		clean := Calls{report = report_to_test, data = t}
		blocked_seeds(t, &clean, key)
		testing.expect(t, clean.opens == 6 && clean.creates == 2 && clean.locks == 2 && clean.commits == 3, "another number of steps")
		Row :: struct {
			fault:                                Fault,
			at, opens, creates, locks, commits: int,
		}
		rows := [?]Row {
			{.Open_Failed, 1, 1, 0, 0, 0},
			{.Create_Refused, 1, 1, 1, 0, 0},
			{.Open_Failed, 2, 2, 1, 0, 0},
			{.Lock_Refused, 1, 2, 1, 1, 0},
			{.Lock_Refused, 2, 5, 2, 2, 2},
		}
		for row in rows {
			reports := 0
			calls := Calls{report = count_report, data = &reports, fault = row.fault, at = row.at}
			blocked_seeds(t, &calls, key)
			testing.expectf(t, reports == 1 && calls.opens == row.opens && calls.creates == row.creates && calls.locks == row.locks && calls.commits == row.commits,
				"%v at %d: %d reports, %d opens, %d creates, %d locks, %d pages", row.fault, row.at, reports, calls.opens, calls.creates, calls.locks, calls.commits)
		}
		for fault in ([]Fault{.Open_Failed, .Create_Refused}) {
			root := make_root(t)
			defer drop_root(root)
			reports := 0
			calls := Calls{report = count_report, data = &reports, fault = fault, at = 1}
			s, ready := seed_open(t, &calls, db_path(root), key)
			if ready {store_close(&s)}
			testing.expectf(t, !ready && reports == 1 && calls.commits == 0, "%v: %d reports, %d pages", fault, reports, calls.commits)
		}
	}

	@(private = "file")
	blocked_seeds :: proc(t: ^testing.T, calls: ^Calls, key: string) {
		for blocked in 1 ..= 2 {
			root := make_root(t)
			defer drop_root(root)
			path := db_path(root)
			writer, wst := calls_open(calls, path, true)
			if !needed(wst == .Ok, "the store does not open", calls.data, calls.report) {return}
			defer store_close(&writer)
			if !needed(calls_create(calls, &writer, key) == .Ok, "there is no new head", calls.data, calls.report) {return}
			reader, rst := calls_open(calls, path, false)
			if !needed(rst == .Ok, "the reader does not open", calls.data, calls.report) {return}
			defer store_close(&reader)

			r := seed_pages(t, calls, &writer, key, blocked, &reader)
			if !r.locked {
				// Only a refused lock or setup, which was reported, may end here.
				needed(r.status == .Missing, "the seeding ended before the blocked page", calls.data, calls.report)
				return
			}
			testing.expect_value(t, r.tried, blocked)
			testing.expect_value(t, r.landed, blocked - 1)
			testing.expect_value(t, r.status, Status.Storage)
			testing.expect(t, r.uncertain)
			if !needed(exec(&reader, "ROLLBACK"), "the read lock was not released", calls.data, calls.report) {return}
			store_close(&writer)

			fresh, fst := calls_open(calls, path, false)
			if !needed(fst == .Ok, "the store does not reopen", calls.data, calls.report) {return}
			defer store_close(&fresh)
			c, c_ok := loaded(t, &fresh, key)
			defer collection_destroy(&c)
			if !c_ok {return}
			testing.expect_value(t, c.gen, u64(blocked - 1))
			testing.expect_value(t, len(c.rows), blocked - 1)
			testing.expect_value(t, len(c.attachments), blocked - 1)
			testing.expect_value(t, c.cursor, "" if blocked == 1 else "p2")
			_, has_a := find_row(&c, "A")
			testing.expect_value(t, has_a, blocked == 2)
			_, has_b := find_row(&c, "B")
			testing.expect(t, !has_b)
		}
	}

	@(private = "file")
	Scratch_Site :: enum u8 {
		Normalize, // the full normalized text
		Classify, // and its lowercase copy
	}

	// Two pages with binding off. A resume whose first staging allocation after
	// the projected list is refused has still charged every reference of that
	// list, repeats included.
	@(private = "file")
	projected_list_is_charged_without_memory :: proc(t: ^testing.T, p: ^Provider) {
		grants := host_grants()
		_, key, keyed := scenario(t, "resume", "x")
		if !keyed {return}
		root := make_root(t)
		defer drop_root(root)
		ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
		env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, stop_after = 1}
		first := u64(len(PAGE_ONE) + len(DETAIL_A) + len(ENVELOPE) + len(DETAIL_B))
		before, _ := provider_totals(p)
		host_run(t, &env, "collect", "x", .Cancelled)
		env.stop_after = 0

		// The cursor copy, the list target and then the staged items.
		f := Flaky{backing = context.temp_allocator, fail_at = 3, once = true}
		env.staging = flaky_allocator(&f)
		host_run(t, &env, "resume", "x", .Storage)
		testing.expect_value(t, f.refused, 2 * size_of(Item))
		after, _ := provider_totals(p)
		testing.expect_value(t, after - before, 5)
		{
			s, sst := store_open(db_path(root), false)
			testing.expect_value(t, sst, Status.Ok)
			defer store_close(&s)
			expect_state(t, &s, key, 1, 2, 1, 0, "p2")
			expect_usage(t, &s, key, 5, first + u64(len(PAGE_TWO)), 4, 0, 0)
		}

		env.staging = {}
		host_run(t, &env, "resume", "x", .Ok, `"pages":1,"messages":3,"complete":true`)
		after, _ = provider_totals(p)
		testing.expect_value(t, after - before, 7)
		s, sst := store_open(db_path(root), false)
		testing.expect_value(t, sst, Status.Ok)
		defer store_close(&s)
		c, c_ok := loaded(t, &s, key)
		defer collection_destroy(&c)
		if !c_ok {return}
		testing.expect(t, c.done)
		testing.expect_value(t, c.gen, u64(2))
		testing.expect_value(t, len(c.rows), 3)
		testing.expect_value(t, len(c.attachments), 1)
		expect_usage(t, &s, key, 7, first + 2 * u64(len(PAGE_TWO)) + u64(len(DETAIL_C)), 6, 0, 0)
	}

	// Refuses one staging allocation of the final page at a time. The committed
	// prefix stays as it was, the reads stay charged and one more run collects.
	@(private)
	no_staged_item_is_lost_without_memory :: proc(t: ^testing.T) {
		grants := host_grants()
		p: Provider
		provider_start(t, &p)
		defer provider_stop(&p)
		projected_list_is_charged_without_memory(t, &p)
		cases := [?]struct {
			q, message, page, detail: string,
			sent:                     string, // the list request of the live cursor
			metadata_first:           bool,
		} {
			{"textfirst &%", "md", PAGE_FINAL, DETAIL_D, "GET /gmail/v1/users/me/messages?maxResults=25&pageToken=p%203%25%20the%20live%20cursor%20of%20page%20three&q=textfirst%20%26%25&fields=messages%28id%2CthreadId%29%2CnextPageToken", false},
			{"metafirst &%", "me", PAGE_SWAPPED, DETAIL_E, "GET /gmail/v1/users/me/messages?maxResults=25&pageToken=p%203%25%20the%20live%20cursor%20of%20page%20three&q=metafirst%20%26%25&fields=messages%28id%2CthreadId%29%2CnextPageToken", true},
		}
		for cs in cases {
			req, key, keyed := scenario(t, "resume", cs.q)
			if !keyed {return}
			clean_bytes := u64(len(cs.page) + len(cs.detail) + len(ENVELOPE))
			list, lst := list_target(req.first, CURSOR, cs.q, true, context.temp_allocator)
			testing.expect_value(t, lst, Status.Ok)
			want := ""
			hits: [Staging_Step]int
			// Far more than one page allocates. The first run is clean and gives
			// the expected result; the loop ends at the first later run that
			// never reaches its refused allocation.
			for n in 0 ..= 200 {
				testing.expect(t, n < 200)
				root := make_root(t)
				defer drop_root(root)
				clean := Calls{report = report_to_test, data = t}
				s, ready := seed_open(t, &clean, db_path(root), key)
				if !ready {return}
				defer store_close(&s)
				seed, seed_ok := loaded(t, &s, key)
				defer collection_destroy(&seed)
				if !seed_ok {return}

				ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
				f := Flaky{backing = context.temp_allocator, fail_at = n, once = true}
				env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, staging = flaky_allocator(&f)}
				out := strings.builder_make(context.allocator)
				defer strings.builder_destroy(&out)
				sent_before, _ := provider_totals(&p)
				st := run_collect(&env, req, &out)
				sent_after, _ := provider_totals(&p)
				reached := n > 0 && f.calls >= n
				if n == 0 {
					sync.lock(&p.lock)
					testing.expect_value(t, string(p.listed[:p.listed_n]), cs.sent)
					sync.unlock(&p.lock)
				}
				testing.expectf(t, st == (.Storage if reached else .Ok), "%s allocation %d: %v", cs.q, n, st)
				failed_requests, failed_bytes, failed_refs: u64
				if reached {
					testing.expect_value(t, strings.builder_len(out), 0)
					step: Staging_Step
					switch f.refused {
					case len(CURSOR):            step = .Cursor
					case len(list):              step = .Target
					case size_of(Item):          step = .Lists
					case 8 * size_of(Attachment): step = .Append
					case:                        step = .Text
					}
					hits[step] += 1
					// What was read before the refused allocation.
					switch {
					case step == .Cursor:
					case step == .Target:
						testing.expect_value(t, sent_after, sent_before)
					case step == .Lists:
						failed_requests, failed_bytes, failed_refs = 1, u64(len(cs.page)), 1
					case step == .Append && cs.metadata_first:
						failed_requests, failed_bytes, failed_refs = 2, u64(len(cs.page) + len(cs.detail)), 1
					case:
						failed_requests, failed_bytes, failed_refs = 3, clean_bytes, 1
					}
					now, now_ok := loaded(t, &s, key)
					defer collection_destroy(&now)
					if !now_ok {return}
					testing.expectf(t, same_collection(&seed, &now) && !now.done, "%s allocation %d moved the collection", cs.q, n)
					expect_usage(t, &s, key, failed_requests, failed_bytes, failed_refs, 0, 0)
					env.staging = {}
					testing.expect_value(t, run_collect(&env, req, &out), Status.Ok)
				}
				expect_usage(t, &s, key, failed_requests + 3, failed_bytes + clean_bytes, failed_refs + 1, 0, 0)
				expect_state(t, &s, key, 3, 3, 3, 2, "")
				c, c_ok := loaded(t, &s, key)
				defer collection_destroy(&c)
				if !c_ok {return}
				testing.expect(t, c.done)
				_, consumed := find_row(&c, cs.message)
				testing.expect(t, consumed && cursor_seen(&c, CURSOR))
				text, has_text := find_attachment(&c, cs.message, "a1")
				testing.expect(t, has_text && c.attachments[text].summary == "abc" && c.attachments[text].status == .Extracted)
				_, has_pdf := find_attachment(&c, cs.message, "a2")
				testing.expect(t, has_pdf)
				got, kept := kept_digest(&c, context.temp_allocator, t, report_to_test)
				if !kept {return}
				if n == 0 {want = got}
				testing.expect_value(t, got, want)
				if n > 0 && !reached {break}
			}
			for count, step in hits {
				testing.expectf(t, count > 0, "%s never refused %v", cs.q, step)
			}
			testing.expect_value(t, hits[.Cursor], 1)
			testing.expect_value(t, hits[.Target], 1)
			testing.expect_value(t, hits[.Lists], 1)
			testing.expect_value(t, hits[.Append], 1)

			// The two temporary copies of the text are not staged, so the sweep
			// above cannot reach them.
			for site in Scratch_Site {
				root := make_root(t)
				defer drop_root(root)
				clean := Calls{report = report_to_test, data = t}
				store, ready := seed_open(t, &clean, db_path(root), key)
				if !ready {return}
				defer store_close(&store)
				seed, seed_ok := loaded(t, &store, key)
				defer collection_destroy(&seed)
				if !seed_ok {return}

				track: mem.Tracking_Allocator
				mem.tracking_allocator_init(&track, context.allocator)
				defer mem.tracking_allocator_destroy(&track)
				ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
				f := Flaky{backing = context.temp_allocator, fail_at = 1, once = true}
				env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, scratch = mem.tracking_allocator(&track)}
				switch site {
				case .Normalize: env.full_scratch = flaky_allocator(&f)
				case .Classify:  env.lower_scratch = flaky_allocator(&f)
				}
				out := strings.builder_make(context.allocator)
				defer strings.builder_destroy(&out)
				testing.expectf(t, run_collect(&env, req, &out) == .Storage, "%s %v", cs.q, site)
				testing.expectf(t, f.refused > 0, "%s never refused %v", cs.q, site)
				testing.expect_value(t, strings.builder_len(out), 0)
				testing.expect_value(t, len(track.allocation_map), 0)
				testing.expect_value(t, len(track.bad_free_array), 0)
				{
					now, now_ok := loaded(t, &store, key)
					defer collection_destroy(&now)
					if !now_ok {return}
					testing.expectf(t, same_collection(&seed, &now) && !now.done, "%s %v moved the collection", cs.q, site)
				}
				expect_usage(t, &store, key, 3, clean_bytes, 1, 0, 0)

				env.full_scratch, env.lower_scratch = {}, {}
				testing.expect_value(t, run_collect(&env, req, &out), Status.Ok)
				testing.expect_value(t, len(track.allocation_map), 0)
				testing.expect_value(t, len(track.bad_free_array), 0)
				expect_usage(t, &store, key, 6, 2 * clean_bytes, 2, 0, 0)
				expect_state(t, &store, key, 3, 3, 3, 2, "")
				c, c_ok := loaded(t, &store, key)
				defer collection_destroy(&c)
				if !c_ok {return}
				testing.expect(t, c.done)
				text, has_text := find_attachment(&c, cs.message, "a1")
				testing.expect(t, has_text && c.attachments[text].summary == "abc" && c.attachments[text].category == "text_attachment")
				got, kept := kept_digest(&c, context.temp_allocator, t, report_to_test)
				if !kept {return}
				testing.expect_value(t, got, want)
			}
		}
	}
}
