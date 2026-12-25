#+test
package configadmin

import "core:testing"

// The checked choices handed to the patch decision by these tests.
@(private = "file")
TEST_CHOICES := [2]Choice{{DEFAULT_VENDOR, "fake-claude-default", true}, {VENDOR_OPENAI, "fake-openai", false}}

// The boundary vectors of proofs/Configadmin.lean against the production gate.
@(test)
gate_vectors :: proc(t: ^testing.T) {
	Vector :: struct {
		g:       Gate,
		outcome: Outcome,
		next:    u64,
	}
	vectors := []Vector {
		{{true, true, true, 1, 1, true, true}, .Admit, 2},
		{{true, true, true, 0, 1, true, true}, .Conflict, 1},
		{{true, true, true, 2147483646, 2147483646, true, true}, .Admit, 2147483647},
		{{true, true, true, 2147483647, 2147483647, true, true}, .Exhausted, 2147483647},
		{{true, false, true, 1, 1, true, true}, .Denied, 1},
		{{true, true, false, 1, 1, true, true}, .Conflict, 1},
		{{true, true, true, 1, 1, false, true}, .Conflict, 1},
		{{true, true, true, 1, 1, true, false}, .Invalid, 1},
	}
	for v in vectors {
		outcome, next := gate(v.g)
		testing.expect_value(t, outcome, v.outcome)
		testing.expect_value(t, next, v.next)
	}
}

@(test)
record_round_trip_is_canonical :: proc(t: ^testing.T) {
	rec: Record
	g := Grant{kind = .Event, name = "p", identity = "i", workflow = "w", source_identity = "s"}
	req := Request{kind = .Event, identity = "i", binding_source = "e", binding_workflow = "w"}
	req.event = Event{binding_id = "b", source_id = "e", kind = "cron", schedule = "* * * * *", mapped = true, mirror = .True}
	testing.expect_value(t, apply(&rec, &req, &g, "/d", TEST_CHOICES[:]), Outcome.Admit)
	first: [MAX_RECORD_BYTES]u8
	n, ok := encode(&rec, first[:])
	testing.expect(t, ok)
	again: Record
	testing.expect(t, decode(string(first[:n]), &again))
	testing.expect_value(t, again.instance_count, 1)
	testing.expect_value(t, again.instances[0].events[0].schedule, "* * * * *")
	testing.expect_value(t, again.instances[0].events[0].mirror, Tri.True)
	for bad in ([]string{"", "1:2", "1:1", "01:1", "1:10:", "x", "1:10:0:0:0:0:1:01:0", "1:10:0:0:0:0:0:0:1:01:0", "1:10:0:0:0:0:0:1:02:00"}) {
		testing.expectf(t, !record_ok(bad), "%q", bad)
	}
	testing.expect(t, !record_ok(string(first[:n - 1])))
	// Version 1, six unset fields, no directories, no instances.
	empty: Record
	blank: [MAX_RECORD_BYTES]u8
	size, fits := encode(&empty, blank[:])
	testing.expect(t, fits)
	testing.expect_value(t, string(blank[:size]), "1:10:0:0:0:0:0:1:01:0")
	testing.expect(t, record_ok("1:10:0:0:0:0:0:1:01:0"))
}

@(test)
patches_validate_and_preserve :: proc(t: ^testing.T) {
	rec: Record
	g := Grant{kind = .Assistant, name = "p"}
	empty := Request{kind = .Assistant}
	testing.expect_value(t, apply(&rec, &empty, &g, "/d", TEST_CHOICES[:]), Outcome.Invalid)
	blank := Request{kind = .Assistant, assistance = "  "}
	testing.expect_value(t, apply(&rec, &blank, &g, "/d", TEST_CHOICES[:]), Outcome.Invalid)
	mismatch := Request{kind = .Assistant, vendor = "openai"}
	testing.expect_value(t, apply(&rec, &mismatch, &g, "/d", TEST_CHOICES[:]), Outcome.Invalid)
	// The unsaved pair is the default choice, or the default vendor without one.
	vendor, model := effective_model(&rec, TEST_CHOICES[:])
	testing.expect(t, vendor == DEFAULT_VENDOR && model == "fake-claude-default")
	vendor, model = effective_model(&rec, TEST_CHOICES[1:])
	testing.expect(t, vendor == DEFAULT_VENDOR && model == "")
	pair := Request{kind = .Assistant, vendor = "openai", model = "fake-openai"}
	testing.expect_value(t, apply(&rec, &pair, &g, "/d", TEST_CHOICES[:]), Outcome.Admit)

	for port in ([]i64{0, -1, 65536, 4294967297}) {
		req := Request{kind = .Http, port = port}
		testing.expect_value(t, apply(&rec, &req, &g, "/d", TEST_CHOICES[:]), Outcome.Invalid)
	}
	high := Request{kind = .Http, port = 65535}
	testing.expect_value(t, apply(&rec, &high, &g, "/d", TEST_CHOICES[:]), Outcome.Admit)
	off := Request{kind = .Http, enabled = false}
	testing.expect_value(t, apply(&rec, &off, &g, "/d", TEST_CHOICES[:]), Outcome.Admit)
	testing.expect_value(t, rec.port, u16(65535))
	testing.expect_value(t, rec.enabled, Tri.False)
	testing.expect_value(t, rec.model, "fake-openai")

	for path in ([]string{"/z", "/a", "/z"}) {
		req := Request{kind = .Add_Directory, path = path}
		testing.expect_value(t, apply(&rec, &req, &g, "/d", TEST_CHOICES[:]), Outcome.Admit)
	}
	testing.expect_value(t, rec.directory_count, 2)
	testing.expect_value(t, rec.directories[0], "/a")
	testing.expect_value(t, rec.directories[1], "/z")
}

@(test)
directory_capacity :: proc(t: ^testing.T) {
	rec: Record
	g := Grant{kind = .Add_Directory, name = "p"}
	names: [MAX_DIRECTORIES + 1][4]u8
	for i in 0 ..= MAX_DIRECTORIES {
		names[i] = {'/', u8('a' + i / 26), u8('a' + i % 26), 'x'}
		req := Request{kind = .Add_Directory, path = string(names[i][:])}
		want := Outcome.Admit if i < MAX_DIRECTORIES else Outcome.Invalid
		testing.expect_value(t, apply(&rec, &req, &g, "/d", TEST_CHOICES[:]), want)
	}
}

@(test)
grants_and_bindings :: proc(t: ^testing.T) {
	g := Grant{kind = .Storage, name = "p", storage = "/d"}
	reset := Request{kind = .Storage}
	testing.expect(t, grant_covers(&g, &reset, "/d"))
	testing.expect(t, !grant_covers(&g, &reset, "/other"))
	other := Request{kind = .Http}
	testing.expect(t, !grant_covers(&g, &other, "/d"))

	rec: Record
	first := Grant{kind = .Instance, name = "p", identity = "i", workflow = "w", source_identity = "s"}
	save := Request{kind = .Instance, identity = "i", variables = `{"n":3}`}
	testing.expect_value(t, apply(&rec, &save, &first, "/d", TEST_CHOICES[:]), Outcome.Admit)
	rebound := first
	rebound.workflow = "other"
	testing.expect_value(t, apply(&rec, &save, &rebound, "/d", TEST_CHOICES[:]), Outcome.Unavailable)
	cleared := Request{kind = .Instance, identity = "i", variables = "{}"}
	testing.expect_value(t, apply(&rec, &cleared, &first, "/d", TEST_CHOICES[:]), Outcome.Admit)
	testing.expect_value(t, rec.instances[0].variables, "")
	testing.expect(t, !valid_variables("[1]"))
	testing.expect(t, !valid_variables(`{"a":}`))
	testing.expect(t, valid_variables(`{"a":{"b":{"c":{"d":{"e":{"f":{"g":{"h":1}}}}}}}}`))
	testing.expect(t, !valid_variables(`{"a":{"b":{"c":{"d":{"e":{"f":{"g":{"h":{"i":1}}}}}}}}}`))
}
