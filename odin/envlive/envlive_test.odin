#+test
package envlive

import "core:mem"
import "core:testing"

@(private = "file")
row :: proc(identity: string, revision: u64, list: ..string) -> Observation {
	result := Observation{authority = true, live = true, identity = identity, revision = revision}
	for name in list {names_add(&result.names, name)}
	return result
}

@(test)
first_reads_and_status_stability :: proc(t: ^testing.T) {
	cache, ok := create(4)
	defer destroy(&cache)
	testing.expect(t, ok)
	first := apply(&cache, .Status, "alpha", row("alpha", 1, "A", "b"))
	testing.expect(t, first.reason == .None && first.generation == 0 && first.names.count == 2)
	edited := apply(&cache, .Status, "alpha", row("alpha", 2, "C"))
	testing.expect(t, edited.reason == .None && edited.generation == 0 && edited.names == first.names)
	reloaded := apply(&cache, .Reload, "alpha", row("alpha", 2, "C"))
	testing.expect(t, reloaded.reason == .None && reloaded.generation == 1 && reloaded.names.count == 1)
	again := apply(&cache, .Reload, "alpha", row("alpha", 2, "C"))
	testing.expect(t, again.generation == 2)
	other := apply(&cache, .Reload, "beta", row("beta", 1))
	testing.expect(t, other.reason == .None && other.generation == 1 && other.names.count == 0)
	kept, found := inspect(cache, "alpha")
	testing.expect(t, found && kept.generation == 2 && kept.seen == 2)
}

@(test)
refusals_leave_every_slot_unchanged :: proc(t: ^testing.T) {
	cache, _ := create(4)
	defer destroy(&cache)
	apply(&cache, .Status, "alpha", row("alpha", 3, "A"))
	apply(&cache, .Status, "beta", row("beta", 1, "B"))
	alpha, _ := inspect(cache, "alpha")
	beta, _ := inspect(cache, "beta")
	revoked := row("alpha", 4, "Z")
	revoked.authority = false
	missing := row("alpha", 4, "Z")
	missing.live = false
	rebound := row("alpha", 4, "Z")
	rebound.binding[0] = 1
	unsorted := row("alpha", 4, "b", "A")
	cases := [?]struct {
		input: Observation,
		want:  Reason,
	} {
		{revoked, .Revoked},
		{missing, .Missing},
		{rebound, .Changed_Binding},
		{unsorted, .Invalid},
		{row("beta", 4, "Z"), .Invalid},
		{row("alpha", 0, "Z"), .Invalid},
		{row("alpha", 2, "A"), .Stale},
		{row("alpha", 3, "Z"), .Conflict},
	}
	for entry in cases {
		for verb in Verb {
			testing.expect_value(t, apply(&cache, verb, "alpha", entry.input).reason, entry.want)
			now, _ := inspect(cache, "alpha")
			other, _ := inspect(cache, "beta")
			testing.expect(t, now == alpha && other == beta)
		}
	}
	testing.expect(t, apply(&cache, .Reload, "alpha", row("alpha", 3, "A")).generation == 1)
}

@(test)
reload_is_checked_at_the_u64_maximum :: proc(t: ^testing.T) {
	cache, _ := create(1)
	defer destroy(&cache)
	apply(&cache, .Status, "alpha", row("alpha", 1, "A"))
	state := (^State)(cache.state)
	state.slots[0].generation = max(u64) - 1
	last := apply(&cache, .Reload, "alpha", row("alpha", 1, "A"))
	testing.expect(t, last.reason == .None && last.generation == max(u64))
	testing.expect_value(t, apply(&cache, .Reload, "alpha", row("alpha", 2, "B")).reason, Reason.Exhausted)
	kept, _ := inspect(cache, "alpha")
	testing.expect(t, kept.generation == max(u64) && kept.seen == 1)
	status := apply(&cache, .Status, "alpha", row("alpha", 2, "B"))
	testing.expect(t, status.reason == .None && status.generation == max(u64))
}

@(test)
allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	arena_bytes: [1024]u8
	arena: mem.Arena
	mem.arena_init(&arena, arena_bytes[:])
	cache, ok := create(4, max(u64), mem.arena_allocator(&arena))
	testing.expect(t, ok)
	testing.expect_value(t, apply(&cache, .Status, "alpha", row("alpha", 1, "A")).reason, Reason.Resource)
	_, found := inspect(cache, "alpha")
	testing.expect(t, !found)
}

@(test)
capacity_and_identity_bounds :: proc(t: ^testing.T) {
	_, zero := create(0)
	_, huge := create(CAPACITY_MAX + 1)
	testing.expect(t, !zero && !huge)
	cache, _ := create(1)
	defer destroy(&cache)
	testing.expect_value(t, apply(&cache, .Status, "a/b", row("a/b", 1)).reason, Reason.Invalid)
	testing.expect_value(t, apply(&cache, .Status, "alpha", row("alpha", 1)).reason, Reason.None)
	testing.expect_value(t, apply(&cache, .Status, "beta", row("beta", 1)).reason, Reason.Capacity)
	testing.expect_value(t, apply(&cache, .Reload, "alpha", row("alpha", 1)).reason, Reason.None)
	names: Names
	testing.expect(t, !names_add(&names, "1A") && !names_add(&names, "A-B") && !names_add(&names, ""))
}
