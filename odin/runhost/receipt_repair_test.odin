#+test
#+build darwin
package runhost

// Tests of the receipt repair decision. The exhaustive table is written from
// docs/migration/receipt-repair.md and never from the production code. The
// replay test feeds recorded Quint inputs (repair.qnt, flattened by check.py)
// to the production receipt_decide and compares disposition, visibility,
// head and launch counts.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import rs "../runstate"

@(test)
receipt_decision_table_is_exhaustive :: proc(t: ^testing.T) {
	for bits in 0 ..< 16 {
		o := Receipt_Obs{missing = bits & 1 != 0, exact = bits & 2 != 0, shape = bits & 4 != 0, ancestry = bits & 8 != 0}
		want: Receipt_Decision
		switch {
		case o.missing: want = .Install
		case o.exact: want = .Unchanged
		case o.shape && o.ancestry: want = .Replace
		case: want = .Reject
		}
		testing.expectf(t, receipt_decide(o) == want, "observation %v", o)
	}
}

Repair_Dest :: enum u8 {Absent, Current, Prefix, Wrong, Foreign}

repair_dest_of :: proc(name: string) -> (Repair_Dest, bool) {
	switch name {
	case "absent": return .Absent, true
	case "current": return .Current, true
	case "prefix": return .Prefix, true
	case "wrong": return .Wrong, true
	case "foreign": return .Foreign, true
	}
	return .Absent, false
}

repair_dest_name :: proc(d: Repair_Dest) -> string {
	switch d {
	case .Absent: return "absent"
	case .Current: return "current"
	case .Prefix: return "prefix"
	case .Wrong: return "wrong"
	case .Foreign: return "foreign"
	}
	return "?"
}

repair_decision_name :: proc(d: Receipt_Decision) -> string {
	switch d {
	case .Install: return "install"
	case .Unchanged: return "unchanged"
	case .Replace: return "replace"
	case .Reject: return "reject"
	}
	return "?"
}

repair_num :: proc(s: string) -> int {
	n := 0
	for c in transmute([]u8)s {n = n * 10 + int(c - '0')}
	return n
}

repair_flag :: proc(v: bool) -> string {return "1" if v else "0"}

repair_check :: proc(t: ^testing.T, row: int, key, want, got: string) {
	testing.expectf(t, want == got, "row %d field %s: expected %s actual %s", row, key, want, got)
}

// Row layout: op dest0 head0 launches0 fail missing exact shape ancestry
// dec wrote dest head launches commits err visible
@(test)
receipt_repair_trace_replay :: proc(t: ^testing.T) {
	path := os.get_env_alloc("RUNHOST_REPAIR_TABLE", context.allocator)
	defer delete(path)
	if len(path) == 0 {
		return
	}
	data, err := os.read_entire_file(path, context.allocator)
	testing.expectf(t, err == nil, "read %s", path)
	defer delete(data)
	rest := string(data)
	dest: Repair_Dest
	head, launches, commits, rows := 0, 0, 0, 0
	for line in strings.split_lines_iterator(&rest) {
		f := strings.fields(line, context.allocator)
		defer delete(f)
		if len(f) != 17 {
			testing.expectf(t, false, "row %d has %d fields", rows, len(f))
			continue
		}
		rows += 1
		op := f[0]
		fail := f[4] == "1"
		dec, wrote, errv := "none", false, false
		switch op {
		case "init":
			ok: bool
			dest, ok = repair_dest_of(f[1])
			testing.expectf(t, ok, "row %d dest", rows)
			head, launches, commits = repair_num(f[2]), repair_num(f[3]), 0
		case "commit_crash":
			head += 1
			commits += 1
			if dest == .Current {dest = .Prefix}
		case "status":
			errv = dest != .Current
		case "repair":
			d := receipt_decide({missing = f[5] == "1", exact = f[6] == "1", shape = f[7] == "1", ancestry = f[8] == "1"})
			dec = repair_decision_name(d)
			write := d == .Install || d == .Replace
			wrote = write && !fail
			errv = d == .Reject || (write && fail)
			if wrote {dest = .Current}
		case:
			testing.expectf(t, false, "row %d unknown op %s", rows, op)
		}
		repair_check(t, rows, "dec", f[9], dec)
		repair_check(t, rows, "wrote", f[10], repair_flag(wrote))
		repair_check(t, rows, "dest", f[11], repair_dest_name(dest))
		repair_check(t, rows, "head", f[12], fmt.tprint(head))
		repair_check(t, rows, "launches", f[13], fmt.tprint(launches))
		repair_check(t, rows, "commits", f[14], fmt.tprint(commits))
		repair_check(t, rows, "err", f[15], repair_flag(errv))
		repair_check(t, rows, "visible", f[16], repair_flag(dest == .Current))
	}
	fmt.printfln("repair replay rows %d", rows)
	testing.expect(t, rows > 0)
}

// Tests of the native classifier against real encoded receipts. Every
// untrusted shape is rebuilt with a valid checksum, so rejection comes from
// the shape and ancestry rules and never from checksum decoding alone. The
// owner is not live, so inspect can never grant ancestry. A canonical prefix
// is the one observation that reaches the journal check and must fail closed.

repair_array :: proc(first: u8) -> [32]u8 {
	a: [32]u8
	a[0] = first
	return a
}

repair_header :: proc(run: u64, definition: u8) -> rs.Header {
	return {identity = {run_id = run, definition = repair_array(definition), policy = repair_array(2)},
		limit = 10, start_ms = 100, deadline_ms = 1000}
}

// Replace the checksum so only the content decides acceptance.
repair_reseal :: proc(b: ^[RECEIPT_BYTES]u8) {
	d := sha256(b[:733])
	copy(b[733:], d[:])
}

Repair_Fixture :: struct {
	s:       ^Session,
	header:  rs.Header,
	binding: [BINDING_BYTES]u8,
	want:    [RECEIPT_BYTES]u8,
}

repair_fixture :: proc(t: ^testing.T) -> (f: Repair_Fixture) {
	f.header = repair_header(7, 1)
	ok: bool
	f.binding, ok = build_binding(f.header, {}, {})
	testing.expect(t, ok)
	ws := new(rs.Workspace)
	ws.header = f.header
	f.s = new(Session)
	f.s.head = ws
	f.s.binding_bytes = f.binding
	f.s.identity = f.header.identity
	f.s.stamp = {identity = f.header.identity, revision = 9, digest = repair_array(9)}
	f.want, ok = encode_receipt({binding = f.binding, revision = 9, chain = repair_array(9), run_id = 7})
	testing.expect(t, ok)
	return
}

repair_release :: proc(f: Repair_Fixture) {
	if f.s.head != nil {free(f.s.head)}
	free(f.s)
}

repair_expect :: proc(t: ^testing.T, f: Repair_Fixture, name: string, observed: [RECEIPT_BYTES]u8, want: Receipt_Decision) {
	w := f.want
	got := classify_receipt(f.s, w[:], observed, false)
	testing.expectf(t, got == want, "%s: expected %v actual %v", name, want, got)
}

@(test)
receipt_classifier_valid_checksum_cases :: proc(t: ^testing.T) {
	f := repair_fixture(t)
	defer repair_release(f)
	w := f.want
	testing.expect(t, classify_receipt(f.s, w[:], {}, true) == .Install)
	repair_expect(t, f, "exact", f.want, .Unchanged)

	// Foreign run and foreign binding, both canonical with a valid checksum.
	other_run, ok := build_binding(repair_header(8, 1), {}, {})
	testing.expect(t, ok)
	other_def: [BINDING_BYTES]u8
	other_def, ok = build_binding(repair_header(7, 5), {}, {})
	testing.expect(t, ok)
	obs: [RECEIPT_BYTES]u8
	obs, ok = encode_receipt({binding = other_run, revision = 3, chain = repair_array(3), run_id = 8})
	testing.expect(t, ok)
	repair_expect(t, f, "foreign run", obs, .Reject)
	obs, ok = encode_receipt({binding = other_def, revision = 3, chain = repair_array(3), run_id = 7})
	testing.expect(t, ok)
	repair_expect(t, f, "foreign binding", obs, .Reject)
	// The run id field patched away from this binding, then resealed.
	obs = f.want
	obs[280] = 8
	repair_reseal(&obs)
	repair_expect(t, f, "run id patched", obs, .Reject)

	// Revision bounds. Zero, equal, future and the maximum.
	for rev in ([]u64{0, 9, 10, 4096}) {
		obs, ok = encode_receipt({binding = f.binding, revision = rev, chain = repair_array(3), run_id = 7})
		testing.expect(t, ok)
		repair_expect(t, f, fmt.tprintf("revision %d", rev), obs, .Reject)
	}
	obs = f.want
	obs[240] = 0
	repair_reseal(&obs)
	repair_expect(t, f, "revision patched to zero", obs, .Reject)

	// Same revision with a divergent chain.
	obs, ok = encode_receipt({binding = f.binding, revision = 9, chain = repair_array(4), run_id = 7})
	testing.expect(t, ok)
	repair_expect(t, f, "same revision divergent", obs, .Reject)

	// A terminal record on a strict prefix revision is never a prefix.
	term := rs.Terminal{identity = f.header.identity, revision = 3, cause = .Succeeded}
	obs, ok = encode_receipt({binding = f.binding, revision = 3, chain = repair_array(3), run_id = 7, terminal = term})
	testing.expect(t, ok)
	repair_expect(t, f, "false terminal", obs, .Reject)
	obs, ok = encode_receipt({binding = f.binding, revision = 3, chain = repair_array(3), run_id = 7})
	testing.expect(t, ok)
	obs[288 + 80] = 1
	repair_reseal(&obs)
	repair_expect(t, f, "terminal cause without record", obs, .Reject)

	// Wrong prefix. Canonical, equal binding and run, zero terminal and a
	// lower revision reach the journal check, which cannot confirm it.
	obs, ok = encode_receipt({binding = f.binding, revision = 3, chain = repair_array(3), run_id = 7})
	testing.expect(t, ok)
	repair_expect(t, f, "wrong prefix", obs, .Reject)
	obs, ok = encode_receipt({binding = f.binding, revision = 1, run_id = 7})
	testing.expect(t, ok)
	repair_expect(t, f, "wrong prefix with zero chain", obs, .Reject)
}

@(test)
receipt_classifier_malformed_bytes :: proc(t: ^testing.T) {
	f := repair_fixture(t)
	defer repair_release(f)
	// Truncated observation, zero padded as the reader leaves it.
	for cut in ([]int{0, 8, 100, 733, RECEIPT_BYTES - 1}) {
		obs := f.want
		for i in cut ..< RECEIPT_BYTES {obs[i] = 0}
		repair_expect(t, f, fmt.tprintf("truncated at %d", cut), obs, .Reject)
	}
	// A single flipped bit anywhere fails the checksum or the canonical form.
	for i in 0 ..< RECEIPT_BYTES {
		obs := f.want
		obs[i] ~= 1
		w := f.want
		testing.expectf(t, classify_receipt(f.s, w[:], obs, false) == .Reject, "flipped byte %d", i)
	}
	// A short expected projection never matches, even byte for byte.
	w := f.want
	testing.expect(t, classify_receipt(f.s, w[:RECEIPT_BYTES - 1], f.want, false) != .Unchanged)
}

@(test)
receipt_ensure_requires_live_owner :: proc(t: ^testing.T) {
	testing.expect(t, ensure_receipt(nil) == .Invalid)
	f := repair_fixture(t)
	defer repair_release(f)
	testing.expect(t, !f.s.owner_live)
	testing.expect(t, ensure_receipt(f.s) == .Invalid)
	free(f.s.head)
	f.s.head = nil
	testing.expect(t, ensure_receipt(f.s) == .Invalid)
}
