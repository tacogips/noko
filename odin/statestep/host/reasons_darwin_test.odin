#+build darwin
#+test
package statestephost

import statestep ".."
import cache "../../cache"
import store "../../memoryrecords/store"
import client "../../records/client"
import owner "../../records/owner"
import routine "../../routine"
import "core:testing"

// The expected words are written from section 5.9 of the design, and the
// definite sets from section 11.

@(test)
owner_errors_map_to_fixed_reasons :: proc(t: ^testing.T) {
	want := #partial [owner.Error]statestep.Reason {
		.None = .None, .Invalid = .Config, .Denied = .Denied, .Bad_Scope = .Denied, .Bad_Key = .Key,
		.Reserved_Key = .Key, .Bad_Page = .Limit, .Bad_Value = .Value, .Bad_Pattern = .Config, .Too_Large = .Limit,
		.Conflict = .Conflict, .Overflow = .Limit, .Cancelled = .Storage, .Busy = .Busy, .Work_Limit = .Storage,
		.Unknown_Outcome = .Storage, .In_Use = .Busy, .Not_Found = .Storage, .Unsafe = .Unsafe,
		.Corrupt = .Corrupt, .Resource = .Out_Of_Memory, .Io = .Storage, .Closed = .Storage,
	}
	for e in owner.Error {
		testing.expectf(t, owner_reason(e) == want[e], "%v", e)
	}
}

@(test)
only_refusals_that_changed_nothing_are_definite :: proc(t: ^testing.T) {
	definite := bit_set[client.Status]{.Invalid, .Denied, .Bad_Scope, .Bad_Key, .Reserved_Key, .Bad_Page, .Bad_Value, .Too_Large, .Conflict, .Overflow}
	for s in client.Status {
		testing.expectf(t, status_definite(s) == (s in definite), "%v", s)
	}
	cached := bit_set[cache.Error]{.Invalid, .Foreign_Database, .Protected_Capacity, .Revision_Conflict, .Busy, .Oversized}
	for e in cache.Error {
		testing.expectf(t, cache_definite(e) == (e in cached), "%v", e)
	}
	remembered := bit_set[store.Error]{.Invalid, .Not_Found, .Unsafe, .Foreign, .Owner, .Link, .Exhausted, .Limit, .Busy, .Conflict, .Scope}
	for e in store.Error {
		testing.expectf(t, memory_definite(e) == (e in remembered), "%v", e)
	}
	unclear := bit_set[routine.Error]{.Unknown, .Storage, .Corrupt, .Out_Of_Memory}
	for e in routine.Error {
		testing.expectf(t, routine_definite(e) == !(e in unclear), "%v", e)
	}
}

@(test)
store_errors_map_to_fixed_reasons :: proc(t: ^testing.T) {
	cached := [cache.Error]statestep.Reason {
		.None = .None, .Invalid = .Config, .Foreign_Database = .Unsafe, .Protected_Capacity = .Limit,
		.Revision_Conflict = .Conflict, .Busy = .Busy, .Oversized = .Limit, .Io = .Storage,
	}
	for e in cache.Error {
		testing.expectf(t, cache_reason(e) == cached[e], "%v", e)
	}
	remembered := [store.Error]statestep.Reason {
		.None = .None, .Invalid = .Config, .Not_Found = .Missing, .Unsafe = .Unsafe, .Foreign = .Unsafe,
		.Owner = .Unsafe, .Link = .Missing, .Exhausted = .Limit, .Limit = .Limit, .Resource = .Out_Of_Memory,
		.Busy = .Busy, .Io = .Storage, .Corrupt = .Corrupt, .Conflict = .Conflict, .Scope = .Denied,
	}
	for e in store.Error {
		testing.expectf(t, memory_reason(e) == remembered[e], "%v", e)
	}
	routines := [routine.Error]statestep.Reason {
		.None = .None, .Invalid = .Config, .Missing = .Missing, .Stale = .Conflict, .Transition = .Transition,
		.Unapproved = .Unapproved, .Exhausted = .Limit, .Time = .Storage, .Request_Conflict = .Conflict,
		.Busy = .Busy, .Unsafe = .Unsafe, .Corrupt = .Corrupt, .Missing_Store = .Missing, .Storage = .Storage,
		.Unknown = .Storage, .Out_Of_Memory = .Out_Of_Memory,
	}
	for e in routine.Error {
		testing.expectf(t, routine_reason(e) == routines[e], "%v", e)
	}
}
