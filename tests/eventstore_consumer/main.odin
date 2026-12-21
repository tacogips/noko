#+build darwin
package main

// An independent consumer of the public odin/eventstore API. It imports only
// that package. The store root is the single argument and must be a fresh
// private directory made by the caller. The program receives, replays,
// delivers and acknowledges across separate opens, then checks retries,
// refusals and the confirmed cursor. It exits 0 and prints one line on
// success. Any failure prints the reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import "core:sys/posix"
import es "../../odin/eventstore"

fail :: proc(why: string) {
	fmt.eprintln("eventstore consumer:", why)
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

main :: proc() {
	if len(os.args) != 2 {fail("one argument names the store root")}
	root := os.args[1]

	init_error := es.store_init(root, "local")
	if init_error != .None {
		fmt.eprintln("eventstore consumer: init error:", init_error)
	}
	expect(init_error == .None, "init failed")
	expect(es.store_init(root, "local") == .Unsafe_Store, "a second init was accepted")
	expect(es.store_init(root, "other") == .Unsafe_Store, "a second instance was bound")
	_, wrong_instance_error := es.replay(root, es.Ident{instance = "other", source = "feed", event = "e1"})
	expect(wrong_instance_error == .Wrong_Instance, "a foreign instance was not refused")

	id := es.Ident{instance = "local", source = "feed", event = "e1"}
	put_inbox(root, "a.env", "noko-event 1\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 3\nabc")

	snap, err := es.receive(root, es.Receive_Request{ident = id, position = 1, file = "a.env"})
	expect(err == .None, "receive failed")
	expect(!snap.duplicate && snap.phase == .Pending && snap.committed == 0, "first receive is not pending at cursor 0")
	expect(len(snap.token) == es.TOKEN_LEN, "token length")
	token := fmt.aprintf("%s", snap.token)
	es.snapshot_destroy(&snap)

	again, again_err := es.receive(root, es.Receive_Request{ident = id, position = 1, file = "a.env"})
	expect(again_err == .None && again.duplicate, "an exact retry is not a duplicate")
	es.snapshot_destroy(&again)

	seen, seen_err := es.replay(root, id)
	expect(seen_err == .None && string(seen.payload) == "abc", "replay lost the payload")
	es.snapshot_destroy(&seen)

	// A different payload for a known identity is a conflict.
	put_inbox(root, "b.env", "noko-event 1\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 3\nxyz")
	_, conflict := es.receive(root, es.Receive_Request{ident = id, position = 1, file = "b.env"})
	expect(conflict == .Conflict, "an altered payload was not a conflict")

	// Another event at a held position is a conflict. The next position while e1
	// is unsettled overlaps. A gap needs a source with nothing unsettled.
	other := es.Ident{instance = "local", source = "feed", event = "e2"}
	put_inbox(root, "c.env", "noko-event 1\ninstance local\nsource feed\nevent e2\ncursor 1\nlength 1\nx")
	_, held := es.receive(root, es.Receive_Request{ident = other, position = 1, file = "c.env"})
	expect(held == .Conflict, "a held position was not a conflict")
	put_inbox(root, "f.env", "noko-event 1\ninstance local\nsource feed\nevent e2\ncursor 2\nlength 1\nx")
	_, overlap := es.receive(root, es.Receive_Request{ident = other, position = 2, file = "f.env"})
	expect(overlap == .Overlap, "overlap was not refused")
	far := es.Ident{instance = "local", source = "feed2", event = "e3"}
	put_inbox(root, "d.env", "noko-event 1\ninstance local\nsource feed2\nevent e3\ncursor 3\nlength 1\nx")
	_, gap := es.receive(root, es.Receive_Request{ident = far, position = 3, file = "d.env"})
	expect(gap == .Gap, "a gap was not refused")

	// The wrong token neither delivers nor acknowledges.
	bad := fmt.aprintf("%032d", 0)
	_, bad_deliver := es.deliver(root, es.Authority_Request{ident = id, position = 1, token = bad})
	expect(bad_deliver == .Wrong_Token, "wrong token delivered")
	_, early := es.ack(root, es.Authority_Request{ident = id, position = 1, token = token})
	expect(early == .Not_Pending, "an ack before delivery was accepted")

	issued, deliver_err := es.deliver(root, es.Authority_Request{ident = id, position = 1, token = token})
	expect(deliver_err == .None && issued.published && issued.phase == .Issued && issued.committed == 0, "delivery is not issued with the cursor unmoved")
	es.snapshot_destroy(&issued)

	done, ack_err := es.ack(root, es.Authority_Request{ident = id, position = 1, token = token})
	expect(ack_err == .None && done.phase == .Confirmed && done.committed == 1 && done.has_receipt, "ack did not confirm")
	receipt := done.receipt
	es.snapshot_destroy(&done)

	// A repeated ack is idempotent and keeps the same receipt.
	twice, twice_err := es.ack(root, es.Authority_Request{ident = id, position = 1, token = token})
	expect(twice_err == .None && twice.has_receipt && twice.receipt == receipt && twice.committed == 1, "ack is not idempotent")
	es.snapshot_destroy(&twice)

	// The next position is now accepted.
	put_inbox(root, "e.env", "noko-event 1\ninstance local\nsource feed\nevent e2\ncursor 2\nlength 1\nx")
	next, next_err := es.receive(root, es.Receive_Request{ident = other, position = 2, file = "e.env"})
	expect(next_err == .None && next.phase == .Pending && next.committed == 1, "the next position was refused")
	es.snapshot_destroy(&next)

	// A store that was never initialized is missing, not created.
	_, missing := es.replay(fmt.aprintf("%s/absent", root), id)
	expect(missing == .Missing_Store || missing == .Unsafe_Store || missing == .Invalid_Input, "a missing store was not refused")

	fmt.println("eventstore consumer ok")
}
