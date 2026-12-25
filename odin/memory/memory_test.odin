#+test
package memory

import "core:testing"

@(private)
req :: proc(verb: Verb, expected: u64, delivery: string, value: string) -> Request {
	r := Request{scope = "a", key = "k", delivery = delivery, verb = verb, expected = expected}
	if verb != .Delete {
		r.digest = digest_of(transmute([]u8)value)
	}
	return r
}

@(private)
live_at :: proc(version: u64) -> Head {
	return Head{exists = true, version = version, state = .Live}
}

@(test)
digest_matches_the_published_vectors :: proc(t: ^testing.T) {
	h := hex_of(digest_of(transmute([]u8)string("abc")))
	testing.expect_value(t, string(h[:]), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
	e := hex_of(digest_of(nil))
	testing.expect_value(t, string(e[:]), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
}

@(test)
names_are_bounded_and_binary :: proc(t: ^testing.T) {
	testing.expect(t, valid_name("a"))
	testing.expect(t, valid_name("A_z-9"))
	testing.expect(t, !valid_name(""))
	testing.expect(t, !valid_name("a b"))
	testing.expect(t, !valid_name("a.b"))
	testing.expect(t, !valid_name("é"))
	long: [129]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	testing.expect(t, valid_name(string(long[:128])))
	testing.expect(t, !valid_name(string(long[:])))
}

@(test)
first_put_appends_version_one :: proc(t: ^testing.T) {
	d := decide(req(.Put, 0, "d1", "alpha"), {}, {})
	testing.expect_value(t, d.outcome, Outcome.Append)
	testing.expect_value(t, d.rev.version, u64(1))
	testing.expect_value(t, d.rev.parent, u64(0))
	testing.expect_value(t, d.rev.state, State.Live)
}

@(test)
empty_value_is_live :: proc(t: ^testing.T) {
	d := decide(req(.Put, 0, "d1", ""), {}, {})
	testing.expect_value(t, d.outcome, Outcome.Append)
	testing.expect_value(t, d.rev.state, State.Live)
	testing.expect_value(t, d.rev.digest, digest_of(nil))
}

@(test)
stale_write_conflicts :: proc(t: ^testing.T) {
	testing.expect_value(t, decide(req(.Update, 1, "d2", "beta"), live_at(2), {}).outcome, Outcome.Conflict)
	testing.expect_value(t, decide(req(.Update, 3, "d2", "beta"), live_at(2), {}).outcome, Outcome.Conflict)
	testing.expect_value(t, decide(req(.Put, 0, "d2", "beta"), {}, {}).outcome, Outcome.Append)
	testing.expect_value(t, decide(req(.Put, 0, "d2", "beta"), live_at(1), {}).outcome, Outcome.Conflict)
}

@(test)
update_and_delete_need_a_live_at :: proc(t: ^testing.T) {
	testing.expect_value(t, decide(req(.Update, 0, "d", "x"), {}, {}).outcome, Outcome.Conflict)
	dead := Head{exists = true, version = 2, state = .Deleted}
	testing.expect_value(t, decide(req(.Update, 2, "d", "x"), dead, {}).outcome, Outcome.Conflict)
	testing.expect_value(t, decide(req(.Delete, 2, "d", ""), dead, {}).outcome, Outcome.Conflict)
	testing.expect_value(t, decide(req(.Delete, 1, "d", ""), live_at(1), {}).outcome, Outcome.Append)
}

@(test)
unchanged_update_still_appends :: proc(t: ^testing.T) {
	d := decide(req(.Update, 1, "d2", "alpha"), live_at(1), {})
	testing.expect_value(t, d.outcome, Outcome.Append)
	testing.expect_value(t, d.rev.version, u64(2))
	testing.expect_value(t, d.rev.parent, u64(1))
}

@(test)
retry_replays_after_advance :: proc(t: ^testing.T) {
	first := decide(req(.Put, 0, "d1", "alpha"), {}, {})
	receipt := Receipt{found = true, scope = "a", key = "k", verb = .Put, rev = first.rev}
	// The head advanced to three before the retry arrives.
	d := decide(req(.Put, 0, "d1", "alpha"), live_at(3), receipt)
	testing.expect_value(t, d.outcome, Outcome.Replay)
	testing.expect_value(t, d.rev, first.rev)
}

@(test)
changed_delivery_conflicts :: proc(t: ^testing.T) {
	first := decide(req(.Put, 0, "d1", "alpha"), {}, {})
	receipt := Receipt{found = true, scope = "a", key = "k", verb = .Put, rev = first.rev}
	testing.expect_value(t, decide(req(.Put, 0, "d1", "beta"), {}, receipt).outcome, Outcome.Conflict)
	testing.expect_value(t, decide(req(.Update, 0, "d1", "alpha"), {}, receipt).outcome, Outcome.Conflict)
	testing.expect_value(t, decide(req(.Put, 1, "d1", "alpha"), {}, receipt).outcome, Outcome.Conflict)
	other := req(.Put, 0, "d1", "alpha")
	other.scope = "b"
	testing.expect_value(t, decide(other, {}, receipt).outcome, Outcome.Conflict)
	other = req(.Put, 0, "d1", "alpha")
	other.key = "j"
	testing.expect_value(t, decide(other, {}, receipt).outcome, Outcome.Conflict)
}

@(test)
delete_replays_only_as_delete :: proc(t: ^testing.T) {
	first := decide(req(.Delete, 1, "d3", ""), live_at(1), {})
	receipt := Receipt{found = true, scope = "a", key = "k", verb = .Delete, rev = first.rev}
	testing.expect_value(t, first.rev.state, State.Deleted)
	testing.expect_value(t, first.rev.digest, Digest{})
	testing.expect_value(t, decide(req(.Delete, 1, "d3", ""), live_at(5), receipt).outcome, Outcome.Replay)
	testing.expect_value(t, decide(req(.Update, 1, "d3", "x"), live_at(5), receipt).outcome, Outcome.Conflict)
}

@(test)
recreation_continues_version :: proc(t: ^testing.T) {
	dead := Head{exists = true, version = 2, state = .Deleted}
	d := decide(req(.Put, 2, "d4", "beta"), dead, {})
	testing.expect_value(t, d.outcome, Outcome.Append)
	testing.expect_value(t, d.rev.version, u64(3))
	testing.expect_value(t, d.rev.parent, u64(2))
	// A fresh put at zero is stale against the tombstone.
	testing.expect_value(t, decide(req(.Put, 0, "d5", "beta"), dead, {}).outcome, Outcome.Conflict)
}

@(test)
version_space_is_bounded :: proc(t: ^testing.T) {
	top := live_at(MAX_VERSION)
	testing.expect_value(t, decide(req(.Update, MAX_VERSION, "d", "x"), top, {}).outcome, Outcome.Overflow)
	below := live_at(MAX_VERSION - 1)
	d := decide(req(.Update, MAX_VERSION - 1, "d", "x"), below, {})
	testing.expect_value(t, d.outcome, Outcome.Append)
	testing.expect_value(t, d.rev.version, MAX_VERSION)
}

@(test)
select_binds_pair_and_parent :: proc(t: ^testing.T) {
	r := req(.Update, 1, "d2", "beta")
	d := decide(r, live_at(1), {})
	p := stage(r, d)
	testing.expect(t, p.active)
	testing.expect(t, select(p, "a", "k", live_at(1)))
	// Another scope with the same head version never selects.
	testing.expect(t, !select(p, "b", "k", live_at(1)))
	testing.expect(t, !select(p, "a", "j", live_at(1)))
	// A moved head never selects.
	testing.expect(t, !select(p, "a", "k", live_at(2)))
	// Nothing staged selects nothing.
	testing.expect(t, !select(Pending{}, "a", "k", live_at(1)))
}

@(test)
only_an_append_stages :: proc(t: ^testing.T) {
	r := req(.Update, 5, "d2", "beta")
	p := stage(r, decide(r, live_at(1), {}))
	testing.expect(t, !p.active)
}

@(test)
reopen_discards_pending :: proc(t: ^testing.T) {
	r := req(.Put, 0, "d1", "alpha")
	p := stage(r, decide(r, {}, {}))
	testing.expect(t, p.active)
	testing.expect(t, !reopen(p).active)
	testing.expect(t, !select(reopen(p), "a", "k", {}))
}

@(test)
same_content_ignores_revision_numbers :: proc(t: ^testing.T) {
	a := Revision{version = 1, parent = 0, state = .Live, digest = digest_of(transmute([]u8)string("x"))}
	b := Revision{version = 4, parent = 3, state = .Live, digest = a.digest}
	testing.expect(t, same_content(a, b))
	b.digest = digest_of(transmute([]u8)string("y"))
	testing.expect(t, !same_content(a, b))
	c := Revision{version = 5, parent = 4, state = .Deleted}
	d := Revision{version = 9, parent = 8, state = .Deleted}
	testing.expect(t, same_content(c, d))
	testing.expect(t, !same_content(a, c))
}
