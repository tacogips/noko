#+test
#+build darwin
package runhost

// Receipt codec over both binding modes. Pure, no store and no process.

import "core:testing"
import rs "../runstate"

@(private = "file")
wr_header :: proc() -> rs.Header {
	return {
		identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}},
		limit = 10,
		start_ms = 100,
		deadline_ms = 1000,
	}
}

@(private = "file")
wr_data :: proc(binding: [BINDING_BYTES]u8, terminal: bool) -> Receipt_Data {
	v := Receipt_Data{binding = binding, revision = 1, run_id = 7, chain = {0 = 3}}
	if terminal {
		v.terminal = {identity = wr_header().identity, revision = 1, cause = .Succeeded}
	}
	return v
}

@(test)
window_receipt_roundtrips_canonical_v4 :: proc(t: ^testing.T) {
	binding, bok := build_window_binding(wr_header(), [16]u8{0 = 1, 1 = 2, 2 = 3}, [32]u8{0 = 4, 1 = 5, 2 = 6})
	testing.expect(t, bok)
	testing.expect_value(t, string(binding[:8]), "NOKOWIN1")
	for terminal in ([2]bool{false, true}) {
		v := wr_data(binding, terminal)
		bytes, ok := encode_receipt(v)
		testing.expect(t, ok)
		got, dok := decode_receipt(bytes[:])
		testing.expect(t, dok && got == v)
		testing.expect(t, binding_is_window(got.binding[:]))
		for i in 0 ..< len(bytes) {
			bad := bytes
			bad[i] ~= 1
			_, accepted := decode_receipt(bad[:])
			testing.expect(t, !accepted)
		}
		_, short := decode_receipt(bytes[:len(bytes) - 1])
		testing.expect(t, !short)
	}
}

@(test)
window_receipt_keeps_legacy_bytes :: proc(t: ^testing.T) {
	binding, bok := build_binding(wr_header(), [16]u8{0 = 1, 1 = 2, 2 = 3}, [32]u8{0 = 4, 1 = 5, 2 = 6})
	testing.expect(t, bok && !binding_is_window(binding[:]))
	v := wr_data(binding, true)
	bytes, ok := encode_receipt(v)
	testing.expect(t, ok)
	testing.expect_value(t, string(bytes[:8]), "NKORCP01")
	got, dok := decode_receipt(bytes[:])
	testing.expect(t, dok && got == v)

	// Monitored receipts keep their own magic and header version.
	header := wr_header()
	header.monitored, header.stall_ms = true, 5
	watched, wok := build_binding_v4(header, [16]u8{0 = 1}, [32]u8{0 = 4})
	testing.expect(t, wok && watched[16] == 2)
	mv := wr_data(watched, true)
	mbytes, mok := encode_receipt(mv)
	testing.expect(t, mok)
	mgot, mdok := decode_receipt(mbytes[:])
	testing.expect(t, mdok && mgot == mv)
}

@(test)
window_receipt_refuses_bad_bindings_and_revisions :: proc(t: ^testing.T) {
	binding, _ := build_window_binding(wr_header(), [16]u8{0 = 1}, [32]u8{0 = 2})

	// Tampered binding bytes, with the receipt envelope recomputed by encode.
	for i in 0 ..< BINDING_BYTES {
		bad := binding
		bad[i] ~= 1
		_, ok := encode_receipt(wr_data(bad, false))
		testing.expect(t, !ok)
	}

	// Unknown magic and mixed magic on an otherwise valid body.
	other := binding
	copy(other[:8], "NOKOHST9")
	_, ok := encode_receipt(wr_data(other, false))
	testing.expect(t, !ok)
	// Monitored magic and a monitored header version with correct hashes.
	for magic in ([?]string{"NOKOHST4", "NOKORUN1"}) {
		crossed := binding
		copy(crossed[:8], magic)
		d := sha256(crossed[:200])
		copy(crossed[200:], d[:])
		_, ok = encode_receipt(wr_data(crossed, false))
		testing.expect(t, !ok, magic)
	}
	versioned := binding
	versioned[16] = 2
	hd := sha256(versioned[8:120])
	copy(versioned[120:152], hd[:])
	d2 := sha256(versioned[:200])
	copy(versioned[200:], d2[:])
	_, ok = encode_receipt(wr_data(versioned, false))
	testing.expect(t, !ok)
	_, ok = encode_receipt(wr_data({}, false))
	testing.expect(t, !ok)

	// Run identity must match the binding.
	v := wr_data(binding, false)
	v.run_id = 8
	_, ok = encode_receipt(v)
	testing.expect(t, !ok)
	v.run_id = 0
	_, ok = encode_receipt(v)
	testing.expect(t, !ok)

	// Revision beyond the limit and terminal mismatches.
	v = wr_data(binding, false)
	v.revision = rs.MAX_REVISION + 1
	_, ok = encode_receipt(v)
	testing.expect(t, !ok)
	v = wr_data(binding, true)
	v.terminal.revision = 2
	_, ok = encode_receipt(v)
	testing.expect(t, !ok)
	v = wr_data(binding, true)
	v.terminal.identity.run_id = 9
	_, ok = encode_receipt(v)
	testing.expect(t, !ok)
}
