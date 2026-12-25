#+test
package servicemanifest

import "core:mem"
import "core:testing"

// Slices handed out by helpers must outlive the helper, so they live in globals.
@(private = "file")
FIX_ALIAS := [1]string{"ls"}
@(private = "file")
FIX_CHILD := [1]string{"shared"}
@(private = "file")
FIX_RESERVED := [1]string{"web-collect"}
@(private = "file")
FIX_OPS: [1]External_Op

@(private = "file")
list_op :: proc() -> External_Op {
	return External_Op{kind = .Command, name = "list", input = "list_request", output = "list_result", scopes = {.Read}, aliases = FIX_ALIAS[:]}
}

@(private = "file")
Fixture :: struct {
	sources: [3]Source,
	pins:    [1]Pin,
	input:   Input,
}

// Package parent and local parent share one child.
@(private = "file")
make_fixture :: proc(f: ^Fixture, shared_content: string) {
	f.sources[0] = Source{key = "pkg", kind = .Package, id = "acme", version = "1.2.0", content = transmute([]byte)string("manifest"), children = FIX_CHILD[:]}
	f.sources[1] = Source{key = "local", kind = .Local, id = "local", version = "0.1.0", content = transmute([]byte)string("local"), children = FIX_CHILD[:]}
	f.sources[2] = Source{key = "shared", kind = .Package, id = "shared", version = "1.0.0", content = transmute([]byte)shared_content}
	FIX_OPS[0] = list_op()
	f.sources[2].ops = FIX_OPS[:]
	f.input = Input{platform = .Darwin, package_root = "pkg", local_root = "local", sources = f.sources[:], reserved = FIX_RESERVED[:]}
}

@(private = "file")
pins_for :: proc(f: ^Fixture, buf: []Pin) {
	for i in 0 ..< 2 {
		key := i == 0 ? "pkg" : "shared"
		s := f.sources[i == 0 ? 0 : 2]
		d, _ := source_digest_of(f.sources[:], key)
		buf[i] = Pin{key = key, kind = .Package, id = s.id, version = s.version, digest = d}
	}
	f.input.pins = buf[:2]
}

@(test)
builtin_rows_are_executable_and_ordered :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child")
	pins_for(&f, pins[:])
	c, err := compile(f.input)
	defer close(&c)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(c.rows), 3)
	want := [?]string{"noko.document.convert", "noko.document.detect", "shared/command/list"}
	for w, i in want {testing.expect_value(t, c.rows[i].id, w)}
	testing.expect_value(t, c.rows[0].availability, Availability.Executable)
	testing.expect_value(t, c.rows[1].availability, Availability.Executable)
	testing.expect_value(t, c.rows[2].availability, Availability.External_Handler_Missing)
	testing.expect_value(t, availability_reason(c.rows[2].availability), "external_handler_missing")
}

@(test)
darwin_only_connectors_report_platform :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child")
	pins_for(&f, pins[:])
	f.input.platform = .Linux
	c, err := compile(f.input)
	defer close(&c)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, c.rows[0].availability, Availability.Unsupported_Platform)
	testing.expect_value(t, availability_reason(c.rows[0].availability), "unsupported_platform")
}

@(test)
scopes_filter_and_narrow :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child")
	pins_for(&f, pins[:])
	c, _ := compile(f.input)
	defer close(&c)
	inspect, _ := profile_ceiling(PROFILE_INSPECT)
	reader, _ := profile_ceiling(PROFILE_READER)

	// Discover alone sees nothing that needs read.
	rows, err := discover(&c, inspect, {})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 0)
	delete(rows)

	rows, err = discover(&c, reader, {})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 3)
	delete(rows)

	// Narrowing to discover hides the read rows. Widening beyond the ceiling fails.
	rows, err = discover(&c, reader, Request{requested = {.Discover}, has_requested = true})
	testing.expect_value(t, len(rows), 0)
	delete(rows)
	_, err = discover(&c, inspect, Request{requested = {.Read}, has_requested = true})
	testing.expect_value(t, err, Error.Not_Granted)
	_, err = discover(&c, {.Read}, {})
	testing.expect_value(t, err, Error.Denied)

	rows, err = discover(&c, reader, Request{executable_only = true})
	testing.expect_value(t, len(rows), 2)
	delete(rows)

	// Exact ID, denied when the row is not covered.
	_, err = discover(&c, inspect, Request{id = "noko.document.detect"})
	testing.expect_value(t, err, Error.Denied)
	_, err = discover(&c, reader, Request{id = "noko.document.missing"})
	testing.expect_value(t, err, Error.Unknown_Id)
	rows, err = discover(&c, reader, Request{id = "shared/command/list"})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 1)
	delete(rows)
}

@(test)
connector_arguments_follow_the_catalog :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child")
	pins_for(&f, pins[:])
	c, _ := compile(f.input)
	defer close(&c)
	convert := c.rows[0]
	names: [8]string
	for a, i in convert.args {names[i] = a.name}
	want := [?]string{"authorize-read", "directory", "file", "policy", "max-input-kib", "max-output-kib", "output"}
	testing.expect_value(t, len(convert.args), len(want))
	for w, i in want {testing.expect_value(t, names[i], w)}
	detect := c.rows[1]
	testing.expect_value(t, len(detect.args), len(want) - 1)
	testing.expect_value(t, convert.args[4].min, u64(1))
	testing.expect(t, convert.args[4].max > 1)
	testing.expect_value(t, len(convert.args[3].choices), 2)
}

@(test)
selection_goes_stale_when_shared_child_changes :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child-a")
	pins_for(&f, pins[:])
	c, _ := compile(f.input)
	defer close(&c)
	reader, _ := profile_ceiling(PROFILE_READER)
	sel, err := select(&c, "noko.document.detect", reader)
	defer release(&sel)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, recheck(sel, &c, reader), Decision.Eligible)

	// Same size, different bytes, pins refreshed by the host.
	f2: Fixture
	pins2: [2]Pin
	make_fixture(&f2, "child-b")
	pins_for(&f2, pins2[:])
	c2, err2 := compile(f2.input)
	defer close(&c2)
	testing.expect_value(t, err2, Error.None)
	testing.expect_value(t, recheck(sel, &c2, reader), Decision.Stale)

	// Revoked read is denied before anything else.
	inspect, _ := profile_ceiling(PROFILE_INSPECT)
	testing.expect_value(t, recheck(sel, &c, inspect), Decision.Denied)

	// A different platform changes the revision.
	f.input.platform = .Linux
	c3, _ := compile(f.input)
	defer close(&c3)
	testing.expect_value(t, recheck(sel, &c3, reader), Decision.Stale)
}

@(test)
external_selection_is_never_eligible :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child")
	pins_for(&f, pins[:])
	c, _ := compile(f.input)
	defer close(&c)
	reader, _ := profile_ceiling(PROFILE_READER)
	sel, err := select(&c, "shared/command/list", reader)
	defer release(&sel)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, recheck(sel, &c, reader), Decision.External)
	_, err = select(&c, "shared/command/list", {.Discover})
	testing.expect_value(t, err, Error.Denied)
	_, err = select(&c, "unknown", reader)
	testing.expect_value(t, err, Error.Unknown_Id)
}

@(test)
decide_requires_every_condition :: proc(t: ^testing.T) {
	d: Digest
	d[0] = 1
	ok := Current{commitment = d, granted = {.Discover, .Read}, required = {.Read}, trusted = true, builtin = true, supported = true}
	testing.expect_value(t, decide(d, ok), Decision.Eligible)
	bad := ok
	bad.commitment[0] = 2
	testing.expect_value(t, decide(d, bad), Decision.Stale)
	bad = ok
	bad.granted = {.Discover}
	testing.expect_value(t, decide(d, bad), Decision.Denied)
	bad = ok
	bad.trusted = false
	testing.expect_value(t, decide(d, bad), Decision.Stale)
	bad = ok
	bad.builtin = false
	testing.expect_value(t, decide(d, bad), Decision.External)
	bad = ok
	bad.supported = false
	testing.expect_value(t, decide(d, bad), Decision.Unavailable)
}

@(test)
admission_rejects_before_effects :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child")
	pins_for(&f, pins[:])

	check :: proc(t: ^testing.T, in_: Input, want: Error, label: string) {
		c, err := compile(in_)
		defer close(&c)
		testing.expectf(t, err == want, "%s: got %v want %v", label, err, want)
		testing.expectf(t, len(c.rows) == 0 || err == .None, "%s: partial catalog", label)
	}

	// Wrong package digest.
	bad := f.input
	badpins := pins
	badpins[1].digest[0] ~= 0xff
	bad.pins = badpins[:]
	check(t, bad, .Pin_Mismatch, "digest")
	// Missing pin.
	bad = f.input
	bad.pins = pins[:1]
	check(t, bad, .Pin_Mismatch, "missing pin")
	// Foreign origin kind in the pin.
	badpins = pins
	badpins[0].kind = .Local
	bad.pins = badpins[:]
	check(t, bad, .Foreign_Origin, "foreign pin kind")
	// Reserved connector verb and the web-collect name.
	for name in ([?]string{"detect", "noko.document.convert", "web-collect", "kaiba-x"}) {
		srcs := f.sources
		op := list_op()
		op.name = name
		op.aliases = nil
		srcs[2].ops = {op}
		in_ := f.input
		in_.sources = srcs[:]
		d1, _ := source_digest_of(srcs[:], "pkg")
		d2, _ := source_digest_of(srcs[:], "shared")
		p := [2]Pin{{key = "pkg", kind = .Package, id = "acme", version = "1.2.0", digest = d1}, {key = "shared", kind = .Package, id = "shared", version = "1.0.0", digest = d2}}
		in_.pins = p[:]
		check(t, in_, .Reserved_Alias, name)
	}
	// Duplicate alias across parents.
	{
		srcs := f.sources
		op := list_op()
		op.aliases = {"x"}
		op2 := list_op()
		op2.name = "other"
		op2.aliases = {"x"}
		srcs[2].ops = {op, op2}
		in_ := f.input
		in_.sources = srcs[:]
		d1, _ := source_digest_of(srcs[:], "pkg")
		d2, _ := source_digest_of(srcs[:], "shared")
		p := [2]Pin{{key = "pkg", kind = .Package, id = "acme", version = "1.2.0", digest = d1}, {key = "shared", kind = .Package, id = "shared", version = "1.0.0", digest = d2}}
		in_.pins = p[:]
		check(t, in_, .Duplicate_Alias, "duplicate")
	}
	// Missing edge, cycle and unreachable source.
	{
		srcs := f.sources
		srcs[1].children = {"nowhere"}
		in_ := f.input
		in_.sources = srcs[:]
		in_.pins = pins[:]
		check(t, in_, .Missing_Edge, "missing edge")
		srcs = f.sources
		srcs[2].children = {"pkg"}
		in_.sources = srcs[:]
		check(t, in_, .Cycle, "cycle")
		srcs = f.sources
		srcs[0].children = nil
		srcs[1].children = nil
		in_.sources = srcs[:]
		check(t, in_, .Unreachable, "unreachable")
	}
	// A package parent may not reach local material.
	{
		srcs := f.sources
		srcs[0].children = {"local"}
		in_ := f.input
		in_.sources = srcs[:]
		in_.pins = pins[:]
		check(t, in_, .Foreign_Origin, "package reaches local")
	}
	// Empty scopes are refused instead of defaulted.
	{
		srcs := f.sources
		op := list_op()
		op.scopes = {}
		srcs[2].ops = {op}
		in_ := f.input
		in_.sources = srcs[:]
		d1, _ := source_digest_of(srcs[:], "pkg")
		d2, _ := source_digest_of(srcs[:], "shared")
		p := [2]Pin{{key = "pkg", kind = .Package, id = "acme", version = "1.2.0", digest = d1}, {key = "shared", kind = .Package, id = "shared", version = "1.0.0", digest = d2}}
		in_.pins = p[:]
		check(t, in_, .Bad_Input, "no scopes")
	}
}

@(test)
budgets_reject_one_over :: proc(t: ^testing.T) {
	srcs := make([]Source, MAX_SOURCES + 1)
	defer delete(srcs)
	in_ := Input{platform = .Darwin, sources = srcs}
	_, err := compile(in_)
	testing.expect_value(t, err, Error.Budget)
	big := make([]byte, MAX_TOTAL_BYTES + 1)
	defer delete(big)
	one := [1]Source{{key = "a", kind = .Package, id = "a", version = "1", content = big}}
	_, err = compile(Input{sources = one[:], package_root = "a", local_root = "a"})
	testing.expect_value(t, err, Error.Budget)
}

@(test)
every_allocation_failure_leaves_nothing :: proc(t: ^testing.T) {
	f: Fixture
	pins: [2]Pin
	make_fixture(&f, "child")
	pins_for(&f, pins[:])
	finished := false
	defer testing.expect(t, finished, "compile never succeeded within 200 allocations")
	for limit in 0 ..< 200 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fail: mem.Allocator
		counter := Counter{limit = limit, backing = mem.tracking_allocator(&track)}
		fail = mem.Allocator{procedure = counting_proc, data = &counter}
		c, err := compile(f.input, fail)
		if err == .None {
			close(&c)
			testing.expect_value(t, len(track.allocation_map), 0)
			mem.tracking_allocator_destroy(&track)
			finished = true
			break
		}
		testing.expect_value(t, len(c.rows), 0)
		testing.expectf(t, len(track.allocation_map) == 0, "leak at limit %d", limit)
		mem.tracking_allocator_destroy(&track)
	}
}

@(private = "file")
Counter :: struct {
	limit:   int,
	n:       int,
	backing: mem.Allocator,
}

@(private = "file")
counting_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Counter)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if c.n >= c.limit {return nil, .Out_Of_Memory}
		c.n += 1
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
profiles_and_scopes_are_closed :: proc(t: ^testing.T) {
	_, ok := profile_ceiling("admin")
	testing.expect(t, !ok)
	_, ok = parse_scope("write")
	testing.expect(t, !ok)
	s, ok2 := parse_scope("read")
	testing.expect(t, ok2 && s == .Read)
	testing.expect_value(t, scope_name(.Discover), "discover")
}
