// Capacity eviction over many pages, the last writable year, revision identity
// and refusals that happen after rows were written.
package main

import "core:fmt"
import "core:strings"
import cache "../../../odin/cache"
import policy "../../../odin/cachepolicy"

// payload `{"value":1}` 11, key "k000" 4, scope 1 and the row overhead 512.
CHARGE :: i64(528)

// count rows k000.. in one scope, the first shielded of them protected. Puts
// take sequences in slice order; reversed writes the greatest key first.
seed_many :: proc(store: cache.Store, scope: string, count: int, shielded := 0, reversed := false) {
	rows := make([]cache.Put, count, context.temp_allocator)
	for &row, i in rows {
		n := count - 1 - i if reversed else i
		row = entry(fmt.tprintf("k%03d", n), 1, n < shielded)
	}
	result, err := cache.put(store, "c", scope, rows, NOW)
	check(err == .None && len(result.results) == count, "seed many")
	cache.destroy_result(&result)
}

keys_between :: proc(b: ^strings.Builder, scope: string, first, last: int) {
	for n in first ..= last {
		fmt.sbprintf(b, "%s%s/k%03d", " " if strings.builder_len(b^) > 0 else "", scope, n)
	}
}

expected_keys :: proc(scope: string, first, last: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	keys_between(&b, scope, first, last)
	return strings.to_string(b)
}

capacity :: proc(store: cache.Store, rows: i64, less: i64 = 0) -> (cache.Stats, cache.Error) {
	result, err := cache.configure(store, "c", {86400, rows * CHARGE - less}, NOW)
	stats := result.stats
	cache.destroy_result(&result)
	return stats, err
}

// Equal sequences crossing several pages: binary scope then key order decides.
ties_across_pages :: proc(root: string) {
	for less, i in ([]i64{0, 1}) {
		store := subdir(root, fmt.tprintf("ties%d", i))
		seed_many(store, "s", 100, reversed = true)
		seed_many(store, "r", 100, reversed = true)
		alter(store, "c", "UPDATE cache_entries SET access_seq=0")
		stats, err := capacity(store, 30, less)
		kept := 30 - i
		check(err == .None && stats.entry_count == i64(kept) && stats.byte_count == i64(kept) * CHARGE && stats.evicted_count == i64(200 - kept), "tie totals")
		check(surviving(store, "c") == expected_keys("s", 100 - kept, 99), "the greatest ties survive")
	}
}

// One key that sorts first as bytes and last when case is folded, one more than a
// page of the others.
binary_across_pages :: proc(root: string) {
	store := subdir(root, "binary")
	rows := make([]cache.Put, cache.EVICT_PAGE + 1, context.temp_allocator)
	rows[0] = entry("Z000")
	for &row, i in rows[1:] {
		row = entry(fmt.tprintf("a%03d", i))
	}
	result, err := cache.put(store, "c", "s", rows, NOW)
	check(err == .None && len(result.results) == len(rows), "seed binary order")
	cache.destroy_result(&result)
	alter(store, "c", "UPDATE cache_entries SET access_seq=0")
	stats, shrink_err := capacity(store, cache.EVICT_PAGE)
	check(shrink_err == .None && stats.evicted_count == 1 && stats.byte_count == 33_792, "one row over")
	b := strings.builder_make(context.temp_allocator)
	for n in 0 ..< cache.EVICT_PAGE {
		fmt.sbprintf(&b, "%ss/a%03d", " " if n > 0 else "", n)
	}
	check(surviving(store, "c") == strings.to_string(b), "the binary least key is the victim")
	check(strings.has_suffix(durable(store, "c"), "86400/33792/65"), "eviction took no sequence")
}

// A change of payload alone shows in the durable state.
payload_evidence :: proc(root: string) {
	store := subdir(root, "evidence")
	_, err := store_rows(store, "c", "s", {entry("a")})
	check(err == .None, "seed evidence")
	before := durable(store, "c")
	alter(store, "c", `UPDATE cache_entries SET payload_json='{"value":2}'`)
	check(durable(store, "c") != before, "a payload change is seen")
}

// Protected rows ahead of every victim, over more than one page.
protected_prefix :: proc(root: string) {
	store := subdir(root, "prefix")
	seed_many(store, "s", 200, shielded = 100)
	stats, err := capacity(store, 110)
	check(err == .None && stats.evicted_count == 90 && stats.protected_byte_count == 100 * CHARGE, "prefix totals")
	b := strings.builder_make(context.temp_allocator)
	keys_between(&b, "s", 0, 99)
	keys_between(&b, "s", 190, 199)
	check(surviving(store, "c") == strings.to_string(b), "protected rows and the newest survive")
	before := durable(store, "c")
	_, full := capacity(store, 99)
	check(full == .Protected_Capacity, "protected rows alone exceed capacity")
	check(durable(store, "c") == before, "a refused shrink deleted nothing")
}

sizes :: proc(root: string) {
	// Rows of no size are still the oldest candidates while the total is over.
	store := subdir(root, "zero")
	seed_many(store, "s", 10)
	alter(store, "c", "UPDATE cache_entries SET byte_count=0 WHERE key IN ('k000','k001')")
	stats, err := capacity(store, 5)
	check(err == .None && stats.evicted_count == 5 && stats.byte_count == 5 * CHARGE, "zero size rows")
	check(surviving(store, "c") == expected_keys("s", 5, 9), "zero size rows go first")

	for bad, i in ([]string {
		"UPDATE cache_entries SET byte_count=9223372036854775807 WHERE key IN ('k000','k001')",
		"UPDATE cache_entries SET byte_count=-1 WHERE key='k001'",
		"UPDATE cache_entries SET byte_count='many' WHERE key='k001'",
		"UPDATE cache_entries SET access_seq='first' WHERE key='k001'",
	}) {
		broken := subdir(root, fmt.tprintf("invalid%d", i))
		seed_many(broken, "s", 3)
		alter(broken, "c", bad)
		before := durable(broken, "c")
		result, prune_err := cache.prune(broken, "c", NOW)
		check(prune_err == .Foreign_Database && result.arena == nil, bad)
		cache.destroy_result(&result)
		check(durable(broken, "c") == before, bad)
	}

	// A negative rank would make the newer row the victim.
	negative := subdir(root, "negative")
	seed_many(negative, "s", 2)
	alter(negative, "c", "UPDATE cache_entries SET access_seq=-1 WHERE key='k001'")
	before := durable(negative, "c")
	_, refused := capacity(negative, 1)
	check(refused == .Foreign_Database, "a negative rank is refused")
	check(durable(negative, "c") == before, "no row, policy or sequence moved")
	alter(negative, "c", "UPDATE cache_entries SET access_seq=0")
	mended, mended_err := capacity(negative, 1)
	check(mended_err == .None && mended.evicted_count == 1, "one eviction once the ranks are mended")
	check(surviving(negative, "c") == "s/k001", "the binary least key is the victim")
}

// 9999-12-31T23:59:58.999Z, which with a ttl of one second expires at the last
// writable millisecond.
LAST :: i64(253_402_300_798_999)
MAXIMUM :: i64(253_402_300_799_999)

last_year :: proc(root: string) {
	store := subdir(root, "lastyear")
	configured, err := cache.configure(store, "c", {1, 100_000}, LAST)
	check(err == .None, "one second ttl")
	cache.destroy_result(&configured)
	row := entry("a")
	row.fetched_at = "9999-12-31T23:59:58.999Z"
	stored, put_err := cache.put(store, "c", "s", {row}, LAST)
	check(put_err == .None && len(stored.results) == 1 && stored.results[0].entry.expires_at == "9999-12-31T23:59:59.999Z", "the last writable expiry")
	cache.destroy_result(&stored)
	before := durable(store, "c")

	later := entry("b")
	later.fetched_at = "9999-12-31T23:59:59.000Z"
	_, over := cache.put(store, "c", "s", {later}, LAST + 1)
	check(over == .Invalid, "one millisecond later")
	// Written with an offset, the same instant is refused too.
	later.fetched_at = "9999-12-31T23:58:59.000-00:01"
	_, over = cache.put(store, "c", "s", {later}, LAST + 1)
	check(over == .Invalid, "one millisecond later with an offset")
	_, exchanged := cache.exchange(store, "c", "s", later, nil, LAST + 1)
	check(exchanged == .Invalid, "exchange past the last year")
	longer, longer_err := cache.configure(store, "c", {2, 90_000}, LAST)
	check(longer_err == .Invalid && longer.arena == nil, "a longer ttl past the last year")
	cache.destroy_result(&longer)
	check(durable(store, "c") == before, "refused writes changed nothing")
	same, same_err := cache.configure(store, "c", {1, 90_000}, LAST)
	check(same_err == .None && same.stats.policy.max_bytes == 90_000, "the same ttl is accepted")
	cache.destroy_result(&same)
	live, live_err := cache.get(store, "c", "s", {"a"}, LAST + 999, touch = false)
	check(live_err == .None && len(live.results) == 1 && live.results[0].status == "hit", "live before the cutoff")
	cache.destroy_result(&live)
	gone, gone_err := cache.get(store, "c", "s", {"a"}, LAST + 1000, touch = false)
	check(gone_err == .None && len(gone.results) == 1 && gone.results[0].reason == "expired", "expired at the cutoff")
	cache.destroy_result(&gone)

	// Rows an older writer left: a has a writable expiry, b has none.
	legacy := subdir(root, "legacy")
	first, first_err := store_rows(legacy, "c", "s", {entry("a"), entry("b")})
	check(first_err == .None, "legacy seed")
	db := raw_open(legacy, "c")
	if db == nil {
		return
	}
	second := strings.clone(raw(db, "SELECT revision FROM cache_entries WHERE key='b'"), context.temp_allocator)
	raw_close(db)
	alter(legacy, "c", "UPDATE cache_policy SET ttl_seconds=1",
		"UPDATE cache_entries SET fetched_ms=253402300798999 WHERE key='a'",
		"UPDATE cache_entries SET fetched_ms=253402300799999 WHERE key='b'")
	old := durable(legacy, "c")
	read, read_err := cache.get(legacy, "c", "s", {"a", "b"}, MAXIMUM - 1)
	check(read_err == .Foreign_Database && read.arena == nil && read.results == nil, "a row without an expiry is refused")
	cache.destroy_result(&read)
	check(durable(legacy, "c") == old, "the refused read touched nothing")
	guarded, guard_err := cache.protect(legacy, "c", "s", {{"a", first, true}, {"b", second, true}}, MAXIMUM - 1)
	check(guard_err == .Foreign_Database && guarded.arena == nil, "protect refuses the row")
	cache.destroy_result(&guarded)
	check(durable(legacy, "c") == old, "no part of the refused protect was published")
	healthy, healthy_err := cache.get(legacy, "c", "s", {"a"}, MAXIMUM - 1, touch = false)
	check(healthy_err == .None && len(healthy.results) == 1 && healthy.results[0].entry.expires_at == "9999-12-31T23:59:59.999Z", "the writable row is served")
	cache.destroy_result(&healthy)
}

// The revision of an ordinary put names its content only.
content_identity :: proc(root: string) {
	store := subdir(root, "identity")
	row := entry("k")
	row.payload = `{"a":1,"b":2}`
	original, err := store_rows(store, "c", "s", {row})
	check(err == .None && original != "", "first put")
	row.payload = `{ "b": 2, "a": 1 }`
	row.protect = true
	again, again_err := store_rows(store, "c", "s", {row})
	check(again_err == .None && again == original, "reordered fields keep the revision")
	removed, delete_err := cache.delete_entries(store, "c", "s", {{"k", original}}, NOW)
	check(delete_err == .None && removed.deleted_count == 1, "the original revision still deletes")
	cache.destroy_result(&removed)
	row.payload = `{"a":2,"b":2}`
	changed, changed_err := store_rows(store, "c", "s", {row})
	check(changed_err == .None && changed != original, "changed content has another revision")
	_, stale := cache.delete_entries(store, "c", "s", {{"k", original}}, NOW)
	check(stale == .Revision_Conflict, "the old revision conflicts")
}

// ---- needs CACHE_FAULTS

// Rows checked and read, and the bytes requested, for count rows shrunk to keep.
eviction_cost :: proc(root, name: string, count, shielded, keep: int) -> cache.Probe {
	store := subdir(root, name)
	seed_many(store, "s", count, shielded = shielded)
	probe: cache.Probe
	observed := store
	observed.probe = &probe
	stats, err := capacity(observed, i64(keep))
	check(err == .None && stats.entry_count == i64(min(keep, count)), name)
	return probe
}

// What one operation may ask for in all, whatever the number of rows. Setup is
// admission (a 4096 byte realpath buffer, path, sidecar and schema strings),
// statistics and output: 16 KiB and 64 bytes for each byte of the root path.
// Over capacity adds one page: its ranks, and two builders a rank, each with 64
// bytes for names of at most 4.
eviction_budget :: proc(root_len: int, paged: bool) -> int {
	check(root_len <= 1024, "root bound")
	budget := 4096 + 16 * 1024 + 64 * min(root_len, 1024)
	if paged {
		budget += cache.EVICT_PAGE * (size_of(policy.Row_Rank) + 2 * (size_of(strings.Builder) + 64))
	}
	return budget
}

// Both sizes are measured, within one ceiling and close to each other.
bounded_bytes :: proc(small, large, budget: int) -> bool {
	return small > 0 && large > 0 && small <= budget && large <= budget && large <= small + 4096
}

bounded_eviction :: proc(root: string) {
	// Two totals that agree are still refused when they are over the ceiling.
	ceiling := eviction_budget(len(root), true)
	check(!bounded_bytes(ceiling + 1, ceiling + 1, ceiling), "equal totals over budget")
	// The same work on twice the rows asks for no more scratch.
	for keep, i in ([]int{1000, 10}) {
		small := eviction_cost(root, fmt.tprintf("cost%d-n", i), 200, 0, keep)
		large := eviction_cost(root, fmt.tprintf("cost%d-2n", i), 400, 0, keep)
		check(small.ranked == 200 && large.ranked == 400, "every rank is checked once")
		if keep == 1000 {
			check(small.walked == 0 && large.walked == 0, "nothing is walked within capacity")
			check(small.deleted == 0 && large.deleted == 0, "nothing is deleted within capacity")
		} else {
			check(small.walked <= 190 + cache.EVICT_PAGE && large.walked <= 390 + cache.EVICT_PAGE, "walked rows follow the victims")
			check(small.deleted == 190 && large.deleted == 390, "one deletion for each victim")
		}
		// The longer of the two roots bounds both.
		root_len := len(root) + len("/cost0-2n")
		check(bounded_bytes(small.bytes, large.bytes, eviction_budget(root_len, keep == 10)), "scratch does not follow the row count")
	}
	prefix := eviction_cost(root, "cost-prefix", 200, 100, 110)
	check(prefix.walked <= 90 + 100 + cache.EVICT_PAGE, "a protected prefix is walked once")
}

// Three rows, the policy set so that rows of them fit and the next write or
// maintenance has to evict.
crowded :: proc(root, name: string, rows: i64) -> cache.Store {
	store := subdir(root, name)
	seed_many(store, "s", 3, shielded = 0)
	alter(store, "c", fmt.tprintf("UPDATE cache_policy SET max_bytes=%d", rows * CHARGE))
	return store
}

lost_victims :: proc(root: string) {
	// The copy of the oldest row is refused.
	store := crowded(root, "lost-copy", 2)
	before := durable(store, "c")
	probe := cache.Probe{refuse_in = "keep_candidate", refuse_nth = 1}
	faulty := store
	faulty.probe = &probe
	result, err := cache.prune(faulty, "c", NOW)
	check(probe.matched == 1 && probe.refused_size > 0, "the copy was refused")
	check(err == .Io && result.arena == nil && result.results == nil && result.stats == {}, "a lost candidate fails")
	cache.destroy_result(&result)
	check(durable(store, "c") == before, "no other row was taken")

	// A failure after one of two victims was deleted.
	partial := crowded(root, "lost-after", 1)
	before = durable(partial, "c")
	late := cache.Probe{fail_after_delete = 1}
	faulty = partial
	faulty.probe = &late
	result, err = cache.prune(faulty, "c", NOW)
	check(late.failed_after_delete && late.deleted == 1, "one row was provisionally deleted")
	check(err == .Io && result.arena == nil, "a failure after a deletion")
	cache.destroy_result(&result)
	check(durable(partial, "c") == before, "no prefix was committed")

	// Maintenance takes the same paths.
	kept := crowded(root, "lost-maintain", 2)
	before = durable(kept, "c")
	copy_probe := cache.Probe{refuse_in = "keep_candidate", refuse_nth = 1}
	faulty = kept
	faulty.probe = &copy_probe
	report, maintain_err := cache.maintain(faulty, {"c"}, NOW, 1_000_000_000)
	check(copy_probe.matched == 1 && maintain_err == .Io && report.arena == nil, "maintenance with a lost candidate")
	cache.destroy_maintenance(&report)
	check(durable(kept, "c") == before, "maintenance took no other row")
	after_probe := cache.Probe{fail_after_delete = 1}
	faulty.probe = &after_probe
	report, maintain_err = cache.maintain(faulty, {"c"}, NOW, 1_000_000_000)
	check(after_probe.failed_after_delete && maintain_err == .None && report.failed_cache_count == 1 && report.evicted_entry_count == 0, "maintenance failure after a deletion")
	cache.destroy_maintenance(&report)
	check(durable(kept, "c") == before, "maintenance committed no prefix")

	// Healthy: exactly the oldest row goes and the sequence does not move.
	result, err = cache.prune(store, "c", NOW)
	check(err == .None && result.stats.evicted_count == 1 && result.stats.entry_count == 2, "one row shrink")
	cache.destroy_result(&result)
	check(surviving(store, "c") == expected_keys("s", 1, 2), "only the oldest row is evicted")
	check(strings.has_suffix(durable(store, "c"), fmt.tprintf("86400/%d/3", 2 * CHARGE)), "eviction takes no sequence")
}

// A reader holds the shared lock, so the writer does all its writes and its
// COMMIT alone is refused while the transaction is still active.
refused_commit :: proc(root: string) {
	store := subdir(root, "busy-commit")
	_, seeded := store_rows(store, "c", "s", {entry("a")})
	check(seeded == .None, "seed row")
	before := durable(store, "c")
	reader := raw_open(store, "c")
	if reader == nil {
		return
	}
	_ = raw(reader, "BEGIN")
	_ = raw(reader, "SELECT count(*) FROM cache_entries")
	probe: cache.Probe
	faulty := store
	faulty.probe = &probe
	result, err := cache.put(faulty, "c", "s", {entry("b")}, NOW)
	check(probe.commit_refused && probe.commit_active && probe.commit_changes >= 2, "COMMIT was refused after the writes")
	check(err == .Busy && result.arena == nil && result.results == nil, "a refused commit publishes nothing")
	cache.destroy_result(&result)
	_ = raw(reader, "ROLLBACK")
	raw_close(reader)
	for _ in 0 ..< 2 {
		check(statuses(store, "c", "s", {"a", "b"}) == "hit miss", "a reopen reads the old state")
		check(durable(store, "c") == before, "neither rows nor the sequence moved")
	}
	retried, retry_err := cache.put(store, "c", "s", {entry("b")}, NOW)
	check(retry_err == .None && len(retried.results) == 1, "one retry succeeds")
	cache.destroy_result(&retried)
	check(surviving(store, "c") == "s/a s/b", "the retried row")
	check(strings.has_suffix(durable(store, "c"), "/2"), "the retry took the next sequence")
}
