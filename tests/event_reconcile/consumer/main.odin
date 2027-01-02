#+build darwin
package main

// An independent consumer of the public version 2 API of odin/eventstore. It
// imports only that package. The store root is the single argument and must be
// a fresh private directory made by the caller. The program binds two sources,
// receives, delivers and acknowledges across separate opens and checks the
// revision, sink and authority rules, queue and skip overlap, the refusal of
// the legacy calls and a refused reconciliation of a settled event. It exits 0
// and prints one line on success. Any failure prints the reason to stderr and
// exits 1. It reaches no private name.

import "core:fmt"
import "core:os"
import "core:sys/posix"
import es "../../../odin/eventstore"

fail :: proc(why: string) {
	fmt.eprintln("event reconcile consumer:", why)
	os.exit(1)
}

expect :: proc(ok: bool, why: string) {
	if !ok {fail(why)}
}

put_inbox :: proc(root, leaf, text: string) {
	path := fmt.ctprintf("%s/inbox/%s", root, leaf)
	fd := posix.open(path, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	expect(fd >= 0, "cannot write the inbox fixture")
	data := transmute([]u8)text
	written := posix.write(fd, raw_data(data), uint(len(data)))
	posix.close(fd)
	expect(int(written) == len(data), "short inbox write")
}

// Writes one envelope and receives it. The leaf name is unique per call.
receive :: proc(root, source, event: string, position: i64, leaf: string) -> (snap: es.Snapshot, err: es.Error) {
	text := fmt.tprintf("noko-event 1\ninstance local\nsource %s\nevent %s\ncursor %d\nlength 1\nx", source, event, position)
	put_inbox(root, leaf, text)
	return es.receive(root, es.Receive_Request{ident = es.Ident{instance = "local", source = source, event = event}, position = position, file = leaf})
}

main :: proc() {
	if len(os.args) != 2 {fail("one argument names the store root")}
	root := os.args[1]

	feed, feed_ok := es.parse_binding("feed=local-sink-1,queue")
	side, side_ok := es.parse_binding("side=local-sink-2,skip")
	expect(feed_ok && side_ok, "a valid binding was refused")
	_, bad_sink := es.parse_binding("feed=elsewhere,queue")
	_, bad_mode := es.parse_binding("feed=local-sink-1,drop")
	_, no_mode := es.parse_binding("feed=local-sink-1")
	expect(!bad_sink && !bad_mode && !no_mode, "a malformed binding was accepted")

	expect(es.store_init_bound(root, "local", nil) == .Invalid_Input, "an empty binding list was accepted")
	bindings := [?]es.Binding{feed, side}
	init_error := es.store_init_bound(root, "local", bindings[:])
	if init_error != .None {
		fmt.eprintln("event reconcile consumer: init error:", init_error)
	}
	expect(init_error == .None, "bound init failed")
	expect(es.store_init_bound(root, "local", bindings[:]) == .Unsafe_Store, "a second bound init was accepted")
	expect(es.store_init(root, "local") == .Unsafe_Store, "a plain init over a bound store was accepted")

	// Receive copies the binding into the event.
	first, first_err := receive(root, "feed", "e1", 1, "a.env")
	expect(first_err == .None && first.bound && first.sink == "local-sink-1", "the first receive is not bound to its sink")
	expect(first.revision > 0 && first.phase == .Pending && first.committed == 0 && !first.has_receipt, "the first receive is not pending")
	expect(len(first.token) == es.TOKEN_LEN, "token length")
	token := fmt.aprintf("%s", first.token)
	revision := first.revision
	es.snapshot_destroy(&first)

	_, unbound := receive(root, "nope", "e1", 1, "u.env")
	expect(unbound == .Unbound_Source, "an unbound source was accepted")

	id := es.Ident{instance = "local", source = "feed", event = "e1"}
	req := es.Bound_Request{auth = es.Authority_Request{ident = id, position = 1, token = token}, sink = "local-sink-1", revision = revision}

	// The legacy calls never serve a bound store.
	_, legacy_deliver := es.deliver(root, req.auth)
	expect(legacy_deliver == .Unsupported, "the legacy deliver served a bound store")
	_, legacy_ack := es.ack(root, req.auth)
	expect(legacy_ack == .Unsupported, "the legacy ack served a bound store")

	// Wrong sink, stale revision and wrong token each change nothing.
	wrong_sink := req
	wrong_sink.sink = "local-sink-2"
	_, wrong_sink_err := es.deliver_bound(root, wrong_sink)
	expect(wrong_sink_err == .Wrong_Sink, "a wrong sink was not refused")
	stale := req
	stale.revision = revision + 7
	_, stale_err := es.deliver_bound(root, stale)
	expect(stale_err == .Stale_Revision, "a stale revision was not refused")
	bad_token := req
	bad_token.token = fmt.aprintf("%032d", 0)
	_, token_err := es.deliver_bound(root, bad_token)
	expect(token_err == .Wrong_Token, "a wrong token delivered")
	_, early := es.ack_bound(root, req)
	expect(early == .Not_Pending, "an ack before delivery was accepted")

	issued, deliver_err := es.deliver_bound(root, req)
	expect(deliver_err == .None && issued.published && issued.phase == .Issued && issued.committed == 0, "delivery is not issued with the cursor unmoved")
	expect(issued.generation > 0 && issued.revision > revision && issued.outcome == .Published, "delivery left no attempt or revision")
	req.revision = issued.revision
	es.snapshot_destroy(&issued)

	// A reconciliation of a published event is inapplicable and changes nothing.
	_, not_uncertain := es.reconcile(root, es.Reconcile_Request{auth = req.auth, sink = req.sink, revision = req.revision, action = .Retry})
	expect(not_uncertain != .None, "a published event was reconciled")
	seen, seen_err := es.replay(root, id)
	expect(seen_err == .None && seen.revision == req.revision && seen.phase == .Issued, "a refused reconcile changed the event")
	es.snapshot_destroy(&seen)

	done, ack_err := es.ack_bound(root, req)
	expect(ack_err == .None && done.phase == .Confirmed && done.committed == 1 && done.has_receipt, "ack did not confirm")
	es.snapshot_destroy(&done)

	// Queue admits exactly one waiter at head plus one and refuses more overlap.
	head, head_err := receive(root, "feed", "e2", 2, "b.env")
	expect(head_err == .None && head.phase == .Pending && head.committed == 1 && !head.waiting, "the next head was refused")
	es.snapshot_destroy(&head)
	waiter, waiter_err := receive(root, "feed", "e3", 3, "c.env")
	expect(waiter_err == .None && waiter.waiting, "the queue admitted no waiter")
	es.snapshot_destroy(&waiter)
	_, overlap := receive(root, "feed", "e4", 4, "d.env")
	expect(overlap == .Overlap, "a second waiter was admitted")

	// The skip source is independent and keeps the R5 overlap refusal.
	other, other_err := receive(root, "side", "e1", 1, "e.env")
	expect(other_err == .None && other.sink == "local-sink-2" && other.committed == 0, "the independent source was refused")
	es.snapshot_destroy(&other)
	_, skip_overlap := receive(root, "side", "e2", 2, "f.env")
	expect(skip_overlap == .Overlap, "the skip source admitted overlap")

	// A store that was never initialized is refused, not created.
	_, missing := es.replay(fmt.aprintf("%s/absent", root), id)
	expect(missing == .Missing_Store || missing == .Unsafe_Store || missing == .Invalid_Input, "a missing store was not refused")

	fmt.println("event reconcile consumer ok")
}
