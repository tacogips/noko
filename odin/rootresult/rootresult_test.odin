#+test
package rootresult

import "core:testing"

@(private)
good :: proc(data: []u8) -> Evidence {
	return {confirmed = true, succeeded = true, present = true, declared = {size = u32(len(data)), hash = digest(data)}, final_ok = true}
}

@(private)
Sink :: struct {
	calls, bytes: int,
	fail:         bool,
}

@(private)
sink_write :: proc(ctx: rawptr, data: []u8) -> bool {
	s := (^Sink)(ctx)
	s.calls += 1
	s.bytes += len(data)
	return !s.fail
}

@(test)
decide_authorizes_exact_bytes :: proc(t: ^testing.T) {
	data := []u8{0, 0xff, 'a', '\n', 0xc3, 0xa9, '\r'}
	d := decide(good(data), data)
	testing.expect(t, d.authorized && d.length == len(data) && d.denial == .None)
}

@(test)
every_missing_fact_denies :: proc(t: ^testing.T) {
	data := []u8{'o', 'k'}
	cases := [?]struct {
		mutate: proc(e: ^Evidence),
		want:   Denial,
	}{
		{proc(e: ^Evidence) {e.confirmed = false}, .Unconfirmed},
		{proc(e: ^Evidence) {e.succeeded = false}, .Not_Succeeded},
		{proc(e: ^Evidence) {e.present = false}, .Absent},
		{proc(e: ^Evidence) {e.declared.size += 1}, .Length_Mismatch},
		{proc(e: ^Evidence) {e.declared.hash[3] ~= 1}, .Digest_Mismatch},
		{proc(e: ^Evidence) {e.final_ok = false}, .Final_Binding},
	}
	for c in cases {
		ev := good(data)
		c.mutate(&ev)
		d := decide(ev, data)
		testing.expect(t, !d.authorized && d.length == 0 && d.denial == c.want)
	}
}

@(test)
substituted_same_length_bytes_deny :: proc(t: ^testing.T) {
	data := []u8{'a', 'b', 'c'}
	other := []u8{'a', 'b', 'd'}
	d := decide(good(data), other)
	testing.expect(t, !d.authorized && d.denial == .Digest_Mismatch)
}

@(test)
oversized_value_denies_before_digest :: proc(t: ^testing.T) {
	data := make([]u8, MAX_BYTES + 1)
	defer delete(data)
	ev := good(data)
	d := decide(ev, data)
	testing.expect(t, !d.authorized && d.denial == .Too_Large)
	limit := data[:MAX_BYTES]
	testing.expect(t, decide(good(limit), limit).authorized)
}

@(test)
empty_authorization_differs_from_denial :: proc(t: ^testing.T) {
	empty := []u8{}
	allowed := decide(good(empty), empty)
	testing.expect(t, allowed.authorized && allowed.length == 0 && allowed.denial == .None)
	absent := good(empty)
	absent.present = false
	denied := decide(absent, empty)
	testing.expect(t, !denied.authorized && denied.denial == .Absent)
	forged := good(empty)
	forged.declared.hash = {}
	testing.expect(t, !decide(forged, empty).authorized)
	sink := Sink{}
	r, _ := emit(good(empty), empty, sink_write, &sink)
	testing.expect(t, r == .Empty && sink.calls == 0)
}

@(test)
emit_writes_once_or_not_at_all :: proc(t: ^testing.T) {
	data := []u8{1, 2, 3}
	sink := Sink{}
	r, _ := emit(good(data), data, sink_write, &sink)
	testing.expect(t, r == .Written && sink.calls == 1 && sink.bytes == 3)
	bad := good(data)
	bad.final_ok = false
	sink = {}
	why: Denial
	r, why = emit(bad, data, sink_write, &sink)
	testing.expect(t, r == .Denied && why == .Final_Binding && sink.calls == 0)
	sink = Sink{fail = true}
	r, _ = emit(good(data), data, sink_write, &sink)
	testing.expect(t, r == .Write_Failed && sink.calls == 1)
}
