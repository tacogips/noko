#+test
#+build darwin
package gmail

// Collection runs on a reused host, with and without a loopback provider: the
// host ledger is empty after each one and the durable charges are exact. The
// tests in ledger_darwin_test.odin call these.

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"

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

// One collection run on a reused host. The host ledger must be empty after it.
@(private)
host_run :: proc(t: ^testing.T, env: ^Env, command, q: string, want: Status, output := "", loc := #caller_location) {
	req, pst := parse({command, "--account", "acct1", "--q", q})
	testing.expect_value(t, pst, Status.Ok, loc = loc)
	out := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&out)
	testing.expect_value(t, run_collect(env, req, &out), want, loc = loc)
	testing.expect_value(t, env.ledger, Ledger{}, loc = loc)
	got := strings.to_string(out)
	testing.expectf(t, strings.contains(got, output) && (len(output) > 0 || len(got) == 0), "output %q", got, loc = loc)
}

// A second connection that holds a read lock. A writer can run every statement
// and then fails at COMMIT after the busy timeout.
@(private = "file")
hold_reader :: proc(t: ^testing.T, path: string) -> Store {
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, exec(&s, "BEGIN; SELECT count(*) FROM heads"))
	return s
}

@(private = "file")
release_reader :: proc(t: ^testing.T, s: ^Store) {
	testing.expect(t, exec(s, "ROLLBACK"))
	store_close(s)
}

// Exits that need no provider. They hold in both build configurations.
@(private)
reused_host_stays_empty_without_a_provider :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key := test_key()
	grants := host_grants()
	ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
	env := Env{ctx = &ctx, store_root = root}
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)

	host_run(t, &env, "resume", "x", .Invalid)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	// The first budget row cannot commit.
	reader := hold_reader(t, path)
	host_run(t, &env, "resume", "x", .Storage)
	release_reader(t, &reader)
	_, absent := usage_read(&s, key)
	testing.expect_value(t, absent, Status.Storage)
	ctx.grants = nil
	host_run(t, &env, "resume", "x", .Denied)
	ctx.grants = grants[:]
	// No port means the first fetch fails after the ledger began.
	host_run(t, &env, "resume", "x", .Unimplemented)
	host_run(t, &env, "collect", "x", .Invalid)
	c := loaded(t, &s, key)
	defer collection_destroy(&c)
	testing.expect_value(t, publish(&s, key, &c, {"A"}, ""), Status.Ok)
	host_run(t, &env, "resume", "x", .Ok, `"pages":0,"messages":1,"complete":true`)
	testing.expect_value(t, env.requests, 0)
	testing.expect_value(t, env.bytes, 0)
	testing.expect_value(t, ctx.now, i64(HOST_NOW))
	expect_usage(t, &s, key, 0, 0, 0, 0, 0)
	expect_unlocked(t, path)
}

// Keeps the imports used when the provider is excluded.
@(private = "file")
_Socket :: net.TCP_Socket
@(private = "file")
_Worker :: thread.Thread
_ :: fmt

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
	ENVELOPE := `{"size":3,"data":"YWJj"}`
	@(private = "file")
	FAILURE := `{}`

	@(private = "file")
	Provider :: struct {
		listener:  net.TCP_Socket,
		port:      int,
		worker:    ^thread.Thread,
		fail_from: string, // a target holding this text answers 500
		requests:  int,
		bytes:     int,
	}

	// Answers one connection. False ends the provider.
	@(private = "file")
	provider_answer :: proc(p: ^Provider, client: net.TCP_Socket) -> bool {
		buf: [8192]u8
		n := 0
		for n < len(buf) && !strings.contains(string(buf[:n]), "\r\n\r\n") {
			got, rerr := net.recv_tcp(client, buf[n:])
			if rerr != nil || got <= 0 {break}
			n += got
		}
		head := string(buf[:n])
		if strings.has_prefix(head, "GET /quit ") {return false}
		line := head[:max(strings.index(head, " HTTP/"), 0)]
		status, body := 200, FAILURE
		switch {
		case len(p.fail_from) > 0 && strings.contains(line, p.fail_from):
			status = 500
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
		// Only the live cursor of the seeded collection gets the final page.
		case strings.contains(line, "q=textfirst") && strings.contains(line, "pageToken=p3"):
			body = PAGE_FINAL
		case strings.contains(line, "q=metafirst") && strings.contains(line, "pageToken=p3"):
			body = PAGE_SWAPPED
		case strings.contains(line, "q=textfirst") || strings.contains(line, "q=metafirst"):
			status = 500
		case strings.contains(line, "pageToken=p2"):
			body = PAGE_TWO
		case:
			body = PAGE_ONE
		}
		// Counted before the reply, so the client reads settled totals.
		p.requests += 1
		p.bytes += len(body)
		reply: [1024]u8
		text := fmt.bprintf(reply[:], "HTTP/1.1 %d X\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, len(body), body)
		net.send_tcp(client, transmute([]u8)text)
		return true
	}

	@(private = "file")
	provider_serve :: proc(p: ^Provider) {
		for {
			client, _, aerr := net.accept_tcp(p.listener)
			if aerr != nil {return}
			more := provider_answer(p, client)
			net.close(client)
			if !more {return}
		}
	}

	@(private = "file")
	provider_start :: proc(t: ^testing.T, p: ^Provider) {
		listener, lerr := net.listen_tcp({address = net.IP4_Loopback, port = 0})
		if lerr != nil {testing.fail_now(t, "cannot listen on loopback")}
		bound, berr := net.bound_endpoint(listener)
		if berr != nil {testing.fail_now(t, "cannot read the loopback port")}
		p.listener = listener
		p.port = bound.port
		// lifetime: p is the caller's, which joins the worker in provider_stop.
		p.worker = thread.create_and_start_with_poly_data(p, provider_serve)
		if p.worker == nil {testing.fail_now(t, "cannot start the provider")}
	}

	@(private = "file")
	provider_stop :: proc(t: ^testing.T, p: ^Provider) {
		client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = p.port})
		if derr != nil {testing.fail_now(t, "cannot stop the provider")}
		quit := "GET /quit HTTP/1.1\r\n\r\n"
		net.send_tcp(client, transmute([]u8)quit)
		thread.join(p.worker)
		thread.destroy(p.worker)
		net.close(client)
		net.close(p.listener)
	}

	// One reused host and the totals its durable row must hold.
	@(private = "file")
	Host :: struct {
		env:      Env,
		provider: Provider,
		requests: u64, // settled requests of collection x
		bytes:    u64,
		refs:     u64,
	}

	// Runs once and checks dispatches, the host counters, the clock, the durable
	// row of collection x as a fresh handle reads it, and that no lock remains.
	@(private = "file")
	step_run :: proc(t: ^testing.T, h: ^Host, command: string, want: Status, dispatches: int, output := "", pending := 0, loc := #caller_location) {
		seen, sent, requests, now := h.provider.requests, h.provider.bytes, h.env.requests, h.env.ctx.now
		received := h.env.bytes
		host_run(t, &h.env, command, "x", want, output, loc)
		testing.expect_value(t, h.provider.requests - seen, dispatches, loc = loc)
		testing.expect_value(t, h.env.requests - requests, dispatches, loc = loc)
		testing.expect_value(t, h.env.ctx.now - now, i64(dispatches), loc = loc)
		// The host counts only bodies that were both successful and settled.
		if len(h.provider.fail_from) == 0 && pending == 0 {testing.expect_value(t, h.env.bytes - received, h.provider.bytes - sent, loc = loc)}
		if pending == 0 {
			h.requests += u64(dispatches)
			h.bytes += u64(h.provider.bytes - sent)
		}
		path := db_path(h.env.store_root)
		r, st := store_open(path, false)
		testing.expect_value(t, st, Status.Ok, loc = loc)
		defer store_close(&r)
		u, ust := usage_read(&r, test_key())
		testing.expect_value(t, ust, Status.Ok, loc = loc)
		testing.expect_value(t, u.requests, h.requests, loc = loc)
		testing.expect_value(t, u.bytes, h.bytes, loc = loc)
		testing.expect_value(t, u.refs, h.refs, loc = loc)
		testing.expect_value(t, u.pend_requests, u64(pending), loc = loc)
		expect_unlocked(t, path)
	}

	@(private)
	reused_host_stays_empty_with_a_provider :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		path := db_path(root)
		key := test_key()
		grants := host_grants()
		ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
		h := Host{env = {ctx = &ctx, token = "synthetic", store_root = root, step = 1}}
		provider_start(t, &h.provider)
		defer provider_stop(t, &h.provider)
		h.env.port = h.provider.port
		s, st := store_open(path, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		// Creates the zero budget row.
		ctx.grants = nil
		step_run(t, &h, "resume", .Denied, 0)
		ctx.grants = grants[:]

		// Budget refusal at the request ceiling.
		testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET requests=%d", MAX_REQUESTS)))
		h.requests = MAX_REQUESTS
		step_run(t, &h, "resume", .Limit, 0)
		testing.expect(t, exec(&s, "UPDATE budgets SET requests=0"))
		h.requests = 0

		// The reservation cannot commit, so nothing is sent.
		reader := hold_reader(t, path)
		host_run(t, &h.env, "resume", "x", .Storage)
		release_reader(t, &reader)
		testing.expect_value(t, h.provider.requests, 0)
		testing.expect_value(t, h.env.requests, 0)
		expect_usage(t, &s, key, 0, 0, 0, 0, 0)

		// The reference charge fails after the list reply was settled.
		testing.expect(t, exec(&s, "CREATE TRIGGER fail_refs BEFORE UPDATE OF refs ON budgets BEGIN SELECT RAISE(ABORT,'injected'); END"))
		step_run(t, &h, "resume", .Storage, 1)
		testing.expect(t, exec(&s, "DROP TRIGGER fail_refs"))

		// Settlement fails and leaves the list reservation open. The next run then
		// fails in recovery and sends nothing.
		testing.expect(t, exec(&s, "CREATE TRIGGER fail_settle BEFORE UPDATE ON budgets WHEN OLD.pend_requests=1 AND NEW.pend_requests=0 BEGIN SELECT RAISE(ABORT,'injected'); END"))
		step_run(t, &h, "resume", .Storage, 1, pending = 1)
		step_run(t, &h, "resume", .Storage, 0, pending = 1)
		testing.expect(t, exec(&s, "DROP TRIGGER fail_settle"))

		// Recovery charges the whole list reservation once. Then the provider fails.
		h.requests += 1
		h.bytes += MAX_LIST_BODY
		h.provider.fail_from = "messages?"
		step_run(t, &h, "resume", .Http, 1)
		h.provider.fail_from = ""

		// The page cannot be written. Its four reads and two references stay charged.
		testing.expect(t, exec(&s, "CREATE TRIGGER fail_page BEFORE INSERT ON rows BEGIN SELECT RAISE(ABORT,'injected'); END"))
		h.refs += 2
		step_run(t, &h, "resume", .Storage, 4)
		expect_state(t, &s, key, 0, 0, 0, 0, "")
		testing.expect(t, exec(&s, "DROP TRIGGER fail_page"))

		// Cancellation after one committed page.
		h.env.stop_after = 1
		h.refs += 2
		step_run(t, &h, "resume", .Cancelled, 4)
		h.env.stop_after = 0
		expect_state(t, &s, key, 1, 2, 1, 0, "p2")

		// A later read fails and the committed prefix stays.
		h.provider.fail_from = "/messages/mc?"
		h.refs += 2
		step_run(t, &h, "resume", .Http, 2)
		h.provider.fail_from = ""
		expect_state(t, &s, key, 1, 2, 1, 0, "p2")

		h.refs += 2
		step_run(t, &h, "resume", .Ok, 2, `"pages":1,"messages":3,"complete":true`)
		expect_state(t, &s, key, 2, 3, 1, 1, "")
		step_run(t, &h, "resume", .Ok, 0, `"pages":0,"messages":3,"complete":true`)

		// Two pages in one run. Six reads cover both lists, three details and one part.
		seen := h.provider.requests
		host_run(t, &h.env, "collect", "y", .Ok, `"pages":2,"messages":3,"complete":true`)
		testing.expect_value(t, h.provider.requests - seen, 6)
	}

	@(private = "file")
	Staging_Step :: enum u8 {
		Cursor, // the copy of the live cursor
		Lists, // the staged page
		Text, // the preview and the category
		Append, // the first growth of the staged attachments
	}

	// Two committed pages that end at the live cursor p3.
	@(private = "file")
	seed_two_pages :: proc(t: ^testing.T, s: ^Store, key: string) {
		testing.expect_value(t, store_create(s, key), Status.Ok)
		first := [?]Attachment{att_of("A", "att1", "1")}
		wrote, _ := stage_commit(t, s, key, {item_of("A", "t1")}, "p2", first[:])
		testing.expect_value(t, wrote, Status.Ok)
		wrote, _ = stage_commit(t, s, key, {item_of("B", "t1")}, "p3", nil)
		testing.expect_value(t, wrote, Status.Ok)
	}

	// Refuses one staging allocation of the final page at a time. The committed
	// prefix stays as it was, the reads stay charged and one more run collects.
	@(private)
	no_staged_item_is_lost_without_memory :: proc(t: ^testing.T) {
		grants := host_grants()
		p: Provider
		provider_start(t, &p)
		defer provider_stop(t, &p)
		cases := [?]struct {
			q, message, page, detail: string,
			metadata_first:           bool,
		} {
			{"textfirst", "md", PAGE_FINAL, DETAIL_D, false},
			{"metafirst", "me", PAGE_SWAPPED, DETAIL_E, true},
		}
		for cs in cases {
			req, pst := parse({"resume", "--account", "acct1", "--q", cs.q})
			testing.expect_value(t, pst, Status.Ok)
			key := collection_key("p1", req, context.temp_allocator)
			clean_bytes := u64(len(cs.page) + len(cs.detail) + len(ENVELOPE))
			want := ""
			hits: [Staging_Step]int
			// Far more than one page allocates. The first run is clean and gives
			// the expected result; the loop ends at the first later run that
			// never reaches its refused allocation.
			for n in 0 ..= 200 {
				testing.expect(t, n < 200)
				root := make_root(t)
				defer drop_root(root)
				s, sst := store_open(db_path(root), true)
				testing.expect_value(t, sst, Status.Ok)
				defer store_close(&s)
				seed_two_pages(t, &s, key)
				seed := loaded(t, &s, key)
				defer collection_destroy(&seed)

				ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
				f := Flaky{backing = context.temp_allocator, fail_at = n, once = true}
				env := Env{ctx = &ctx, token = "synthetic", store_root = root, port = p.port, staging = flaky_allocator(&f)}
				out := strings.builder_make(context.allocator)
				defer strings.builder_destroy(&out)
				st := run_collect(&env, req, &out)
				reached := n > 0 && f.calls >= n
				testing.expectf(t, st == (.Storage if reached else .Ok), "%s allocation %d: %v", cs.q, n, st)
				failed_requests, failed_bytes, failed_refs: u64
				if reached {
					testing.expect_value(t, strings.builder_len(out), 0)
					step: Staging_Step
					switch f.refused {
					case len("p3"):              step = .Cursor
					case size_of(Item):          step = .Lists
					case 8 * size_of(Attachment): step = .Append
					case:                        step = .Text
					}
					hits[step] += 1
					// What was read before the refused allocation.
					switch {
					case step == .Cursor:
					case step == .Lists:
						failed_requests, failed_bytes, failed_refs = 1, u64(len(cs.page)), 1
					case step == .Append && cs.metadata_first:
						failed_requests, failed_bytes, failed_refs = 2, u64(len(cs.page) + len(cs.detail)), 1
					case:
						failed_requests, failed_bytes, failed_refs = 3, clean_bytes, 1
					}
					now := loaded(t, &s, key)
					defer collection_destroy(&now)
					testing.expectf(t, same_collection(&seed, &now) && !now.done, "%s allocation %d moved the collection", cs.q, n)
					expect_usage(t, &s, key, failed_requests, failed_bytes, failed_refs, 0, 0)
					env.staging = {}
					testing.expect_value(t, run_collect(&env, req, &out), Status.Ok)
				}
				expect_usage(t, &s, key, failed_requests + 3, failed_bytes + clean_bytes, failed_refs + 1, 0, 0)
				expect_state(t, &s, key, 3, 3, 3, 2, "")
				c := loaded(t, &s, key)
				defer collection_destroy(&c)
				testing.expect(t, c.done)
				_, consumed := find_row(&c, cs.message)
				testing.expect(t, consumed && cursor_seen(&c, "p3"))
				text, has_text := find_attachment(&c, cs.message, "a1")
				testing.expect(t, has_text && c.attachments[text].summary == "abc" && c.attachments[text].status == .Extracted)
				_, has_pdf := find_attachment(&c, cs.message, "a2")
				testing.expect(t, has_pdf)
				got := strings.clone(digest(&c, context.temp_allocator), context.temp_allocator)
				if n == 0 {want = got}
				testing.expect_value(t, got, want)
				if n > 0 && !reached {break}
			}
			for count, step in hits {
				testing.expectf(t, count > 0, "%s never refused %v", cs.q, step)
			}
			testing.expect_value(t, hits[.Cursor], 1)
			testing.expect_value(t, hits[.Lists], 1)
			testing.expect_value(t, hits[.Append], 1)
		}
	}
}
