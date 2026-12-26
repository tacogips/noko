#+test
package runstore

import "core:mem"
import "core:testing"
import rs "../runstate"
import fc "../flowcore"

// Pure image tests of the window version. They build exact images in memory
// with the production encoders and mutate bytes behind a valid chain only where
// a test needs the rest of the image to stay well formed.

WIN_RUN :: u64(7)
WIN_SOURCE :: u32(0)
WIN_WORKER :: u32(1)
WIN_JOIN :: u32(2)

@(private)
win_header :: proc() -> rs.Header {
 h := rs.Header{identity = {run_id = WIN_RUN}, limit = 256, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 return h
}

@(private)
win_key :: proc(h: rs.Header, serial, step, wave, item: u32, attempt: u64) -> rs.Key {
 return {identity = h.identity, ticket = {run_id = WIN_RUN, serial = serial, step = step, wave = wave, item = item}, attempt = attempt}
}

// The source Complete record that pins the route.
@(private)
win_route :: proc(h: rs.Header, revision: u64, n, c: u32) -> rs.Record {
 source := win_key(h, 1, WIN_SOURCE, 0, 0, 1)
 r := rs.Record{identity = h.identity, expected = revision-1, revision = revision, event = {op = .Complete, key = source, outcome = .Success}}
 r.closed_count = 1
 r.closed[0] = rs.Receipt{ticket = source.ticket, attempt = 1, revision = revision, disposition = .Success, output = {size = 1, hash = {0 = 1}}}
 r.has_route = true
 r.route = {kind = .Fanout, worker = WIN_WORKER, join = WIN_JOIN, n = n, c = c}
 return r
}

@(private)
win_dispatch :: proc(h: rs.Header, revision: u64, key: rs.Key) -> rs.Record {
 return {identity = h.identity, expected = revision-1, revision = revision, event = {op = .Dispatch, key = key}}
}

// Refuses the `at`th allocation it sees and counts what is still owned.
@(private)
Refuse_Nth :: struct {seen, at, live: int, backing: mem.Allocator}

@(private)
refuse_nth :: proc(
 data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
 old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
 state := (^Refuse_Nth)(data)
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed:
  state.seen += 1
  if state.seen == state.at {return nil, .Out_Of_Memory}
  out, err := state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
  if err == nil {state.live += 1}
  return out, err
 case .Free:
  if old_memory != nil {state.live -= 1}
 }
 return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A buffer of `size` bytes that starts as src, for a test that damages it. The
// caller owns it and frees it with `a`. False leaves nothing behind.
@(private)
win_buffer :: proc(size: int, src: []u8, a := context.allocator) -> (out: []u8, ok: bool) {
 buf, err := make([]u8, size, a)
 if err != nil {return nil, false}
 copy(buf, src)
 return buf, true
}

// The same setup with its one allocation refused: reported before any use.
@(private)
win_buffer_refused :: proc(t: ^testing.T, size: int, src: []u8, loc := #caller_location) {
 state := Refuse_Nth{at = 1, backing = context.allocator}
 out, ok := win_buffer(size, src, mem.Allocator{refuse_nth, &state})
 testing.expect(t, !ok && out == nil, "a refused buffer was reported as built", loc = loc)
 testing.expect(t, state.seen == 1 && state.live == 0, "the allocation was not refused", loc = loc)
}

// The caller owns the image and frees it with `a`. False leaves nothing behind.
@(private)
win_image :: proc(
 h: rs.Header, header_version: u16, frame_versions: []u16, records: []rs.Record, a := context.allocator,
) -> (out: []u8, ok: bool) {
 header, _ := encode_header_version(h, header_version)
 image, err := make([]u8, HEADER_BYTES+len(records)*FRAME_BYTES+SEAL_BYTES, a)
 if err != nil {return nil, false}
 copy(image[:HEADER_BYTES], header[:])
 prior: Digest
 copy(prior[:], header[112:])
 for r, i in records {
  body := write_record_body(r)
  frame, digest, _ := encode_frame_version(body[:], prior, frame_versions[i])
  copy(image[HEADER_BYTES+i*FRAME_BYTES:], frame[:])
  prior = digest
 }
 seal, _ := encode_seal(u64(len(records)+1), prior)
 copy(image[HEADER_BYTES+len(records)*FRAME_BYTES:], seal[:])
 return image, true
}

// made is false when the image could not be built; nothing was validated then.
@(private)
win_check :: proc(h: rs.Header, records: []rs.Record, window: bool, a := context.allocator) -> (valid, made: bool) {
 versions, err := make([]u16, len(records), a)
 if err != nil {return false, false}
 defer delete(versions, a)
 version := IMAGE_VERSION_WINDOW if window else IMAGE_VERSION_NORMAL
 for i in 0..<len(versions) {versions[i] = version}
 image, built := win_image(h, version, versions, records, a)
 if !built {return false, false}
 defer delete(image, a)
 _, summary, ok := validate_image_envelope(image, 0, {})
 return ok && summary.mode == (Image_Mode.Window if window else Image_Mode.Normal) && summary.revision == u64(len(records)+1), true
}

// A setup failure fails the test, so a negative expectation cannot pass on it.
@(private)
win_valid :: proc(t: ^testing.T, h: rs.Header, records: []rs.Record, window := true, loc := #caller_location) -> bool {
 valid, made := win_check(h, records, window)
 testing.expect(t, made, "the image was not built", loc = loc)
 return valid
}

// Chain digest of one frame over its first 1056 bytes, as the real format does.
@(private)
win_chain :: proc(prior: Digest, body: []u8, a := context.allocator) -> (Digest, bool) {
 buf, err := make([]u8, len(prior)+len(body), a)
 if err != nil {return {}, false}
 defer delete(buf, a)
 p := prior
 copy(buf[:len(p)], p[:])
 copy(buf[len(p):], body)
 return hash_bytes(buf), true
}

@(test)
window_versions_are_distinct_and_bound_into_digests :: proc(t: ^testing.T) {
 h := win_header()
 // Each setup allocation refused in turn: reported, and nothing stays owned.
 one := [1]rs.Record{win_route(h, 2, 2, 2)}
 for at in 1 ..= 2 {
  state := Refuse_Nth{at = at, backing = context.allocator}
  valid, made := win_check(h, one[:], true, mem.Allocator{refuse_nth, &state})
  testing.expectf(t, !made && !valid && state.seen == at && state.live == 0, "allocation %d", at)
 }
 refused := Refuse_Nth{at = 1, backing = context.allocator}
 none, built := win_image(h, IMAGE_VERSION_WINDOW, nil, nil, mem.Allocator{refuse_nth, &refused})
 testing.expect(t, !built && none == nil && refused.live == 0)
 refused = {at = 1, backing = context.allocator}
 nothing, chained := win_chain({}, one[0].identity.definition[:], mem.Allocator{refuse_nth, &refused})
 testing.expect(t, !chained && nothing == (Digest{}) && refused.live == 0)
 normal, ok1 := encode_header(h)
 window, ok2 := encode_window_header(h)
 testing.expect(t, ok1 && ok2)
 testing.expect(t, normal[8] == 1 && window[8] == 3 && normal[9] == 0 && window[9] == 0)
 normal_digest, window_digest: Digest
 copy(normal_digest[:], normal[112:144])
 copy(window_digest[:], window[112:144])
 testing.expect(t, normal_digest != window_digest)
 // The old reader refuses the new version and the new reader reads both.
 _, old_ok := decode_header(window[:])
 testing.expect(t, !old_ok)
 _, mode, any_ok := decode_image_header(window[:])
 testing.expect(t, any_ok && mode == .Window)
 _, mode, any_ok = decode_image_header(normal[:])
 testing.expect(t, any_ok && mode == .Normal)
 // A flipped version without a new digest and a rehashed unknown version fail.
 forged := window
 forged[8] = 1
 _, _, any_ok = decode_image_header(forged[:])
 testing.expect(t, !any_ok)
 for version in ([4]u8{0, 2, 4, 255}) { // 2 is the monitored image version
  forged = window
  forged[8] = version
  digest := hash_bytes(forged[:112])
  copy(forged[112:], digest[:])
  _, _, any_ok = decode_image_header(forged[:])
  testing.expect(t, !any_ok)
 }
 // Frames are bound the same way.
 prior: Digest
 body := write_record_body(rs.Record{identity = h.identity, expected = 1, revision = 2})
 f1, d1, ok3 := encode_frame_envelope(body[:], prior)
 f2, d2, ok4 := encode_frame_version(body[:], prior, IMAGE_VERSION_WINDOW)
 testing.expect(t, ok3 && ok4 && d1 != d2)
 _, good := verify_frame_envelope(f1[:], prior)
 testing.expect(t, good)
 _, good = verify_frame_envelope(f2[:], prior)
 testing.expect(t, !good)
 _, good = verify_frame_version(f2[:], prior, IMAGE_VERSION_WINDOW)
 testing.expect(t, good)
 _, good = verify_frame_version(f1[:], prior, IMAGE_VERSION_WINDOW)
 testing.expect(t, !good)
 testing.expect_value(t, IMAGE_VERSION_WINDOW, u16(3))
 // A monitored header stays a normal image and is never a window image.
 watched := h
 watched.monitored, watched.stall_ms = true, 5
 mbytes, mok := encode_header(watched)
 testing.expect(t, mok && mbytes[8] == 2 && mbytes[9] == 0)
 decoded, dok := decode_header(mbytes[:])
 testing.expect(t, dok && decoded == watched)
 decoded, mode, any_ok = decode_image_header(mbytes[:])
 testing.expect(t, any_ok && mode == .Normal && decoded == watched)
 _, wok := encode_window_header(watched)
 testing.expect(t, !wok)
 // Version two belongs to monitored runs; neither it nor any other unassigned
 // version can be built, and a correctly rehashed frame still never verifies.
 for version in ([4]u16{0, 2, 4, 255}) {
  _, _, ok5 := encode_frame_version(body[:], prior, version)
  testing.expect(t, !ok5)
  other := f2
  put_le(other[8:10], u64(version))
  chain, linked := win_chain(prior, other[:1056])
  if !testing.expect(t, linked) {return}
  copy(other[1056:], chain[:])
  _, good = verify_frame_version(other[:], prior, IMAGE_VERSION_WINDOW)
  testing.expect(t, !good)
  _, good = verify_frame_version(other[:], prior, IMAGE_VERSION_NORMAL)
  testing.expect(t, !good)
 }
}

@(test)
window_route_counts_and_capacities :: proc(t: ^testing.T) {
 h := win_header()
 counts := [4]u32{0, 1, 9, 254}
 for n in counts {
  for c in u32(1)..=2 {
   records := [1]rs.Record{win_route(h, 2, n, c)}
   testing.expectf(t, win_valid(t, h, records[:]), "window n=%d c=%d", n, c)
   // The old version keeps its own bounds exactly.
   legacy := n >= 1 && n <= 8 && c <= n
   testing.expectf(t, win_valid(t, h, records[:], false) == legacy, "normal n=%d c=%d", n, c)
  }
 }
 bad := [?][2]u32{{255, 1}, {255, 2}, {256, 1}, {1, 0}, {1, 3}, {254, 3}, {max(u32), 1}}
 for pair in bad {
  records := [1]rs.Record{win_route(h, 2, pair[0], pair[1])}
  testing.expectf(t, !win_valid(t, h, records[:]), "n=%d c=%d", pair[0], pair[1])
 }
 // Worker and join must differ, stay below the step bound and the route must
 // not name a next step.
 variants := [4]rs.Record{win_route(h, 2, 2, 2), win_route(h, 2, 2, 2), win_route(h, 2, 2, 2), win_route(h, 2, 2, 2)}
 variants[0].route.join = variants[0].route.worker
 variants[1].route.worker = fc.MAX_STEPS
 variants[2].route.join = fc.MAX_STEPS
 variants[3].route.next = 1
 for v, i in variants {
  records := [1]rs.Record{v}
  testing.expectf(t, !win_valid(t, h, records[:]), "variant %d", i)
 }
 // A second fanout route never verifies, even with the same shape.
 twice := [2]rs.Record{win_route(h, 2, 2, 2), win_route(h, 3, 2, 2)}
 testing.expect(t, !win_valid(t, h, twice[:]))
}

@(test)
window_keys_use_pinned_count_and_tagged_join :: proc(t: ^testing.T) {
 h := win_header()
 // Worker index 253 of 254 and the join with item zero.
 for n in ([3]u32{9, 254, 1}) {
  last := n-1
  ok := [2]rs.Record{win_route(h, 2, n, 2), win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, last, 3))}
  testing.expectf(t, win_valid(t, h, ok[:]), "last index n=%d", n)
  past := [2]rs.Record{win_route(h, 2, n, 2), win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, n, 3))}
  testing.expectf(t, !win_valid(t, h, past[:]), "index past n=%d", n)
  join := [2]rs.Record{win_route(h, 2, n, 2), win_dispatch(h, 3, win_key(h, 2, WIN_JOIN, 1, 0, 3))}
  testing.expectf(t, win_valid(t, h, join[:]), "join n=%d", n)
  join_item := [2]rs.Record{win_route(h, 2, n, 2), win_dispatch(h, 3, win_key(h, 2, WIN_JOIN, 1, 1, 3))}
  testing.expectf(t, !win_valid(t, h, join_item[:]), "join item n=%d", n)
 }
 // Zero items has no worker key at all, but the join still has item zero.
 empty_worker := [2]rs.Record{win_route(h, 2, 0, 1), win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, 0, 3))}
 testing.expect(t, !win_valid(t, h, empty_worker[:]))
 empty_join := [2]rs.Record{win_route(h, 2, 0, 1), win_dispatch(h, 3, win_key(h, 2, WIN_JOIN, 1, 0, 3))}
 testing.expect(t, win_valid(t, h, empty_join[:]))
 // Wrong wave, a third step in the wave, a wave key before the route, and a
 // pinned step outside the wave.
 other := [4]rs.Record{
  win_dispatch(h, 3, win_key(h, 3, WIN_WORKER, 2, 0, 3)),
  win_dispatch(h, 3, win_key(h, 2, 5, 1, 0, 3)),
  win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 0, 0, 3)),
  win_dispatch(h, 3, win_key(h, 2, WIN_JOIN, 0, 0, 3)),
 }
 for r, i in other {
  records := [2]rs.Record{win_route(h, 2, 9, 2), r}
  testing.expectf(t, !win_valid(t, h, records[:]), "other %d", i)
 }
 early := [1]rs.Record{win_dispatch(h, 2, win_key(h, 2, WIN_WORKER, 1, 0, 1))}
 testing.expect(t, !win_valid(t, h, early[:]))
 // The wave must be an earlier serial than the key.
 same := [2]rs.Record{win_route(h, 2, 9, 2), win_dispatch(h, 3, win_key(h, 1, WIN_WORKER, 1, 0, 3))}
 testing.expect(t, !win_valid(t, h, same[:]))
}

@(test)
normal_images_keep_index_eight_and_count_bounds :: proc(t: ^testing.T) {
 h := win_header()
 route := win_route(h, 2, 8, 2)
 seven := [2]rs.Record{route, win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, 7, 3))}
 eight := [2]rs.Record{route, win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, 8, 3))}
 testing.expect(t, win_valid(t, h, seven[:], false))
 testing.expect(t, !win_valid(t, h, eight[:], false))
 // The same bytes are accepted by the window version only with a pinned count.
 testing.expect(t, !win_valid(t, h, eight[:]))
 nine := [2]rs.Record{win_route(h, 2, 9, 2), win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, 8, 3))}
 testing.expect(t, win_valid(t, h, nine[:]))
 testing.expect(t, !win_valid(t, h, nine[:], false))
}

@(test)
window_mixed_versions_forged_counts_and_checksums_fail :: proc(t: ^testing.T) {
 h := win_header()
 records := [2]rs.Record{win_route(h, 2, 9, 2), win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, 8, 3))}
 versions := [?][3]u16{
  {IMAGE_VERSION_WINDOW, IMAGE_VERSION_WINDOW, IMAGE_VERSION_WINDOW},
  {IMAGE_VERSION_WINDOW, IMAGE_VERSION_NORMAL, IMAGE_VERSION_NORMAL},
  {IMAGE_VERSION_NORMAL, IMAGE_VERSION_WINDOW, IMAGE_VERSION_WINDOW},
  {IMAGE_VERSION_WINDOW, IMAGE_VERSION_WINDOW, IMAGE_VERSION_NORMAL},
  {IMAGE_VERSION_WINDOW, IMAGE_VERSION_NORMAL, IMAGE_VERSION_WINDOW},
 }
 for v, i in versions {
  frames := [2]u16{v[1], v[2]}
  image, built := win_image(h, v[0], frames[:], records[:])
  if !testing.expect(t, built) {return}
  _, _, ok := validate_image_envelope(image, 0, {})
  delete(image)
  testing.expectf(t, ok == (i == 0), "mixed %d", i)
 }
 frames := [2]u16{IMAGE_VERSION_WINDOW, IMAGE_VERSION_WINDOW}
 // Cross wire: a header of an unassigned or monitored version (2, 4) carries a
 // valid integrity hash over otherwise perfect window frames.
 for other_version in ([2]u16{2, 4}) {
  crossed, built := win_image(h, other_version, frames[:], records[:])
  if !testing.expect(t, built) {return}
  _, _, crossed_ok := validate_image_envelope(crossed, 0, {})
  delete(crossed)
  testing.expectf(t, !crossed_ok, "header version %d", other_version)
 }
 image, built := win_image(h, IMAGE_VERSION_WINDOW, frames[:], records[:])
 if !testing.expect(t, built) {return}
 defer delete(image)
 _, _, ok := validate_image_envelope(image, 0, {})
 testing.expect(t, ok)
 // Any single flipped byte fails, including the version bytes of a frame.
 win_buffer_refused(t, len(image), image)
 for offset in 0..<len(image) {
  copied, made := win_buffer(len(image), image)
  if !testing.expect(t, made) {return}
  copied[offset] ~= 1
  _, _, flipped := validate_image_envelope(copied, 0, {})
  delete(copied)
  if !testing.expectf(t, !flipped, "byte %d", offset) {break}
 }
 // Trailing data and truncation never verify.
 win_buffer_refused(t, len(image)+1, image)
 longer, grown := win_buffer(len(image)+1, image)
 if !testing.expect(t, grown) {return}
 defer delete(longer)
 _, _, ok = validate_image_envelope(longer, 0, {})
 testing.expect(t, !ok)
 _, _, ok = validate_image_envelope(image[:len(image)-1], 0, {})
 testing.expect(t, !ok)
 // Rehashed forgeries behind a valid chain.
 forged_size := HEADER_BYTES+2*FRAME_BYTES+SEAL_BYTES
 win_buffer_refused(t, forged_size, image[:HEADER_BYTES])
 for variant in 0..<9 {
  r := records[1]
  body := write_record_body(r)
  switch variant {
  case 0: put_le(body[411:415], 3) // issued count
  case 1: put_le(body[571:575], 3) // closed count
  case 2: put_le(body[597+441:597+445], 3) // uncertain count
  case 3: body[96] = 10 // operation tag
  case 4: body[576] = 3 // route kind tag
  case 5: body[201] = 8 // outcome tag
  case 6: body[202] = 6 // stop reason tag
  case 7: put_le(body[411:415], 1) // count without a key
  case 8: body[575] = 2 // route flag
  }
  header, _ := encode_header_version(h, IMAGE_VERSION_WINDOW)
  prior: Digest
  copy(prior[:], header[112:])
  route_body := write_record_body(records[0])
  f1, d1, _ := encode_frame_version(route_body[:], prior, IMAGE_VERSION_WINDOW)
  f2, d2, _ := encode_frame_version(body[:], d1, IMAGE_VERSION_WINDOW)
  seal, _ := encode_seal(3, d2)
  forged, forged_made := win_buffer(forged_size, header[:])
  if !testing.expect(t, forged_made) {return}
  copy(forged[HEADER_BYTES:], f1[:])
  copy(forged[HEADER_BYTES+FRAME_BYTES:], f2[:])
  copy(forged[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
  _, _, good := validate_image_envelope(forged, 0, {})
  delete(forged)
  testing.expectf(t, !good, "forged %d", variant)
 }
}

@(test)
window_wrong_run_and_noncanonical_fields_fail :: proc(t: ^testing.T) {
 h := win_header()
 route := win_route(h, 2, 9, 2)
 good_key := win_key(h, 2, WIN_WORKER, 1, 3, 3)
 control := [2]rs.Record{route, win_dispatch(h, 3, good_key)}
 testing.expect(t, win_valid(t, h, control[:]))
 for variant in 0..<7 {
  r := win_dispatch(h, 3, good_key)
  switch variant {
  case 0: r.identity.run_id = 8
  case 1: r.event.key.ticket.run_id = 8
  case 2: r.event.key.identity.run_id = 8
  case 3: r.event.key.identity.policy[0] = 9
  case 4: r.event.key.attempt = 5 // beyond twice the revision span
  case 5: r.event.key.attempt = 0
  case 6: r.issued[1] = good_key // slot beyond the count
  }
  records := [2]rs.Record{route, r}
  testing.expectf(t, !win_valid(t, h, records[:]), "variant %d", variant)
 }
 // Any record after a terminal record is refused.
 stop := rs.Record{identity = h.identity, expected = 2, revision = 3, event = {op = .Stop, reason = .Cancel},
  terminal = {identity = h.identity, revision = 3, cause = .Cancelled, used = 1}}
 after := rs.Record{identity = h.identity, expected = 3, revision = 4, event = {op = .Poll}}
 testing.expect(t, win_valid(t, h, []rs.Record{route, stop}))
 testing.expect(t, !win_valid(t, h, []rs.Record{route, stop, after}))
}

@(test)
window_terminal_receipt_and_issue_keys_are_checked :: proc(t: ^testing.T) {
 h := win_header()
 route := win_route(h, 2, 254, 2)
 for variant in 0..<12 {
  item := u32(253) if variant % 2 == 0 else u32(254)
  key := win_key(h, 2, WIN_WORKER, 1, item, 3)
  want := variant % 2 == 0
  r := rs.Record{identity = h.identity, expected = 2, revision = 3}
  switch variant / 2 {
  case 0: // terminal decisive key
   r.event = {op = .Stop, reason = .Cancel}
   r.terminal = {identity = h.identity, revision = 3, cause = .Failed, decisive = key, used = 2, highest_attempt = 3}
  case 1: // terminal uncertain key
   r.event = {op = .Stop, reason = .Cancel}
   r.terminal = {identity = h.identity, revision = 3, cause = .Ambiguous, used = 2, highest_attempt = 3, uncertain_count = 1}
   r.terminal.uncertain[0] = key
  case 2: // closed receipt key
   r.event = {op = .Poll}
   r.closed_count = 1
   r.closed[0] = rs.Receipt{ticket = key.ticket, attempt = 3, revision = 3, disposition = .Unlaunched}
  case 3: // issued key
   r.event = {op = .Reserve}
   r.issued_count = 1
   r.issued[0] = key
  case 4: // event key of a completion
   r.event = {op = .Complete, key = key, outcome = .Failed}
  case 5: // join in the receipt with a nonzero item
   key = win_key(h, 2, WIN_JOIN, 1, item - 253, 3)
   r.event = {op = .Poll}
   r.closed_count = 1
   r.closed[0] = rs.Receipt{ticket = key.ticket, attempt = 3, revision = 3, disposition = .Unlaunched}
  }
  records := [2]rs.Record{route, r}
  testing.expectf(t, win_valid(t, h, records[:]) == want, "variant %d", variant)
 }
}

@(private)
win_overflow_ok :: proc(r: rs.Record, h: rs.Header, pin: Window_Pin) -> bool {
 _, found := window_overflow_closure(r, h, r.revision, pin)
 return found && canonical_record_slots(r, h, r.revision, pin)
}

// A canonical overflow: the decisive Failure closure keeps the evidence ref of
// an agent reply, with one uncertain sibling of the wave at the later serial.
@(private)
win_overflow_record :: proc(h: rs.Header) -> rs.Record {
 key := win_key(h, 10, WIN_WORKER, 1, 2, 19)
 sib := win_key(h, 11, WIN_WORKER, 1, 3, 20)
 ref := rs.Ref{size = 5}
 ref.hash[0] = 9
 r := rs.Record{identity = h.identity, expected = 29, revision = 30, event = {op = .Complete, key = key, outcome = .Success}, closed_count = 2}
 r.closed[0] = rs.Receipt{ticket = key.ticket, attempt = 19, revision = 30, disposition = .Failure, output = ref, failure = .Failed}
 r.closed[1] = rs.Receipt{ticket = sib.ticket, attempt = 20, revision = 30, disposition = .Uncertain}
 r.terminal = rs.Terminal{identity = h.identity, revision = 30, cause = .Failed, decisive = key, used = 11, highest_attempt = 20, uncertain_count = 1}
 r.terminal.uncertain[0] = sib
 return r
}

@(test)
window_overflow_closure_is_gated_to_the_canonical_window_shape :: proc(t: ^testing.T) {
 h := win_header()
 pin := Window_Pin{window = true, pinned = true, wave = 1, source = WIN_SOURCE, worker = WIN_WORKER, join = WIN_JOIN, n = 9, c = 2}
 good := win_overflow_record(h)
 at, found := window_overflow_closure(good, h, good.revision, pin)
 testing.expect(t, found && at == 0 && win_overflow_ok(good, h, pin), "canonical overflow")

 // The failure ref never verifies in a normal image or without a pinned wave.
 testing.expect(t, !canonical_record_slots(good, h, good.revision, Window_Pin{}), "normal mode refuses a failure ref")
 testing.expect(t, !canonical_record_slots(good, h, good.revision, Window_Pin{window = true}), "unpinned window refuses it")
 plain := good
 plain.closed[0].output = {}
 testing.expect(t, canonical_record_slots(plain, h, plain.revision, Window_Pin{}), "the same record without a ref is legacy valid")
 testing.expect(t, !win_overflow_ok(plain, h, pin), "no evidence is no overflow")

 // The decisive receipt may also follow its sibling in serial order.
 later := good
 sibkey := win_key(h, 11, WIN_WORKER, 1, 3, 20)
 later.event.key, later.terminal.decisive = sibkey, sibkey
 later.closed[0] = rs.Receipt{ticket = good.closed[0].ticket, attempt = 19, revision = 30, disposition = .Unlaunched}
 later.closed[1] = rs.Receipt{ticket = later.event.key.ticket, attempt = 20, revision = 30, disposition = .Failure, output = good.closed[0].output, failure = .Failed}
 later.terminal.uncertain_count = 0
 later.terminal.uncertain[0] = {}
 at, found = window_overflow_closure(later, h, later.revision, pin)
 testing.expect(t, found && at == 1 && win_overflow_ok(later, h, pin), "later serial decisive")
 // The sole closure with no sibling needs no uncertainty.
 solo := good
 solo.closed_count = 1
 solo.closed[1] = {}
 solo.terminal.uncertain_count = 0
 solo.terminal.uncertain[0] = {}
 testing.expect(t, win_overflow_ok(solo, h, pin), "sole closure")
 solo.terminal.uncertain_count = 1
 solo.terminal.uncertain[0] = good.terminal.uncertain[0]
 testing.expect(t, !win_overflow_ok(solo, h, pin), "uncertainty without a sibling")

 for variant in 0 ..< 17 {
  r := good
  switch variant {
  case 0: r.event.outcome = .Failed
  case 1: r.has_route, r.route = true, fc.Route{kind = .Sink}
  case 2: r.closed[0].output.size = 0
  case 3: r.closed[0].output.size = fc.MAX_TEXT_BYTES + 1
  case 4: r.closed[0].output.hash = {}
  case 5: r.closed[0].attempt = 18 // no closure matches the event
  case 6: r.terminal.cause = .Cancelled
  case 7: r.terminal.decisive = sibkey // not the event key
  case 8: r.terminal.sink = rs.Ref{size = 1}
  case 9: r.terminal.uncertain_count, r.terminal.uncertain[0] = 0, {} // dispatched sibling hides its uncertainty
  case 10: r.closed[1].output = r.closed[0].output // duplicate evidence
  case 11: r.closed[1].disposition = .Success // a success is not a sibling failure
  case 12: r.closed[1].ticket.step = WIN_JOIN
  case 13: r.closed[1].failure = .Failed
  case 14: // at the pinned count
   r.event.key.ticket.item, r.closed[0].ticket.item, r.terminal.decisive.ticket.item = 9, 9, 9
  case 15: r.closed[0].failure = .Cancelled
  case 16: r.issued_count, r.issued[0] = 1, win_key(h, 12, WIN_WORKER, 1, 4, 21)
  }
  testing.expectf(t, !win_overflow_ok(r, h, pin), "forged variant %d", variant)
 }
 // A sibling needs capacity two.
 narrow := pin
 narrow.c = 1
 testing.expect(t, !win_overflow_ok(good, h, narrow), "capacity one has no sibling")
 // A source or join key is not a worker.
 joined := good
 joined.event.key = win_key(h, 10, WIN_JOIN, 1, 0, 19)
 joined.closed[0].ticket = joined.event.key.ticket
 joined.terminal.decisive = joined.event.key
 testing.expect(t, !win_overflow_ok(joined, h, pin), "join is not a worker")
}
