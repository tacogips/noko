// Independent public consumer of odin/cache and odin/workflowcache over real
// private files. "scenarios ROOT" asserts the contracts. The other modes need a
// CACHE_FAULTS build: "fault-publish ROOT" and "fault-commit ROOT" exit 86 inside
// a write, "fault-refusals ROOT" refuses each scratch array, then every allocation
// and SQL conversion of reconcile, put and get in turn, then measures eviction
// work, loses eviction candidates, has a COMMIT refused, and fails lookups,
// inspection closes and late protection updates.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import cache "../../../odin/cache"
import policy "../../../odin/cachepolicy"
import workflow "../../../odin/workflowcache"

NOW :: i64(1_700_000_000_000)
FETCHED :: "2023-11-14T22:13:20.000Z"

failures: int

check :: proc(ok: bool, label: string, loc := #caller_location) {
	if !ok {
		failures += 1
		fmt.eprintln("check failed:", label, loc)
	}
}

entry :: proc(key: string, value := 1, protected := false) -> cache.Put {
	return {key = key, fetched_at = FETCHED, payload = fmt.tprintf(`{{"value":%d}}`, value), protect = protected}
}

subdir :: proc(root, name: string) -> cache.Store {
	path := strings.concatenate({root, "/", name}, context.temp_allocator)
	_ = posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), transmute(posix.mode_t)u16(0o700))
	return {root = path}
}

store_rows :: proc(store: cache.Store, id, scope: string, rows: []cache.Put, now := NOW) -> (first: string, err: cache.Error) {
	result := cache.put(store, id, scope, rows, now) or_return
	defer cache.destroy_result(&result)
	if len(result.results) > 0 && result.results[0].has_entry {
		first = strings.clone(result.results[0].entry.revision, context.temp_allocator)
	}
	return
}

// Status, revision and protection of each key without touching access order.
state :: proc(store: cache.Store, id, scope: string, keys: []string, now := NOW) -> string {
	result, err := cache.get(store, id, scope, keys, now, touch = false)
	if err != .None {
		return fmt.tprintf("error %v", err)
	}
	defer cache.destroy_result(&result)
	b := strings.builder_make(context.temp_allocator)
	for item in result.results {
		fmt.sbprintf(&b, "%s:%s:%s:%v;", item.key, item.status, item.entry.revision, item.entry.protect)
	}
	fmt.sbprintf(&b, "%d/%d/%d", result.stats.policy.ttl_seconds, result.stats.policy.max_bytes, result.stats.entry_count)
	return strings.to_string(b)
}

statuses :: proc(store: cache.Store, id, scope: string, keys: []string, now := NOW) -> string {
	result, err := cache.get(store, id, scope, keys, now, touch = false)
	if err != .None {
		return fmt.tprintf("error %v", err)
	}
	defer cache.destroy_result(&result)
	b := strings.builder_make(context.temp_allocator)
	for item in result.results {
		fmt.sbprintf(&b, "%s ", item.status)
	}
	return strings.clone(strings.trim_space(strings.to_string(b)), context.temp_allocator)
}

golden :: proc(root: string) {
	store := subdir(root, "golden")
	row := cache.Put{key = "é/\"", fetched_at = "2023-11-15T07:13:20+09:00", payload = `{"line":"x\n/y\u0001"}`}
	revision, err := store_rows(store, "golden", "scope", {row})
	check(err == .None && revision == "8265d0f3c9646c182a5012d7f60ea478b359debcca49a83592a6ca02d26cb8ea", "golden revision")
	other, _ := store_rows(store, "golden", "other", {row})
	check(other != "" && other != revision, "revision depends on scope")
}

rollback :: proc(root: string) {
	store := subdir(root, "rollback")
	a, err := store_rows(store, "c", "s", {entry("a", 1, true), entry("b", 2)})
	check(err == .None, "seed rows")
	before := state(store, "c", "s", {"a", "b"})
	check(statuses(store, "c", "other", {"a"}) == "miss", "scope isolation")

	zero := strings.repeat("0", 64, context.temp_allocator)
	_, delete_err := cache.delete_entries(store, "c", "s", {{"a", a}, {"b", zero}}, NOW)
	check(delete_err == .Revision_Conflict, "late delete conflict")
	check(state(store, "c", "s", {"a", "b"}) == before, "delete rolled back")

	_, reconcile_err := cache.reconcile(store, "c", "s", fmt.tprintf(`[{{"key":"b","revision":"%s"}}]`, zero), NOW)
	check(reconcile_err == .Revision_Conflict, "stale reference")
	check(state(store, "c", "s", {"a", "b"}) == before, "reconcile rolled back")

	_, protect_err := cache.protect(store, "c", "s", {{"a", a, false}, {"absent", a, true}}, NOW)
	check(protect_err == .Revision_Conflict, "protect requires a live row")
	check(state(store, "c", "s", {"a", "b"}) == before, "protect rolled back")

	_, shrink_err := cache.configure(store, "c", {1000, 100}, NOW)
	check(shrink_err == .Protected_Capacity, "protected policy shrink")
	check(state(store, "c", "s", {"a", "b"}) == before, "shrink rolled back")

	_, get_err := cache.get(store, "c", "s", {"a"}, NOW, 1)
	check(get_err == .Oversized, "oversized get")
	check(state(store, "c", "s", {"a", "b"}) == before, "get rolled back")

	stale := entry("a", 9)
	stale.fetched_at = "2023-11-14T22:13:19.000Z"
	_, stale_err := cache.put(store, "c", "s", {entry("n"), stale}, NOW)
	check(stale_err == .Invalid, "newer row wins")
	check(state(store, "c", "s", {"a", "b"}) == before, "put rolled back")
}

eviction :: proc(root: string) {
	store := subdir(root, "eviction")
	configured, err := cache.configure(store, "c", {86400, 1100}, NOW)
	check(err == .None, "configure")
	cache.destroy_result(&configured)
	_, _ = store_rows(store, "c", "s", {entry("a", 1, true), entry("b", 2)})
	_, _ = store_rows(store, "c", "s", {entry("c", 3)})
	check(statuses(store, "c", "s", {"a", "b", "c"}) == "hit miss hit", "protected row survives")

	touched := subdir(root, "touched")
	configured, err = cache.configure(touched, "c", {86400, 1100}, NOW)
	check(err == .None, "configure")
	cache.destroy_result(&configured)
	_, _ = store_rows(touched, "c", "s", {entry("a"), entry("b")})
	hit, hit_err := cache.get(touched, "c", "s", {"a"}, NOW)
	check(hit_err == .None, "touching get")
	cache.destroy_result(&hit)
	_, _ = store_rows(touched, "c", "s", {entry("c")})
	check(statuses(touched, "c", "s", {"a", "b", "c"}) == "hit miss hit", "access order")

	ttl := subdir(root, "ttl")
	_, _ = store_rows(ttl, "c", "s", {entry("a", 1, true)})
	short, short_err := cache.configure(ttl, "c", {1, 10000}, NOW + 1000)
	check(short_err == .None && short.stats.expired_count == 1 && short.stats.entry_count == 0, "expiry ignores protection")
	cache.destroy_result(&short)
	long, long_err := cache.configure(ttl, "c", {86400, 10000}, NOW + 1000)
	check(long_err == .None && long.stats.entry_count == 0, "no resurrection")
	cache.destroy_result(&long)
}

exchange_once :: proc(store: cache.Store, expected: Maybe(string)) -> (string, cache.Error) {
	revision, err := cache.exchange(store, "cache", "scope", entry("key"), expected, NOW, 1024)
	return strings.clone(string(revision[:]), context.temp_allocator), err
}

exchange :: proc(root: string) {
	store := subdir(root, "exchange")
	first, e1 := exchange_once(store, nil)
	second, e2 := exchange_once(store, first)
	check(e1 == .None && e2 == .None && first != second, "two exchanges")
	_, stale := exchange_once(store, first)
	check(stale == .Revision_Conflict, "stale exchange")
	ordinary, put_err := store_rows(store, "cache", "scope", {entry("key")})
	check(put_err == .None, "ordinary put")
	_, after_put := exchange_once(store, second)
	check(after_put == .Revision_Conflict, "put ends the exchange revision")
	removed, delete_err := cache.delete_entries(store, "cache", "scope", {{"key", ordinary}}, NOW)
	check(delete_err == .None && removed.deleted_count == 1, "delete")
	cache.destroy_result(&removed)
	third, e3 := exchange_once(store, nil)
	check(e3 == .None && third != first && third != second, "no reuse after delete")
	_, small := cache.exchange(store, "cache", "scope", entry("key"), third, NOW, 10)
	check(small == .Oversized, "output budget")
	again, e4 := exchange_once(store, third)
	check(e4 == .None && again != third, "refused output published nothing")
}

Ticks :: struct {
	values: []i64,
	at:     int,
}

tick :: proc(data: rawptr) -> i64 {
	ticks := cast(^Ticks)data
	value := ticks.values[ticks.at]
	ticks.at += 1
	return value
}

maintenance :: proc(root: string) {
	store := subdir(root, "maintain")
	_, _ = store_rows(store, "a", "s", {entry("x")})
	_, _ = store_rows(store, "b", "s", {entry("x")})
	ticks := Ticks{values = {0, 0, 1_000_000_000}}
	report, err := cache.maintain(store, {"b", "a", "missing"}, NOW + 86_400_000, 1_000_000_000, {&ticks, tick})
	check(err == .None, "maintain")
	check(report.status == "deferred" && report.cache_count == 1 && report.deferred_cache_count == 1, "deadline equality defers")
	check(report.skipped_cache_count == 1 && report.expired_entry_count == 1, "missing is skipped")
	cache.destroy_maintenance(&report)
	_, duplicate := cache.maintain(store, {"a", "a"}, NOW, 1)
	check(duplicate == .Invalid, "duplicate id")
}

clock :: proc(data: rawptr) -> i64 {
	return NOW
}

call :: proc(host: workflow.Host, builtin, input: string, config := "", workflow_id := "flow", cancelled := false) -> (string, cache.Error) {
	out, handled, err := workflow.execute(host, {builtin = builtin, workflow_id = workflow_id, input = input, config = config, cancelled = cancelled})
	defer if len(out) > 0 {
		delete(out)
	}
	check(handled, "cache builtin handled")
	return strings.clone(out, context.temp_allocator), err
}

workflows :: proc(root: string) {
	store := subdir(root, "workflow")
	host := workflow.Host{store = store, workflow_id = "flow", allowed_scopes = {"shared"}, maintenance_ids = {"retrieval-cache", "x-gateway-a"}, now_ms = clock}

	out, err := call(host, "noko/cache-put", fmt.tprintf(`{{"key":"k","fetchedAt":"%s","payload":{{"b":1,"a":2}}}}`, FETCHED))
	check(err == .None && strings.contains(out, `"status":"stored"`), "workflow put")
	// The store API reads what the workflow wrote.
	check(statuses(store, "retrieval-cache", "flow", {"k"}) == "hit", "cross read")

	templated, template_err := call(host, "noko/cache-get", `{"wanted":{"list":["k"]},"key":"absent"}`, `{"keys":"{{ input.wanted.list }}"}`)
	check(template_err == .None && strings.contains(templated, `"payload":{"a":2,"b":1}`), "template and config precedence")

	for refused in ([]struct {
		builtin, input, config, workflow: string,
		cancelled:                        bool,
	} {
		{"noko/cache-get", `{"key":"k"}`, "", "other", false},
		{"noko/cache-get", `{"key":"k"}`, "", "", false},
		{"noko/cache-get", `{"key":"k"}`, "", "flow", true},
		{"noko/cache-get", `{"key":"k","root":"/"}`, "", "flow", false},
		{"noko/cache-get", `{"key":"k"}`, `{"cacheRoot":"a"}`, "flow", false},
		{"noko/cache-get", `{"key":"k","scope":"foreign"}`, "", "flow", false},
		{"noko/cache-get", `{"key":"k","scope":"x-plugin-a"}`, "", "flow", false},
		{"noko/cache-get", `{"key":"k","cacheId":"x-gateway-a"}`, "", "flow", false},
		{"noko/cache-get", `{}`, `{"key":"{{missing}}"}`, "flow", false},
		{"noko/cache-get", `{"key":"k"}`, `{"key":"{{key"}`, "flow", false},
		{"noko/cache-maintain", `{"cacheIds":["ungranted"]}`, "", "flow", false},
		{"noko/cache-maintain", `{"cacheIds":["retrieval-cache"],"maxDurationSeconds":0}`, "", "flow", false},
		{"noko/cache-protect", `{}`, "", "flow", false},
		{"noko/cache-exchange", fmt.tprintf(`{{"key":"k","fetchedAt":"%s","payload":1}}`, FETCHED), "", "flow", false},
	}) {
		_, refusal := call(host, refused.builtin, refused.input, refused.config, refused.workflow, refused.cancelled)
		check(refusal == .Invalid, refused.input)
	}

	granted, granted_err := call(host, "noko/cache-get", `{"keys":["k"],"scope":"shared"}`)
	check(granted_err == .None && strings.contains(granted, `"status":"miss"`), "granted scope is separate")
	report, report_err := call(host, "noko/cache-maintain", `{"cacheIds":["retrieval-cache","x-gateway-a"],"maxDurationSeconds":1.5}`)
	check(report_err == .None && strings.contains(report, `"cacheCount":1`) && strings.contains(report, `"skippedCacheCount":1`), "granted maintenance")
	exchanged, exchange_err := call(host, "noko/cache-exchange", fmt.tprintf(`{{"key":"fresh","fetchedAt":"%s","payload":null,"expectedRevision":null}}`, FETCHED))
	check(exchange_err == .None && strings.has_prefix(exchanged, `{"revision":"00000000000000000000000000000000`), "workflow exchange")

	_, handled, unrelated := workflow.execute(host, {builtin = "noko/other", workflow_id = "flow", input = "{}"})
	check(!handled && unrelated == .None, "unrelated call is delegated")
}

// The remaining workflow built-ins, the request version and the template budget.
lifecycle :: proc(root: string) {
	store := subdir(root, "lifecycle")
	host := workflow.Host{store = store, workflow_id = "flow", now_ms = clock}

	_, put_err := call(host, "noko/cache-put", fmt.tprintf(`{{"entries":[{{"key":"a","fetchedAt":"%s","payload":1}}]}}`, FETCHED))
	check(put_err == .None, "workflow batch put")
	saved, get_err := cache.get(store, "retrieval-cache", "flow", {"a"}, NOW, touch = false)
	if get_err != .None || len(saved.results) != 1 || !saved.results[0].has_entry {
		check(false, "saved workflow revision")
		return
	}
	revision := strings.clone(saved.results[0].entry.revision, context.temp_allocator)
	cache.destroy_result(&saved)

	protected, protect_err := call(host, "noko/cache-protect", fmt.tprintf(`{{"entries":[{{"key":"a","revision":"%s","protectFromEviction":true}}]}}`, revision))
	check(protect_err == .None && strings.contains(protected, `"status":"protected"`), "workflow protect")
	released, release_err := call(host, "noko/cache-reconcile", `{"references":[]}`)
	check(release_err == .None && strings.contains(released, `"status":"released"`), "workflow reconcile")

	_, retain_err := call(host, "noko/cache-put", fmt.tprintf(`{{"key":"b","fetchedAt":"%s","payload":2,"retainedReferences":[{{"key":"a","revision":"%s"}}]}}`, FETCHED, revision))
	check(retain_err == .None, "workflow retained put")
	kept, kept_err := call(host, "noko/cache-get", `{"key":"a"}`)
	check(kept_err == .None && strings.contains(kept, `"protectFromEviction":true`), "retained references protect")

	deleted, delete_err := call(host, "noko/cache-delete", fmt.tprintf(`{{"key":"a","expectedRevision":"%s"}}`, revision))
	check(delete_err == .None && strings.contains(deleted, `"deletedCount":1`), "workflow delete")
	configured, configure_err := call(host, "noko/cache-configure", `{"ttlSeconds":60,"maxBytes":10000}`)
	check(configure_err == .None && strings.contains(configured, `"ttlSeconds":60`), "workflow configure")
	pruned, prune_err := call(host, "noko/cache-prune", `{}`)
	check(prune_err == .None && strings.contains(pruned, `"results":[]`), "workflow prune")

	output, handled, version_err := workflow.execute(host, {builtin = "noko/cache-get", workflow_id = "flow", input = `{"key":"b"}`, version = "1"})
	check(handled && version_err == .None && len(output) > 0, "version one")
	delete(output)
	_, _, other_version := workflow.execute(host, {builtin = "noko/cache-get", workflow_id = "flow", input = `{"key":"b"}`, version = "2"})
	check(other_version == .Invalid, "unknown version")

	big := strings.repeat("x", 600_000, context.temp_allocator)
	input := strings.concatenate({`{"key":"b","big":"`, big, `"}`}, context.temp_allocator)
	_, within := call(host, "noko/cache-get", input, `{"unused":"{{big}}"}`)
	check(within == .None, "template within budget")
	_, over := call(host, "noko/cache-get", input, `{"unused":"{{big}}{{big}}"}`)
	check(over == .Invalid, "template over budget")
}

expired_reason :: proc(root: string) {
	store := subdir(root, "expired")
	_, _ = store_rows(store, "c", "s", {entry("a", 1, true)})
	result, err := cache.get(store, "c", "s", {"a", "none"}, NOW + 86_400_000)
	check(err == .None && len(result.results) == 2, "expired get")
	if err != .None {
		return
	}
	defer cache.destroy_result(&result)
	check(result.results[0].status == "miss" && result.results[0].reason == "expired", "expired reason")
	check(result.results[1].reason == "notFound", "absent reason")
	check(result.stats.expired_count == 1 && result.stats.entry_count == 0, "get expires protected rows")
}

refuse_allocations :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All:
		return nil, nil
	}
	return nil, .Out_Of_Memory
}

// The seeded row as a healthy read of the unfaulted store sees it.
unchanged :: proc(store: cache.Store, revision, label: string, loc := #caller_location) {
	result, err := cache.get(store, "c", "s", {"a"}, NOW, touch = false)
	defer cache.destroy_result(&result)
	if err != .None || len(result.results) != 1 {
		check(false, label, loc)
		return
	}
	item := result.results[0]
	check(
		item.key == "a" && item.status == "hit" && item.has_entry && item.entry.payload == `{"value":1}` &&
		item.entry.revision == revision && !item.entry.protect,
		label,
		loc,
	)
}

// A refused arena ends put, delete and protect with .Io and an empty result before
// the store is opened, and the stored row stays as it was.
arena_refusals :: proc(root: string) {
	store := subdir(root, "arena")
	revision, seeded := store_rows(store, "c", "s", {entry("a")})
	check(seeded == .None && revision != "", "seed row")
	before := state(store, "c", "s", {"a"})

	starved := mem.Allocator{refuse_allocations, nil}
	result, err := cache.put(store, "c", "s", {entry("a", 2)}, NOW, allocator = starved)
	check(err == .Io && result.arena == nil && result.results == nil, "put without an arena")
	cache.destroy_result(&result)
	unchanged(store, revision, "the row after a put without an arena")
	result, err = cache.delete_entries(store, "c", "s", {{"a", revision}}, NOW, starved)
	check(err == .Io && result.arena == nil && result.results == nil, "delete without an arena")
	cache.destroy_result(&result)
	unchanged(store, revision, "the row after a delete without an arena")
	result, err = cache.protect(store, "c", "s", {{"a", revision, true}}, NOW, starved)
	check(err == .Io && result.arena == nil && result.results == nil, "protect without an arena")
	cache.destroy_result(&result)
	unchanged(store, revision, "the row after a protect without an arena")
	check(state(store, "c", "s", {"a"}) == before, "refused operations changed the row")
}

// A refused scratch array ends put, delete and protect the same way. Needs the
// fault hooks of a CACHE_FAULTS build: without them every operation succeeds and
// these checks fail.
array_refusals :: proc(root: string) {
	store := subdir(root, "scratch")
	revision, seeded := store_rows(store, "c", "s", {entry("a")})
	check(seeded == .None && revision != "", "seed row")
	before := state(store, "c", "s", {"a"})

	for point in ([]cache.Fault{.Refuse_First_Array, .Refuse_Second_Array}) {
		faulty := store
		faulty.fault = point
		result, err := cache.put(faulty, "c", "s", {entry("a", 2)}, NOW)
		check(err == .Io && result.arena == nil && result.results == nil, "put with a refused array")
		cache.destroy_result(&result)
		unchanged(store, revision, "the row after a refused put")
		result, err = cache.delete_entries(faulty, "c", "s", {{"a", revision}}, NOW)
		check(err == .Io && result.arena == nil && result.deleted_count == 0, "delete with a refused array")
		cache.destroy_result(&result)
		unchanged(store, revision, "the row after a refused delete")
		result, err = cache.protect(faulty, "c", "s", {{"a", revision, true}}, NOW)
		check(err == .Io && result.arena == nil && result.results == nil, "protect with a refused array")
		cache.destroy_result(&result)
		unchanged(store, revision, "the row after a refused protect")
	}
	check(state(store, "c", "s", {"a"}) == before, "refused operations changed the row")

	// Healthy controls.
	replaced, put_err := store_rows(store, "c", "s", {entry("a", 2)})
	check(put_err == .None && replaced != revision, "healthy put")
	removed, delete_err := cache.delete_entries(store, "c", "s", {{"a", replaced}}, NOW)
	check(delete_err == .None && removed.deleted_count == 1, "healthy delete")
	cache.destroy_result(&removed)
}

// Every typed decoder returns nothing for a refused result array and its exact
// contents otherwise, without touching a store.
decoder_refusals :: proc() {
	// Parsed values and decoded results live in temporary memory, so none of them leaks.
	context.allocator = context.temp_allocator
	starved := mem.Allocator{refuse_allocations, nil}
	keys, keys_ok := policy.parse(`["a","b"]`)
	puts, puts_ok := policy.parse(`[{"key":"a","fetchedAt":"t","payload":1,"protectFromEviction":true}]`)
	refs, refs_ok := policy.parse(`[{"key":"a","revision":"r"}]`)
	guards, guards_ok := policy.parse(`[{"key":"a","revision":"r","protectFromEviction":true}]`)
	check(keys_ok && puts_ok && refs_ok && guards_ok, "decoder inputs parse")
	{
		context.allocator = starved
		names, names_ok := cache.decode_keys(keys)
		check(!names_ok && names == nil, "keys refused")
		entries, entries_ok := cache.decode_puts(puts)
		check(!entries_ok && entries == nil, "puts refused")
		references, references_ok := cache.decode_references(refs)
		check(!references_ok && references == nil, "references refused")
		protections, protections_ok := cache.decode_protections(guards)
		check(!protections_ok && protections == nil, "protections refused")
	}
	names, names_ok := cache.decode_keys(keys)
	check(names_ok && len(names) == 2 && names[0] == "a" && names[1] == "b", "keys decoded")
	entries, entries_ok := cache.decode_puts(puts)
	check(entries_ok && len(entries) == 1 && entries[0].key == "a" && entries[0].fetched_at == "t" && entries[0].payload == "1" && entries[0].protect, "puts decoded")
	references, references_ok := cache.decode_references(refs)
	check(references_ok && len(references) == 1 && references[0] == cache.Reference{"a", "r"}, "references decoded")
	protections, protections_ok := cache.decode_protections(guards)
	check(protections_ok && len(protections) == 1 && protections[0] == cache.Protection{"a", "r", true}, "protections decoded")
}

// Composed and decomposed spellings of one key.
COMPOSED :: "\u00e9"
DECOMPOSED :: "e\u0301"

// Revisions of the seeded rows.
Seeded :: struct {
	accented, plain, other: string,
}

seed_rows :: proc(store: cache.Store) -> Seeded {
	result, err := cache.put(store, "c", "s", {entry(COMPOSED, 1, true), entry("b"), entry("c", 1, true)}, NOW)
	defer cache.destroy_result(&result)
	if err != .None || len(result.results) != 3 {
		check(false, "seed rows")
		return {}
	}
	return {
		strings.clone(result.results[0].entry.revision, context.temp_allocator),
		strings.clone(result.results[1].entry.revision, context.temp_allocator),
		strings.clone(result.results[2].entry.revision, context.temp_allocator),
	}
}

// Every stored payload, revision and protection flag, and the totals.
contents :: proc(store: cache.Store) -> string {
	result, err := cache.get(store, "c", "s", {COMPOSED, "b", "c", "d"}, NOW, touch = false)
	if err != .None {
		return fmt.tprintf("error %v", err)
	}
	defer cache.destroy_result(&result)
	b := strings.builder_make(context.temp_allocator)
	for item in result.results {
		fmt.sbprintf(&b, "%s:%s:%s:%s:%v;", item.key, item.status, item.entry.payload, item.entry.revision, item.entry.protect)
	}
	fmt.sbprintf(&b, "%d/%d/%d", result.stats.entry_count, result.stats.byte_count, result.stats.protected_byte_count)
	return strings.to_string(b)
}

// Key, status and payload-free entry of each result, in order.
summary :: proc(result: cache.Result) -> string {
	b := strings.builder_make(context.temp_allocator)
	for item in result.results {
		fmt.sbprintf(&b, "%s:%s:%s ", item.key, item.status, item.entry.revision)
	}
	fmt.sbprintf(&b, "%d/%d/%d", result.stats.entry_count, result.stats.byte_count, result.stats.protected_byte_count)
	return strings.to_string(b)
}

// The durable sequence, as the next exchange revision shows it.
sequence_mark :: proc(store: cache.Store) -> string {
	revision, err := cache.exchange(store, "c", "s", entry("mark"), nil, NOW)
	check(err == .None, "sequence mark")
	return strings.clone(string(revision[:]), context.temp_allocator)
}

Operation :: proc(store: cache.Store, seeded: Seeded) -> (cache.Result, cache.Error)

reconcile_operation :: proc(store: cache.Store, seeded: Seeded) -> (cache.Result, cache.Error) {
	zero := strings.repeat("0", 64, context.temp_allocator)
	// The decomposed reference retains the composed row. The filler grows the
	// walk and the reference order past their first allocation.
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"kept":[{{"key":"%s","revision":"%s"}},{{"key":"b","revision":"%s","scope":"s"}}],"more":[`, DECOMPOSED, seeded.accented, seeded.plain)
	for i in 0 ..< 12 {
		fmt.sbprintf(&b, `%s{{"key":"gone%02d","revision":"%s"}}`, "," if i > 0 else "", i, zero)
	}
	strings.write_string(&b, `]}`)
	return cache.reconcile(store, "c", "s", strings.to_string(b), NOW)
}

// Skips one entry, replaces one under its decomposed spelling and adds one,
// while the references release the other protected rows.
put_operation :: proc(store: cache.Store, seeded: Seeded) -> (cache.Result, cache.Error) {
	older := entry("b", 9)
	older.fetched_at = "2023-11-14T22:13:19.000Z"
	references := fmt.tprintf(`[{{"key":"b","revision":"%s"}}]`, seeded.plain)
	return cache.put(store, "c", "s", {older, entry(DECOMPOSED, 2), entry("d", 3)}, NOW, references, true)
}

get_operation :: proc(store: cache.Store, seeded: Seeded) -> (cache.Result, cache.Error) {
	return cache.get(store, "c", "s", {DECOMPOSED, "b", "none"}, NOW)
}

// Refuses the first, second and every later allocation, or SQL conversion, of one
// operation on fresh seeded rows. Each refused run reports .Io, has nothing to
// release and changes no row. The first run that never reaches the ordinal is the
// healthy control and must equal the same operation on an unfaulted twin.
refusal_sweep :: proc(root, name: string, operation: Operation, conversions: bool) {
	store := subdir(root, name)
	twin := subdir(root, strings.concatenate({name, "-twin"}, context.temp_allocator))
	seeded := seed_rows(store)
	check(seeded == seed_rows(twin), "twin rows")
	before := contents(store)
	expected, expected_err := operation(twin, seeded)
	defer cache.destroy_result(&expected)
	check(expected_err == .None, "unfaulted operation")

	for ordinal in 1 ..< 100_000 {
		probe: cache.Probe
		if conversions {
			probe.refuse_conversion = ordinal
		} else {
			probe.refuse_allocation = ordinal
		}
		faulty := store
		faulty.probe = &probe
		result, err := operation(faulty, seeded)
		defer cache.destroy_result(&result)
		fired := (probe.conversions if conversions else probe.allocations) >= ordinal
		if !fired {
			check(ordinal > 1, "no fault fired")
			check(err == .None && summary(result) == summary(expected), name)
			check(contents(store) == contents(twin), "healthy rows")
			check(sequence_mark(store) == sequence_mark(twin), "healthy sequence")
			return
		}
		if err != .Io || result.arena != nil || result.results != nil || contents(store) != before {
			check(false, fmt.tprintf("%s refusal %d conversions=%v: %v", name, ordinal, conversions, err))
			return
		}
	}
	check(false, "the sweep never ran out of faults")
}

// Nine puts are one more than the first capacity of a dynamic array.
GROWN :: 9

// The revision the sequence-th write of a store would take in an exchange.
sequence_revision :: proc(digit: string) -> string {
	return strings.concatenate({strings.repeat("0", 47, context.temp_allocator), digit, strings.repeat("0", 16, context.temp_allocator)}, context.temp_allocator)
}

// The accepted rows and then the stored reports fail to grow past a prefix that
// is already held, for the reports one that is already written. Each batch is
// refused whole and leaves rows, totals and sequence as they were.
growth_refusals :: proc(root: string) {
	rows: [GROWN]cache.Put
	keys: [GROWN]string
	for &row, n in rows {
		keys[n] = fmt.tprintf("n%d", n)
		row = entry(keys[n], n)
	}
	absent := "miss miss miss miss miss miss miss miss miss"
	for site in ([]string{"accept_row", "report_stored"}) {
		store := subdir(root, strings.concatenate({"growth-", site}, context.temp_allocator))
		_ = seed_rows(store)
		before := contents(store)
		probe := cache.Probe{refuse_in = site, refuse_nth = 2}
		faulty := store
		faulty.probe = &probe
		result, err := cache.put(faulty, "c", "s", rows[:], NOW)
		defer cache.destroy_result(&result)
		// The second request of the site doubles what the first one holds.
		check(probe.matched == 2 && probe.refused_old_size > 0 && probe.refused_size == 2 * probe.refused_old_size, site)
		check(err == .Io && result.arena == nil && result.results == nil, site)
		check(contents(store) == before, site)
		check(statuses(store, "c", "s", keys[:]) == absent, site)
		// The seeds took 1 to 3, so the next write takes 4.
		check(sequence_mark(store) == sequence_revision("4"), site)
	}

	// Healthy control on its own store: the mark writes a row.
	store := subdir(root, "growth-healthy")
	_ = seed_rows(store)
	result, err := cache.put(store, "c", "s", rows[:], NOW)
	defer cache.destroy_result(&result)
	check(err == .None && len(result.results) == GROWN, "grown batch")
	for item, n in result.results {
		check(item.key == keys[n] && item.status == "stored", "grown batch status")
	}
	saved, get_err := cache.get(store, "c", "s", keys[:], NOW, touch = false)
	defer cache.destroy_result(&saved)
	check(get_err == .None && len(saved.results) == GROWN, "grown rows")
	for item, n in saved.results {
		check(item.entry.payload == fmt.tprintf(`{{"value":%d}}`, n), "grown payload")
	}
	// Nine puts took 4 to 12, so the next write takes 13.
	check(sequence_mark(store) == sequence_revision("d"), "grown sequence")
}

allocation_refusals :: proc(root: string) {
	growth_refusals(root)
	for conversions in ([]bool{false, true}) {
		suffix := "-sql" if conversions else "-memory"
		refusal_sweep(root, strings.concatenate({"reconcile", suffix}, context.temp_allocator), reconcile_operation, conversions)
		refusal_sweep(root, strings.concatenate({"put", suffix}, context.temp_allocator), put_operation, conversions)
		refusal_sweep(root, strings.concatenate({"get", suffix}, context.temp_allocator), get_operation, conversions)
	}

	// The statuses themselves, independent of the sweep's twin comparison.
	store := subdir(root, "statuses")
	seeded := seed_rows(store)
	mixed, put_err := put_operation(store, seeded)
	defer cache.destroy_result(&mixed)
	check(put_err == .None && len(mixed.results) == 3, "mixed batch")
	if len(mixed.results) == 3 {
		check(mixed.results[0].key == "b" && mixed.results[0].status == "skipped", "older entry skipped")
		check(mixed.results[1].key == DECOMPOSED && mixed.results[1].status == "stored" && !mixed.results[1].entry.protect, "replaced row released")
		check(mixed.results[2].key == "d" && mixed.results[2].status == "stored", "new row stored")
	}
	saved, get_err := cache.get(store, "c", "s", {COMPOSED, "b", "c"}, NOW, touch = false)
	defer cache.destroy_result(&saved)
	check(get_err == .None && len(saved.results) == 3, "rows after the batch")
	if len(saved.results) == 3 {
		check(saved.results[0].entry.payload == `{"value":2}` && saved.results[1].entry.payload == `{"value":1}`, "exact payloads")
		check(saved.results[1].entry.revision == seeded.plain && !saved.results[2].entry.protect, "retained and released rows")
	}

	// A genuine empty list still releases every protected row.
	emptied := subdir(root, "emptied")
	_ = seed_rows(emptied)
	released, release_err := cache.reconcile(emptied, "c", "s", `[]`, NOW)
	defer cache.destroy_result(&released)
	check(release_err == .None && released.stats.protected_byte_count == 0 && len(released.results) == 2, "empty references release")
}

// What happens to the files at one point of an admission.
Tamper :: enum {
	Swap_Seed, // another file takes the synced stage name
	Take_Destination, // another file appears under the database name
	Reuse_Stage_Name, // a file appears under the stage name after the install
	Substitute_Database, // another 0644 file replaces the inspected database
	Link_Database,
	Add_Wal,
	Add_Shm,
	Add_Journal,
	Widen_Journal,
	Remove_Journal,
	Move_Root, // another private root with its own cache takes the path
}

RIVAL :: "rival bytes"

Admission :: struct {
	root:   string,
	spare:  string, // the other root of Move_Root
	at:     cache.Admission_Step,
	tamper: Tamper,
	ran:    int,
	done:   bool,
	name:   string, // lifetime: temporary memory of the case
}

join :: proc(a, b: string) -> string {
	return strings.concatenate({a, "/", b}, context.temp_allocator)
}

cpath :: proc(path: string) -> cstring {
	return strings.clone_to_cstring(path, context.temp_allocator)
}

File_Presence :: enum { Error, Absent, Present }

File_State :: struct {
	presence: File_Presence,
	shape:    [4]u64, // device, inode, mode and links
	data:     string, // lifetime: temporary memory of the case
}

Observation_Fault :: enum { None, Lookup, Read }

observe_file :: proc(path: string, contents: bool, fault := Observation_Fault.None,
	path_allocator := context.temp_allocator, data_allocator := context.temp_allocator) -> File_State {
	if len(path) == max(int) || strings.contains_rune(path, 0) {return {}}
	buffer, allocated := make([]byte, len(path) + 1, path_allocator)
	if allocated != nil || len(buffer) != len(path) + 1 {return {}}
	defer delete(buffer, path_allocator)
	copy(buffer, path)
	name := cstring(raw_data(buffer))
	if fault == .Lookup {return {}} // injected access denial
	st: posix.stat_t
	if posix.lstat(name, &st) != .OK {
		err := posix.errno()
		return {presence = .Absent} if err == .ENOENT else {}
	}
	shape := [4]u64{u64(u32(st.st_dev)), u64(st.st_ino), u64(u32(transmute(posix._mode_t)st.st_mode)), u64(st.st_nlink)}
	if !contents {return {presence = .Present, shape = shape}}
	if shape[2] & 0o170000 != 0o100000 || st.st_size < 0 || u64(st.st_size) > u64(max(int)) {
		return {}
	}
	fd := posix.open(name, {.NOFOLLOW, .CLOEXEC})
	if fd < 0 {return {}}
	opened: posix.stat_t
	ok := posix.fstat(fd, &opened) == .OK && opened.st_dev == st.st_dev &&
		opened.st_ino == st.st_ino && opened.st_size == st.st_size
	data: []byte
	if ok {
		buf, err := make([]byte, int(st.st_size), data_allocator)
		ok = err == nil && len(buf) == int(st.st_size)
		data = buf
	}
	for got := 0; ok && got < len(data); {
		source := posix.FD(-1) if fault == .Read else fd
		n := posix.read(source, raw_data(data[got:]), uint(len(data)) - uint(got))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {
			ok = false
			break
		}
		got += int(n)
	}
	if ok {
		extra: byte
		for {
			n := posix.read(fd, &extra, 1)
			if n < 0 && posix.errno() == .EINTR {continue}
			ok = n == 0
			break
		}
	}
	if posix.close(fd) != .OK || !ok {
		delete(data, data_allocator)
		return {}
	}
	return {presence = .Present, shape = shape, data = string(data)}
}

observed :: proc(path: string, contents: bool, loc := #caller_location) -> File_State {
	state := observe_file(path, contents)
	if state.presence == .Error {
		fmt.eprintln("file observation failed:", path, loc)
		os.exit(1)
	}
	return state
}

// Older metadata-only callers compare against a zero shape for absence.
described :: proc(path: string, loc := #caller_location) -> [4]u64 {
	return observed(path, false, loc).shape
}

bytes_of :: proc(path: string, loc := #caller_location) -> string {
	state := observed(path, true, loc)
	if state.presence != .Present {
		fmt.eprintln("expected present file:", path, loc)
		os.exit(1)
	}
	return state.data
}

plant :: proc(path, data: string, mode: u16) -> bool {
	if os.write_entire_file(path, data) != nil {
		return false
	}
	return posix.chmod(cpath(path), transmute(posix.mode_t)mode) == .OK
}

moved :: proc(from, to: string) -> bool {
	return posix.rename(cpath(from), cpath(to)) == 0
}

tamper_step :: proc(data: rawptr, at: cache.Admission_Step, name: string) {
	x := (^Admission)(data)
	if at != x.at {
		return
	}
	x.ran += 1
	x.name = strings.clone(name, context.temp_allocator)
	path := join(x.root, name)
	switch x.tamper {
	case .Swap_Seed:
		x.done = moved(path, join(x.root, "moved")) && plant(path, RIVAL, 0o600)
	case .Take_Destination:
		x.done = plant(join(x.root, "c.cache.sqlite"), RIVAL, 0o600)
	case .Reuse_Stage_Name:
		x.done = plant(path, RIVAL, 0o600)
	case .Substitute_Database:
		x.done = moved(path, join(x.root, "moved")) && plant(path, bytes_of(join(x.root, "moved")), 0o644)
	case .Link_Database:
		x.done = posix.link(cpath(path), cpath(join(x.root, "extra"))) == .OK
	case .Add_Wal:
		x.done = plant(strings.concatenate({path, "-wal"}, context.temp_allocator), "", 0o600)
	case .Add_Shm:
		x.done = plant(strings.concatenate({path, "-shm"}, context.temp_allocator), "", 0o600)
	case .Add_Journal:
		x.done = plant(strings.concatenate({path, "-journal"}, context.temp_allocator), "", 0o600)
	case .Widen_Journal:
		x.done = posix.chmod(cpath(strings.concatenate({path, "-journal"}, context.temp_allocator)), transmute(posix.mode_t)u16(0o644)) == .OK
	case .Remove_Journal:
		x.done = posix.unlink(cpath(strings.concatenate({path, "-journal"}, context.temp_allocator))) == .OK
	case .Move_Root:
		x.done = moved(x.root, strings.concatenate({x.root, ".moved"}, context.temp_allocator)) && moved(x.spare, x.root)
	}
}

// One put with the hook armed. A refused one has nothing to release.
tampered_put :: proc(store: cache.Store, x: ^Admission) -> cache.Error {
	hooked := store
	hooked.on_step, hooked.step_data = tamper_step, x
	result, err := cache.put(hooked, "c", "s", {entry("z")}, NOW)
	cache.destroy_result(&result)
	return err
}

seed_refusals :: proc(root: string) {
	for tamper in ([]Tamper{.Swap_Seed, .Take_Destination, .Reuse_Stage_Name}) {
		store := subdir(root, fmt.tprintf("seed-%v", tamper))
		leaf := join(store.root, "c.cache.sqlite")
		x := Admission{root = store.root, tamper = tamper, at = .Seed_Installed if tamper == .Reuse_Stage_Name else .Seed_Synced}
		err := tampered_put(store, &x)
		check(x.ran == 1 && x.done, fmt.tprintf("%v did not run", tamper))
		stage := join(store.root, x.name)
		#partial switch tamper {
		case .Swap_Seed:
			check(err == .Foreign_Database, "swapped seed accepted")
			check(observed(leaf, false).presence == .Absent, "an unrelated file was installed")
			check(bytes_of(stage) == RIVAL, "the rival stage was removed")
		case .Take_Destination:
			check(err == .Foreign_Database, "rival destination accepted")
			check(bytes_of(leaf) == RIVAL, "the rival destination changed")
			check(observed(stage, false).presence == .Absent, "the unused stage stayed")
			check(posix.unlink(cpath(leaf)) == .OK, "remove the rival")
		case .Reuse_Stage_Name:
			check(err == .None, "seed with a reused stage name")
			check(bytes_of(stage) == RIVAL, "the later occupant of the stage name was removed")
		}
		_, retry := store_rows(store, "c", "s", {entry("a")})
		check(retry == .None && statuses(store, "c", "s", {"a"}) == "hit", fmt.tprintf("%v retry", tamper))
	}
}

// Nothing may change, not even a mode, between inspection and the writable open.
drift_refusals :: proc(root: string) {
	for tamper in ([]Tamper{.Substitute_Database, .Link_Database, .Add_Wal, .Add_Shm, .Add_Journal, .Widen_Journal, .Remove_Journal}) {
		store := subdir(root, fmt.tprintf("drift-%v", tamper))
		leaf := join(store.root, "c.cache.sqlite")
		journal := strings.concatenate({leaf, "-journal"}, context.temp_allocator)
		revision, seeded := store_rows(store, "c", "s", {entry("a")})
		check(seeded == .None, "seed row")
		check(posix.chmod(cpath(leaf), transmute(posix.mode_t)u16(0o644)) == .OK, "widen the database")
		if tamper == .Widen_Journal || tamper == .Remove_Journal {
			check(plant(journal, "", 0o600), "empty journal")
		}
		kept := bytes_of(leaf)
		x := Admission{root = store.root, tamper = tamper, at = .Inspected}
		err := tampered_put(store, &x)
		check(x.ran == 1 && x.done, fmt.tprintf("%v did not run", tamper))
		check(err == .Foreign_Database, fmt.tprintf("%v: %v", tamper, err))
		check(bytes_of(leaf) == kept && described(leaf)[2] == 0o100644, fmt.tprintf("%v: the database changed", tamper))
		#partial switch tamper {
		case .Substitute_Database:
			check(bytes_of(join(store.root, "moved")) == kept, "the original changed")
		case .Link_Database:
			check(described(join(store.root, "extra"))[2] == 0o100644, "the linked file changed")
			check(posix.unlink(cpath(join(store.root, "extra"))) == .OK, "remove the link")
		case .Add_Wal, .Add_Shm, .Add_Journal:
			suffix := "-wal" if tamper == .Add_Wal else "-shm" if tamper == .Add_Shm else "-journal"
			side := strings.concatenate({leaf, suffix}, context.temp_allocator)
			check(described(side)[2] == 0o100600 && bytes_of(side) == "", "the planted side file changed")
			check(posix.unlink(cpath(side)) == .OK, "remove the side file")
		case .Widen_Journal:
			check(described(journal)[2] == 0o100644, "the journal mode was restored")
			check(posix.chmod(cpath(journal), transmute(posix.mode_t)u16(0o600)) == .OK, "narrow the journal")
		}
		// A healthy admission tightens the mode and keeps the row.
		unchanged(store, revision, "the row after a refused admission")
		check(described(leaf)[2] == 0o100600, "healthy tightening")
	}
}

// The database and its side files. Only a missing name counts as absent.
cache_files :: proc(root: string) -> (files: [4]File_State) {
	for suffix, i in ([]string{"", "-wal", "-shm", "-journal"}) {
		path := join(root, strings.concatenate({"c.cache.sqlite", suffix}, context.temp_allocator))
		files[i] = observed(path, true)
	}
	return
}

file_observations :: proc(root: string) {
	folder := subdir(root, "observe-files").root
	empty, full := join(folder, "empty"), join(folder, "full")
	check(plant(empty, "", 0o600) && plant(full, "contents", 0o600), "file observation fixtures")
	missing := observe_file(join(folder, "missing"), true)
	blank, populated := observe_file(empty, true), observe_file(full, true)
	check(missing.presence == .Absent, "missing file")
	check(blank.presence == .Present && blank.data == "", "empty file")
	check(populated.presence == .Present && populated.data == "contents", "populated file")
	for refused in ([]File_State{
		observe_file(join(empty, "child"), true),
		observe_file(full, true, .Lookup),
		observe_file(full, true, .Read),
		observe_file(full, true, path_allocator = mem.nil_allocator()),
		observe_file(full, true, data_allocator = mem.nil_allocator()),
	}) {
		check(refused.presence == .Error && refused.data == "", "failed observation with an empty legacy projection")
	}
}

// The root moves after inspection, before the mode is narrowed, or before the
// writable open. Neither cache may change in any way.
moved_root_refusal :: proc(root: string) {
	for at in ([]cache.Admission_Step{.Inspected, .Writable_Open}) {
		store := subdir(root, fmt.tprintf("pinned-root-%v", at))
		spare := subdir(root, fmt.tprintf("pinned-spare-%v", at))
		_, seeded := store_rows(store, "c", "s", {entry("a")})
		_, other := store_rows(spare, "c", "s", {entry("b")})
		check(seeded == .None && other == .None, "two caches")
		leaf := join(store.root, "c.cache.sqlite")
		// Only a database that is still to be narrowed shows an early chmod.
		if at == .Inspected {
			check(posix.chmod(cpath(leaf), transmute(posix.mode_t)u16(0o644)) == .OK, "widen the database")
		}
		own, theirs := cache_files(store.root), cache_files(spare.root)
		check(own[0].shape[2] == (0o100644 if at == .Inspected else 0o100600), "the mode before the move")

		x := Admission{root = store.root, spare = spare.root, tamper = .Move_Root, at = at}
		err := tampered_put(store, &x)
		check(x.ran == 1 && x.done, fmt.tprintf("%v: the root was not moved", at))
		check(err == .Foreign_Database, fmt.tprintf("%v: %v", at, err))
		away := strings.concatenate({store.root, ".moved"}, context.temp_allocator)
		check(cache_files(store.root) == theirs, fmt.tprintf("%v: the substitute cache changed", at))
		check(cache_files(away) == own, fmt.tprintf("%v: the moved cache changed", at))

		check(moved(store.root, spare.root) && moved(away, store.root), "restore the roots")
		_, retry := store_rows(store, "c", "s", {entry("z")})
		check(retry == .None && statuses(store, "c", "s", {"a", "z"}) == "hit hit", "retry after restoration")
		check(described(leaf)[2] == 0o100600, "healthy tightening")
		check(statuses(spare, "c", "s", {"b", "z"}) == "hit miss", "the other cache was written")
	}
}

// The CLI checks read these stores under the real clock, so fault rows use it.
current :: proc(key: string) -> (row: cache.Put, now: i64) {
	now = time.to_unix_nanoseconds(time.now()) / 1_000_000
	row = entry(key)
	row.fetched_at = policy.format_ms(now, context.temp_allocator)
	return
}

fault :: proc(root: string, point: cache.Fault) {
	// Exits inside the write.
	store := cache.Store{root = root, fault = point}
	id := "crash" if point == .Before_Publish else "staged"
	row, now := current("interrupted")
	_, _ = store_rows(store, id, "s", {row}, now)
	fmt.eprintln("fault point was not reached")
	os.exit(1)
}

main :: proc() {
	if len(os.args) == 5 && os.args[1] == "plans" {
		plans(os.args[2], os.args[3], os.args[4])
		return
	}
	if len(os.args) != 3 {
		os.exit(2)
	}
	mode, root := os.args[1], os.args[2]
	switch mode {
	case "fault-publish":
		fault(root, .Before_Publish)
	case "fault-commit":
		// An admitted database exists before the interrupted write.
		row, now := current("kept")
		_, err := store_rows({root = root}, "staged", "s", {row}, now)
		if err != .None {
			os.exit(1)
		}
		fault(root, .Before_Commit)
	}
	refusals := mode == "fault-refusals"
	if mode != "scenarios" && !refusals {
		os.exit(2)
	}
	if refusals && !cache.CACHE_FAULTS {
		fmt.eprintln("fault-refusals needs a CACHE_FAULTS build")
		os.exit(1)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	if refusals {
		array_refusals(root)
		file_observations(root)
		seed_refusals(root)
		drift_refusals(root)
		moved_root_refusal(root)
		allocation_refusals(root)
		bounded_eviction(root)
		lost_victims(root)
		refused_commit(root)
		payload_evidence(root)
		invalid_roots(root)
		lookup_failures(root)
		inspection_closes(root)
		bounded_reconcile(root)
		nested_releases(root)
		nested_aliases(root)
	} else {
		golden(root)
		rollback(root)
		eviction(root)
		exchange(root)
		maintenance(root)
		workflows(root)
		lifecycle(root)
		expired_reason(root)
		arena_refusals(root)
		decoder_refusals()
		ties_across_pages(root)
		binary_across_pages(root)
		protected_prefix(root)
		sizes(root)
		last_year(root)
		content_identity(root)
		regressed_counter(root)
		expiry_index(root)
		protection_domain(root)
		stored_fields(root)
		mixed_aliases(root)
		late_oversize(root)
	}
	for _, leak in track.allocation_map {
		fmt.eprintln("leak", leak.location, leak.size)
	}
	if failures != 0 || len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		os.exit(1)
	}
	fmt.println("cache refusals ok" if refusals else "cache consumer ok")
}
