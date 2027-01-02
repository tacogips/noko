#+build darwin
#+test
package cachecli

// The command against private stores under TMPDIR, with allocation refusals
// injected through the allocator of one invocation.

import cache "../cache"
import policy "../cachepolicy"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Long past, so a prune at the real clock expires every row seeded with it.
@(private = "file")
OLD_MS :: i64(1_700_000_000_000)

@(private = "file")
EVERY :: -1

// Refuses the ordinal-th allocation made by procedure, any procedure when it is
// empty, or all of them for EVERY. site names the procedure that was refused.
@(private = "file")
Refusal :: struct {
	inner:     mem.Allocator,
	procedure: string,
	ordinal:   int,
	seen:      int,
	fired:     bool,
	site:      string,
}

@(private = "file")
refusal_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if r.procedure == "" || r.procedure == loc.procedure {
			r.seen += 1
			if r.ordinal == EVERY || r.seen == r.ordinal {
				r.fired, r.site = true, loc.procedure
				return nil, .Out_Of_Memory
			}
		}
	}
	return r.inner.procedure(r.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
Outcome :: struct {
	status: int,
	output: string,
}

// The filesystem and store steps of the fixtures, replaced whole by the
// recording fake. No step runs on a path that child did not build.
@(private = "file")
Host :: struct {
	tmpdir:    proc(h: ^Host) -> string,
	mkdtemp:   proc(h: ^Host, template: [^]u8) -> bool,
	write:     proc(t: ^testing.T, h: ^Host, path: cstring, text: string) -> bool,
	seed:      proc(t: ^testing.T, h: ^Host, root: string, now: i64, protected: string, keys: []string) -> bool,
	allocator: mem.Allocator, // holds every path
}

@(private = "file")
TEMPLATE :: "/cachecli.XXXXXX"

// A private directory below TMPDIR, left for the operator. Nothing is made
// without a TMPDIR, and no path is handed out unless it was held whole.
@(private = "file")
private_folder :: proc(h: ^Host) -> (path: string, ok: bool) {
	base := h.tmpdir(h)
	template: [1024]u8
	if base == "" || base[0] != '/' || len(base) + len(TEMPLATE) >= len(template) {return}
	at := copy(template[:], base)
	copy(template[at:], TEMPLATE)
	if !h.mkdtemp(h, raw_data(template[:])) {return}
	made := string(cstring(raw_data(template[:])))
	held, err := strings.clone(made, h.allocator)
	if err != nil || held == "" || len(held) != len(made) {return}
	return held, true
}

// parent/name for one plain component below an absolute parent, or nothing: a
// lost join would leave the suffix alone and name a path at the root.
@(private = "file")
child :: proc(h: ^Host, parent, name: string) -> (path: string, ok: bool) {
	if len(parent) < 2 || parent[0] != '/' || strings.index_byte(parent, 0) >= 0 {return}
	if name == "" || name == "." || name == ".." || strings.index_byte(name, '/') >= 0 || strings.index_byte(name, 0) >= 0 {return}
	joined, err := strings.concatenate({parent, "/", name}, h.allocator)
	if err != nil || len(joined) != len(parent) + 1 + len(name) {return}
	return joined, true
}

@(private = "file")
c_path :: proc(h: ^Host, path: string) -> (held: cstring, ok: bool) {
	text, err := strings.clone_to_cstring(path, h.allocator)
	if err != nil || text == nil || len(string(text)) != len(path) || path == "" {return}
	return text, true
}

@(private = "file")
write_file :: proc(t: ^testing.T, h: ^Host, path, text: string) -> bool {
	held := c_path(h, path) or_return
	return h.write(t, h, held, text)
}

@(private = "file")
real_tmpdir :: proc(h: ^Host) -> string {
	base := posix.getenv("TMPDIR")
	return "" if base == nil else string(base)
}

@(private = "file")
real_mkdtemp :: proc(h: ^Host, template: [^]u8) -> bool {
	return posix.mkdtemp(template) != nil
}

@(private = "file")
real_write :: proc(t: ^testing.T, h: ^Host, path: cstring, text: string) -> bool {
	fd := posix.open(path, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {
		return false
	}
	wrote := write_all(i32(fd), text)
	closed := posix.close(fd) == .OK
	return testing.expect(t, wrote && closed)
}

@(private = "file")
real_seed :: proc(t: ^testing.T, h: ^Host, root: string, now: i64, protected: string, keys: []string) -> bool {
	rows, unheld := make([]cache.Put, len(keys), context.temp_allocator)
	if !testing.expect(t, unheld == nil && len(rows) == len(keys)) {
		return false
	}
	for key, i in keys {
		rows[i] = {key = key, fetched_at = policy.format_ms(now, context.temp_allocator), payload = `{"value":1}`, protect = key == protected}
	}
	result, err := cache.put({root = root}, "c", "s", rows, now)
	if !testing.expect_value(t, err, cache.Error.None) {
		return false
	}
	cache.destroy_result(&result)
	return true
}

@(private = "file")
real_host :: proc() -> Host {
	return {real_tmpdir, real_mkdtemp, real_write, real_seed, context.temp_allocator}
}

// The named root, the application root and its default store of one case.
@(private = "file")
Case_Stores :: struct {
	explicit, home, default_root: string,
}

// Every path is built before the first store is written.
@(private = "file")
case_stores :: proc(t: ^testing.T, h: ^Host, scratch: string, index: int) -> (stores: Case_Stores, ok: bool) {
	name: [32]u8
	explicit := child(h, scratch, fmt.bprintf(name[:], "explicit%d", index)) or_return
	home := child(h, scratch, fmt.bprintf(name[:], "app%d", index)) or_return
	default_root := child(h, home, "cache") or_return
	h.seed(t, h, explicit, OLD_MS, "", {"a"}) or_return
	h.seed(t, h, default_root, OLD_MS, "", {"a"}) or_return
	return {explicit, home, default_root}, true
}

// Records instead of touching the disk; base is what it answers for TMPDIR.
@(private = "file")
Fake :: struct {
	using host:           Host,
	base:                 string,
	makes, seeds, writes: int,
	outside:              bool,
}

@(private = "file")
FAKE_PRIVATE :: "/fake-tmp" + TEMPLATE

@(private = "file")
fake_tmpdir :: proc(h: ^Host) -> string {
	return (^Fake)(h).base
}

@(private = "file")
fake_mkdtemp :: proc(h: ^Host, template: [^]u8) -> bool {
	(^Fake)(h).makes += 1
	return true
}

@(private = "file")
fake_write :: proc(t: ^testing.T, h: ^Host, path: cstring, text: string) -> bool {
	f := (^Fake)(h)
	f.writes += 1
	f.outside |= !strings.has_prefix(string(path), FAKE_PRIVATE + "/")
	return true
}

@(private = "file")
fake_seed :: proc(t: ^testing.T, h: ^Host, root: string, now: i64, protected: string, keys: []string) -> bool {
	f := (^Fake)(h)
	f.seeds += 1
	f.outside |= !strings.has_prefix(root, FAKE_PRIVATE + "/")
	return true
}

@(private = "file")
fake_host :: proc(base: string, allocator: mem.Allocator) -> Fake {
	return {host = {fake_tmpdir, fake_mkdtemp, fake_write, fake_seed, allocator}, base = base}
}

// The preparation of a case with one of its four path allocations refused: the
// clone after mkdtemp, then the named, home and default joins. Later requests
// succeed, and nothing is seeded or written.
@(private = "file")
unsafe_fixture_paths_are_refused :: proc(t: ^testing.T) {
	for ordinal in 1 ..= 5 {
		refusal := Refusal{inner = context.temp_allocator, ordinal = ordinal}
		fake := fake_host("/fake-tmp", {refusal_proc, &refusal})
		scratch, made := private_folder(&fake)
		stores: Case_Stores
		prepared: bool
		if made {stores, prepared = case_stores(t, &fake, scratch, 0)}
		testing.expect_value(t, refusal.fired, ordinal <= 4)
		testing.expect_value(t, made, ordinal != 1)
		testing.expect_value(t, prepared, ordinal == 5)
		testing.expect_value(t, fake.makes, 1)
		testing.expect_value(t, fake.seeds, 2 if ordinal == 5 else 0)
		testing.expect_value(t, fake.writes, 0)
		testing.expect(t, !fake.outside)
		if ordinal == 5 {
			testing.expect_value(t, stores.default_root, FAKE_PRIVATE + "/app0/cache")
		}
	}
	for base in ([]string{"", "relative"}) {
		fake := fake_host(base, context.temp_allocator)
		_, made := private_folder(&fake)
		testing.expect(t, !made)
		testing.expect_value(t, fake.makes, 0)
	}
	fake := fake_host("/fake-tmp", context.temp_allocator)
	for bad in ([][2]string{{"", "a"}, {"/", "a"}, {FAKE_PRIVATE, ""}, {FAKE_PRIVATE, ".."}, {FAKE_PRIVATE, "a/b"}}) {
		path, ok := child(&fake, bad[0], bad[1])
		testing.expect(t, !ok && path == "")
	}
	testing.expect(t, !write_file(t, &fake, "", "x"))
	testing.expect_value(t, fake.writes, 0)
}

// Procedures that only run while a result is encoded. cache.put encodes into its
// own arena, which the refusal never sees procedure by procedure, so one of
// these reaching it belongs to the encoding after the commit.
@(private = "file")
ENCODING := [?]string{"encode_result", "encode_sorted_stats", "field_string", "field_int", "field_bool", "write_entry", "write_stats", "write_string", "write_int"}

@(private = "file")
encoding_site :: proc(site: string) -> bool {
	for name in ENCODING {
		if site == name {return true}
	}
	return false
}

// The next exchange revision of a store, which shows how many writes it took.
// It writes a row, so the store is not used again.
@(private = "file")
sequence_mark :: proc(t: ^testing.T, root: string, now: i64) -> string {
	row := cache.Put{key = "mark", fetched_at = policy.format_ms(now, context.temp_allocator), payload = `0`}
	revision, err := cache.exchange({root = root}, "c", "s", row, nil, now)
	testing.expect_value(t, err, cache.Error.None)
	return strings.clone(string(revision[:]), context.temp_allocator)
}

// Runs one command in scratch with its output captured. refusal may be nil.
@(private = "file")
invoke :: proc(t: ^testing.T, scratch, app_root: string, args: []string, refusal: ^Refusal, input: i32 = 0, reconciles: ^int = nil) -> Outcome {
	h := real_host()
	out_path, out_joined := child(&h, scratch, "out")
	err_path, err_joined := child(&h, scratch, "err")
	out_held, out_converted := c_path(&h, out_path)
	err_held, err_converted := c_path(&h, err_path)
	if !testing.expect(t, out_joined && err_joined && out_converted && err_converted) {
		return {status = -1}
	}
	flags := posix.O_Flags{.RDWR, .CREAT, .TRUNC, .CLOEXEC}
	mode := transmute(posix.mode_t)u16(0o600)
	out := posix.open(out_held, flags, mode)
	if !testing.expect(t, out >= 0) {
		return {status = -1}
	}
	defer posix.close(out)
	err := posix.open(err_held, flags, mode)
	if !testing.expect(t, err >= 0) {
		return {status = -1}
	}
	defer posix.close(err)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	defer if refusal != nil {
		refusal.inner = {}
	}
	allocator := mem.dynamic_arena_allocator(&arena)
	if refusal != nil {
		refusal.inner = allocator
		allocator = {refusal_proc, refusal}
	}
	status := run_in(args, Streams{input, i32(out), i32(err)}, app_root, allocator, reconciles)
	testing.expect(t, posix.lseek(out, 0, .SET) == 0)
	context.allocator = context.temp_allocator
	text, read := read_all(out)
	testing.expect(t, read)
	return {status, text}
}

// Status, payload, revision and protection of each key, without touching.
@(private = "file")
rows_of :: proc(t: ^testing.T, root: string, now: i64, keys: ..string) -> string {
	result, err := cache.get({root = root}, "c", "s", keys, now, touch = false)
	if !testing.expect_value(t, err, cache.Error.None) {
		return ""
	}
	defer cache.destroy_result(&result)
	b := strings.builder_make(context.temp_allocator)
	for item in result.results {
		fmt.sbprintf(&b, "%s:%s:%s:%s:%v;", item.key, item.status, item.entry.payload, item.entry.revision, item.entry.protect)
	}
	return strings.to_string(b)
}

@(private = "file")
revision_of :: proc(t: ^testing.T, root: string, now: i64, key: string) -> string {
	result, err := cache.get({root = root}, "c", "s", {key}, now, touch = false)
	if !testing.expect(t, err == .None && len(result.results) == 1) {
		return ""
	}
	defer cache.destroy_result(&result)
	return strings.clone(result.results[0].entry.revision, context.temp_allocator)
}

// An option or the default root that could not be stored never turns a command
// against one store into a command against another.
@(test)
a_lost_option_reaches_no_store :: proc(t: ^testing.T) {
	unsafe_fixture_paths_are_refused(t)
	h := real_host()
	scratch, made := private_folder(&h)
	if !testing.expect(t, made, "TMPDIR names private scratch") {
		return
	}
	payload, payload_joined := child(&h, scratch, "payload.json")
	references, references_joined := child(&h, scratch, "references.json")
	if !testing.expect(t, payload_joined && references_joined) || !write_file(t, &h, payload, `1`) || !write_file(t, &h, references, `[]`) {
		return
	}
	now := policy.format_ms(now_ms(), context.temp_allocator)

	// Replaced by each case's own stores.
	ROOT :: "ROOT"
	OTHER :: "OTHER"
	Case :: struct {
		args:      []string,
		procedure: string,
		refusals:  int, // at least this many sites must fire
	}
	cases := []Case {
		{{"prune", "c", "--cache-root", ROOT}, "parse", 1},
		{{"prune", "c", "--cache-root", OTHER, "--cache-root", ROOT}, "parse", 1},
		// Seven options grow the table after its first allocation.
		{{"put", "c", "--cache-root", ROOT, "--output", "json", "--scope", "s", "--key", "k", "--fetched-at", now, "--payload-file", payload, "--references-file", references}, "parse", 2},
		{{"prune", "c"}, "dispatch", 1},
	}
	// Each case on fresh stores. The healthy run that ends a case prunes or
	// writes one of them, so they are not shared.
	for item, index in cases {
		stores, prepared := case_stores(t, &h, scratch, index)
		if !testing.expect(t, prepared) {
			return
		}
		explicit, home, default_root := stores.explicit, stores.home, stores.default_root
		explicit_before := rows_of(t, explicit, OLD_MS, "a")
		default_before := rows_of(t, default_root, OLD_MS, "a")
		// A twin of the case's stores says what the unfaulted command prints.
		twin, twinned := case_stores(t, &h, scratch, len(cases) + index)
		args, unheld := make([]string, len(item.args), context.temp_allocator)
		twin_args, twin_unheld := make([]string, len(item.args), context.temp_allocator)
		if !testing.expect(t, twinned && unheld == nil && twin_unheld == nil && len(args) == len(item.args) && len(twin_args) == len(item.args)) {
			return
		}
		for arg, i in item.args {
			args[i] = explicit if arg == ROOT else default_root if arg == OTHER else arg
			twin_args[i] = twin.explicit if arg == ROOT else twin.default_root if arg == OTHER else arg
		}
		expected := invoke(t, scratch, twin.home, twin_args, nil)
		testing.expect_value(t, expected.status, 0)
		refused := 0
		reached := false
		for ordinal in 1 ..< 100 {
			refusal := Refusal{procedure = item.procedure, ordinal = ordinal}
			got := invoke(t, scratch, home, args, &refusal)
			testing.expect(t, refusal.inner.data == nil && refusal.inner.procedure == nil)
			if !refusal.fired {
				testing.expect_value(t, got.status, 0)
				testing.expect_value(t, got.output, expected.output)
				reached = got.status == 0 && got.output == expected.output
				break
			}
			refused += 1
			if !testing.expect_value(t, got.status, 1) {
				break
			}
			testing.expect_value(t, got.output, "")
			testing.expect_value(t, rows_of(t, explicit, OLD_MS, "a"), explicit_before)
			testing.expect_value(t, rows_of(t, default_root, OLD_MS, "a"), default_before)
		}
		testing.expectf(t, refused >= item.refusals, "%v fired %d times", args, refused)
		testing.expectf(t, reached, "%v never ran without a fault", args)
		testing.expect_value(t, rows_of(t, explicit, OLD_MS, "a"), rows_of(t, twin.explicit, OLD_MS, "a"))
		testing.expect_value(t, rows_of(t, default_root, OLD_MS, "a"), rows_of(t, twin.default_root, OLD_MS, "a"))
	}

	// Healthy controls: the named root, the last of two, and the default.
	healthy, named := child(&h, scratch, "named")
	home, homed := child(&h, scratch, "home")
	default_root, defaulted := child(&h, home, "cache")
	if !testing.expect(t, named && homed && defaulted) || !h.seed(t, &h, healthy, OLD_MS, "", {"a"}) || !h.seed(t, &h, default_root, OLD_MS, "", {"a"}) {
		return
	}
	default_before := rows_of(t, default_root, OLD_MS, "a")
	got := invoke(t, scratch, home, {"prune", "c", "--cache-root", default_root, "--cache-root", healthy}, nil)
	testing.expect_value(t, got.status, 0)
	testing.expect(t, strings.has_prefix(rows_of(t, healthy, OLD_MS, "a"), "a:miss:"))
	testing.expect_value(t, rows_of(t, default_root, OLD_MS, "a"), default_before)
	got = invoke(t, scratch, home, {"prune", "c"}, nil)
	testing.expect_value(t, got.status, 0)
	testing.expect(t, strings.has_prefix(rows_of(t, default_root, OLD_MS, "a"), "a:miss:"))
}

// Procedures that run only before the store call or inside its transaction, so a
// refusal in one of them leaves the store as it was.
@(private = "file")
BEFORE_COMMIT := [?]string{"read_all", "parse_value", "parse_string", "parse_number", "decode_puts", "decode_references", "sorted_members", "write_canonical"}

@(private = "file")
Document_Case :: enum {
	Two_Entries,
	Sole_Reference,
	Nested_Payload,
}

// A document that lost a part to a failed allocation is never stored.
@(test)
an_incomplete_document_is_never_stored :: proc(t: ^testing.T) {
	h := real_host()
	scratch, made := private_folder(&h)
	if !testing.expect(t, made, "TMPDIR names private scratch") {
		return
	}
	now := now_ms()
	stamp := policy.format_ms(now, context.temp_allocator)
	for kind in Document_Case {
		name: [64]u8
		document_path, joined := child(&h, scratch, fmt.bprintf(name[:], "%v.json", kind))
		if !testing.expect(t, joined) {
			return
		}
		stores := 0
		prepare :: proc(t: ^testing.T, h: ^Host, scratch: string, kind: Document_Case, stores: ^int, now: i64) -> (root: string, ok: bool) {
			stores^ += 1
			name: [64]u8
			path := child(h, scratch, fmt.bprintf(name[:], "%v-%d", kind, stores^)) or_return
			// The reference case starts with a protected and an unprotected row.
			if kind == .Sole_Reference {
				h.seed(t, h, path, now, "a", {"a", "b"}) or_return
			} else {
				h.seed(t, h, path, now, "", {"seed"}) or_return
			}
			return path, true
		}
		root, prepared := prepare(t, &h, scratch, kind, &stores, now)
		twin, twinned := prepare(t, &h, scratch, kind, &stores, now)
		if !testing.expect(t, prepared && twinned) {
			return
		}
		args: []string
		written := false
		switch kind {
		case .Two_Entries:
			written = write_file(t, &h, document_path, fmt.tprintf(`[{{"key":"a","fetchedAt":"%s","payload":1}},{{"key":"b","fetchedAt":"%s","payload":2}}]`, stamp, stamp))
			args = {"put", "c", "--scope", "s", "--entries-file", document_path, "--cache-root", ""}
		case .Sole_Reference:
			written = write_file(t, &h, document_path, fmt.tprintf(`[{{"key":"b","revision":"%s"}}]`, revision_of(t, root, now, "b")))
			args = {"reconcile", "c", "--scope", "s", "--references-file", document_path, "--cache-root", ""}
		case .Nested_Payload:
			written = write_file(t, &h, document_path, `{"outer":{"y":2,"x":[1,{"deep":"é"}]}}`)
			args = {"put", "c", "--scope", "s", "--key", "a", "--fetched-at", stamp, "--payload-file", document_path, "--cache-root", ""}
		}
		if !written {
			return
		}
		args[len(args) - 1] = twin
		expected := invoke(t, scratch, "", args, nil)
		testing.expect_value(t, expected.status, 0)
		complete := rows_of(t, twin, now, "a", "b")
		before := rows_of(t, root, now, "a", "b")
		testing.expectf(t, before != complete, "%v changes nothing", kind)

		early, late_encoding, late_newline := 0, 0, 0
		reached := false
		for ordinal in 1 ..< 10_000 {
			args[len(args) - 1] = root
			refusal := Refusal{ordinal = ordinal}
			reconciles := 0
			got := invoke(t, scratch, "", args, &refusal, reconciles = &reconciles)
			testing.expect(t, refusal.inner.data == nil && refusal.inner.procedure == nil)
			if !refusal.fired {
				testing.expect_value(t, got.status, 0)
				testing.expect_value(t, got.output, expected.output)
				testing.expect_value(t, rows_of(t, root, now, "a", "b"), complete)
				reached = got.status == 0 && got.output == expected.output
				break
			}
			after := rows_of(t, root, now, "a", "b")
			early_site := false
			for site in BEFORE_COMMIT {
				early_site |= refusal.site == site
			}
			early += 1 if early_site else 0
			if !testing.expectf(t, got.status == 1 && got.output == "" && (after == before || (!early_site && after == complete)), "%v refusal %d in %s: status %d, rows %s", kind, ordinal, refusal.site, got.status, after) {
				break
			}
			// A refusal after the commit leaves a mutated store: compare it with a
			// fresh twin that ran once, then start over.
			if after != before {
				encoded := encoding_site(refusal.site)
				// The one allocation run_in makes for a command is its output line.
				newline := refusal.site == "run_in"
				late_encoding += 1 if encoded else 0
				late_newline += 1 if newline else 0
				fresh, freshened := prepare(t, &h, scratch, kind, &stores, now)
				if !testing.expect(t, freshened) {
					return
				}
				args[len(args) - 1] = fresh
				healthy := invoke(t, scratch, "", args, nil)
				testing.expect_value(t, healthy.status, 0)
				testing.expect_value(t, healthy.output, expected.output)
				testing.expect_value(t, rows_of(t, fresh, now, "a", "b"), after)
				// A retry would have taken another sequence.
				// Reconcile takes none, so its calls are counted. A second one on the
				// twin changes nothing that can be read and still counts two.
				if kind == .Sole_Reference {
					testing.expect_value(t, reconciles, 1)
					calls := 0
					for _ in 0 ..< 2 {
						again := invoke(t, scratch, "", args, nil, reconciles = &calls)
						testing.expect_value(t, again.status, 0)
					}
					testing.expect_value(t, calls, 2)
					testing.expect_value(t, rows_of(t, fresh, now, "a", "b"), after)
				}
				testing.expect_value(t, sequence_mark(t, root, now), sequence_mark(t, fresh, now))
				root, prepared = prepare(t, &h, scratch, kind, &stores, now)
				if !testing.expect(t, prepared) {
					return
				}
				before = rows_of(t, root, now, "a", "b")
			}
		}
		testing.expectf(t, early > 0, "%v refused nothing while the document was read", kind)
		testing.expectf(t, reached, "%v never ran without a fault", kind)
		testing.expectf(t, late_encoding > 0, "%v refused nothing while the result was encoded", kind)
		testing.expectf(t, late_newline > 0, "%v refused nothing while the output line was made", kind)
	}
}

@(private = "file")
Scripted :: struct {
	data:  string,
	at:    int,
	calls: int,
	fail:  posix.Errno,
}

// Read by one test only.
@(private = "file")
scripted: Scripted

// Interrupted first, then one byte at a time; fail replaces the interruption.
@(private = "file")
scripted_read :: proc "c" (fd: posix.FD, buffer: [^]byte, count: c.size_t) -> c.ssize_t {
	scripted.calls += 1
	if scripted.calls == 1 {
		posix.errno(scripted.fail)
		return -1
	}
	if scripted.at >= len(scripted.data) || count == 0 {
		return 0
	}
	buffer[0] = scripted.data[scripted.at]
	scripted.at += 1
	return 1
}

@(private = "file")
piped :: proc(t: ^testing.T, text: string) -> posix.FD {
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {
		return -1
	}
	// Smaller than the pipe buffer, so no reader is needed yet.
	testing.expect(t, write_all(i32(ends[1]), text))
	testing.expect(t, posix.close(ends[1]) == .OK)
	return ends[0]
}

@(test)
standard_input_is_read_to_its_end :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	scripted = {data = `[1,2]`, fail = .EINTR}
	text, ok := read_all(0, scripted_read)
	testing.expect(t, ok && text == `[1,2]`)
	testing.expect_value(t, scripted.calls, 7)
	scripted = {data = `[1,2]`, fail = .EIO}
	_, ok = read_all(0, scripted_read)
	testing.expect(t, !ok)

	h := real_host()
	scratch, made := private_folder(&h)
	if !testing.expect(t, made, "TMPDIR names private scratch") {
		return
	}
	root, joined := child(&h, scratch, "store")
	now := now_ms()
	if !testing.expect(t, joined) || !h.seed(t, &h, root, now, "a", {"a"}) {
		return
	}
	before := rows_of(t, root, now, "a")
	args := []string{"reconcile", "c", "--scope", "s", "--references-file", "-", "--cache-root", root}

	short := piped(t, `[{"key":`)
	got := invoke(t, scratch, "", args, nil, i32(short))
	testing.expect_value(t, got.status, 2)
	testing.expect_value(t, rows_of(t, root, now, "a"), before)
	// Borrowed: the command leaves it open.
	testing.expect(t, posix.fcntl(short, .GETFD) != -1)
	testing.expect(t, posix.close(short) == .OK)

	empty := piped(t, `[]`)
	got = invoke(t, scratch, "", args, nil, i32(empty))
	testing.expect_value(t, got.status, 0)
	testing.expect(t, strings.contains(got.output, `"status":"released"`))
	testing.expect(t, strings.has_suffix(rows_of(t, root, now, "a"), ":false;"))
	testing.expect(t, posix.close(empty) == .OK)
}

// put, get, protect and delete build their one argument in fixed storage.
@(test)
single_entry_verbs_allocate_no_argument_list :: proc(t: ^testing.T) {
	h := real_host()
	scratch, made := private_folder(&h)
	if !testing.expect(t, made, "TMPDIR names private scratch") {
		return
	}
	root, joined := child(&h, scratch, "store")
	payload, payload_joined := child(&h, scratch, "payload.json")
	now := now_ms()
	if !testing.expect(t, joined && payload_joined) || !h.seed(t, &h, root, now, "", {"b"}) || !write_file(t, &h, payload, `{"value":7}`) {
		return
	}
	other := rows_of(t, root, now, "b")

	verb :: proc(t: ^testing.T, scratch: string, args: []string) -> string {
		refusal := Refusal{procedure = "dispatch", ordinal = EVERY}
		got := invoke(t, scratch, "", args, &refusal)
		testing.expect(t, refusal.inner.data == nil && refusal.inner.procedure == nil)
		testing.expectf(t, got.status == 0 && refusal.seen == 0, "%v: status %d, %d allocations", args, got.status, refusal.seen)
		return got.output
	}
	_ = verb(t, scratch, {"put", "c", "--cache-root", root, "--scope", "s", "--key", "a", "--fetched-at", policy.format_ms(now, context.temp_allocator), "--payload-file", payload})
	testing.expect(t, strings.has_prefix(rows_of(t, root, now, "a"), `a:hit:{"value":7}:`))
	read := verb(t, scratch, {"get", "c", "--cache-root", root, "--scope", "s", "--key", "a"})
	testing.expect(t, strings.has_prefix(read, `{"results":[{"key":"a","status":"hit"`))
	testing.expect_value(t, strings.count(read, `"status":`), 1)
	revision := revision_of(t, root, now, "a")
	_ = verb(t, scratch, {"protect", "c", "--cache-root", root, "--scope", "s", "--key", "a", "--expected-revision", revision})
	testing.expect(t, strings.has_suffix(rows_of(t, root, now, "a"), ":true;"))
	testing.expect_value(t, rows_of(t, root, now, "b"), other)
	_ = verb(t, scratch, {"delete", "c", "--cache-root", root, "--scope", "s", "--key", "a", "--expected-revision", revision})
	testing.expect(t, strings.has_prefix(rows_of(t, root, now, "a"), "a:miss:"))
	testing.expect_value(t, rows_of(t, root, now, "b"), other)
}
