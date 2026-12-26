#+test
package storagecli

// Wire frames are owned at their exact size. The storage package imports no memory
// library, so the size-checking allocator lives here.

import "base:runtime"
import "core:testing"
import storage "../storage"

// Records every allocation, so a release with another size or of an unknown pointer
// is counted. Refuses every request after the first `limit`, and every request of
// exactly refuse_size bytes at refuse_align.
Sized :: struct {
	inner:        runtime.Allocator,
	ptrs:         [16]rawptr,
	sizes:        [16]int,
	live:         int,
	wrong:        int,
	seen:         int,
	limit:        int,
	refused:      int,
	refuse_size:  int,
	refuse_align: int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Sized)(data) // lifetime: the test's, which outlives every use of the allocator
	at := -1
	for i in 0 ..< s.live {
		if old_memory != nil && s.ptrs[i] == old_memory {at = i}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.seen += 1
		if s.seen > s.limit || (size == s.refuse_size && alignment == s.refuse_align) {
			s.refused += 1
			return nil, .Out_Of_Memory
		}
	}
	got, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {
		return got, err
	}
	#partial switch mode {
	case .Free:
		if old_memory == nil {
			break
		}
		if at < 0 {
			s.wrong += 1
			break
		}
		if s.sizes[at] != old_size {
			s.wrong += 1
		}
		s.live -= 1
		s.ptrs[at], s.sizes[at] = s.ptrs[s.live], s.sizes[s.live]
	case .Alloc, .Alloc_Non_Zeroed:
		if len(got) == 0 {
			break
		}
		if s.live == len(s.ptrs) {
			s.wrong += 1
			break
		}
		s.ptrs[s.live], s.sizes[s.live] = raw_data(got), size
		s.live += 1
	case .Resize, .Resize_Non_Zeroed:
		if at < 0 || s.sizes[at] != old_size {
			s.wrong += 1
			break
		}
		s.ptrs[at], s.sizes[at] = raw_data(got), size
	}
	return got, err
}

sized_allocator :: proc(s: ^Sized) -> runtime.Allocator {
	return {procedure = sized_proc, data = s}
}

sized_over :: proc(limit: int) -> Sized {
	return Sized{inner = context.allocator, limit = limit}
}

// One encoder against its length, worked out from the field list of the wire format:
// one allocation of that size, released with that size, and nothing when refused.
@(private = "file")
exact_frame :: proc(t: ^testing.T, value: $T, encode: proc(value: T, allocator: runtime.Allocator) -> []u8, size: int, what: string) {
	s := sized_over(max(int))
	a := sized_allocator(&s)
	frame := encode(value, a)
	testing.expectf(t, len(frame) == size, "%s: %d bytes, not %d", what, len(frame), size)
	testing.expectf(t, s.seen == 1 && s.live == 1 && s.sizes[0] == size, "%s: %d requests, %d held", what, s.seen, s.sizes[0])
	delete(frame, a)
	testing.expectf(t, s.live == 0 && s.wrong == 0, "%s: release", what)
	refusing := sized_over(0)
	testing.expectf(t, encode(value, sized_allocator(&refusing)) == nil, "%s: published without memory", what)
	testing.expectf(t, refusing.live == 0 && refusing.wrong == 0 && refusing.refused == 1, "%s: refused", what)
}

frames_are_owned_at_their_exact_size :: proc(t: ^testing.T) {
	grant :: proc(v: storage.Grant_Frame, a: runtime.Allocator) -> []u8 {return storage.encode_grant(v, a)}
	request :: proc(v: storage.Request_Frame, a: runtime.Allocator) -> []u8 {return storage.encode_request(v, a)}
	start :: proc(v: storage.Start_Frame, a: runtime.Allocator) -> []u8 {return storage.encode_start(v, a)}
	reply :: proc(v: storage.Reply, a: runtime.Allocator) -> []u8 {return storage.encode_reply(v, a)}

	// Header 4, version and kind 2, then the fields.
	exact_frame(t, storage.Start_Frame{attempt = 9, go = true}, start, 15, "start")
	exact_frame(t, ct_grant(), grant, 62, "grant")
	body := make([]u8, storage.MAX_CONTENT + 1)
	defer delete(body)
	for &b, i in body {
		b = u8(i * 7)
	}
	get := storage.Request_Frame{attempt = 1, req = storage.Request{bucket = "b", name = "a/x", verb = .Get, owner = 7, generation = 3}}
	exact_frame(t, get, request, 53, "request without a body")
	put := get
	put.req.verb = .Put
	for n in ([?]int{5, storage.MAX_CONTENT}) {
		put.req.length, put.payload = n, body[:n]
		exact_frame(t, put, request, 53 + n, "put request")
	}
	answer := storage.Reply{attempt = 1, generation = 3, verb = .Get, target = "a/x", status = .Ok}
	exact_frame(t, answer, reply, 33, "empty get reply")
	answer.data = body[:storage.MAX_CONTENT]
	exact_frame(t, answer, reply, 33 + storage.MAX_CONTENT, "largest get reply")
	rows := [?]storage.Entry{{key = "a/b", size = 1, etag = "e1"}, {key = "a/c", size = 22, etag = "e2"}}
	listed := storage.Reply{attempt = 1, generation = 3, verb = .List, target = "a/", status = .Ok, entries = rows[:]}
	exact_frame(t, listed, reply, 66, "list reply")
	denied := storage.Reply{attempt = 1, generation = 3, verb = .Get, target = "a/x", status = .Denied}
	exact_frame(t, denied, reply, 30, "error reply")

	// The bytes themselves, written out by hand.
	opened := storage.encode_start(storage.Start_Frame{attempt = 9, go = true})
	defer delete(opened)
	want_start := [?]u8{0, 0, 0, 11, 1, 3, 0, 0, 0, 0, 0, 0, 0, 9, 1}
	testing.expect_value(t, string(opened), string(want_start[:]))
	done := storage.encode_reply(storage.Reply{attempt = 1, generation = 3, verb = .Delete, target = "a/x", status = .Ok})
	defer delete(done)
	want_done := [?]u8{0, 0, 0, 25, 1, 4, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 3, 4, 0, 3, 'a', '/', 'x', 0}
	testing.expect_value(t, string(done), string(want_done[:]))
	// The largest body arrives unchanged.
	largest := storage.encode_request(put)
	defer delete(largest)
	back, err := storage.decode_request(largest)
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect(t, string(back.payload) == string(body[:storage.MAX_CONTENT]))

	// A refused field asks for no memory.
	over := put
	over.req.length, over.payload = storage.MAX_CONTENT + 1, body
	s := sized_over(max(int))
	testing.expect(t, storage.encode_request(over, sized_allocator(&s)) == nil, "one byte over the body cap")
	testing.expect_value(t, s.seen, 0)
}
