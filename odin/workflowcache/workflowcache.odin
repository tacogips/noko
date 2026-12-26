#+build darwin
// Workflow cache built-ins. The host grants the workflow identity, scopes and
// maintenance ids. Authored requests never choose a root or an owner.
package workflowcache

import cache "../cache"
import policy "../cachepolicy"
import "core:mem"
import "core:strings"
import "core:time"

INPUT_LIMIT :: 1_000_000
DEFAULT_CACHE :: "retrieval-cache"

// Nil procedures select the system clocks.
Host :: struct {
	store:           cache.Store, // chosen by the host
	workflow_id:     string,
	allowed_scopes:  []string,
	maintenance_ids: []string,
	now_data:        rawptr,
	now_ms:          proc(data: rawptr) -> i64,
	monotonic:       cache.Clock,
	// nil in production. The allocation fault tests make memory run out here.
	probe:           Probe,
	probe_data:      rawptr, // lifetime: the caller's, for one execute
}

// Where a call stands after its store operation: before the response is
// encoded, and before it is copied to the caller.
Stage :: enum u8 {Encoding, Cloning}
Probe :: #type proc(data: rawptr, stage: Stage, latch: ^policy.Latch)

@(private)
reach :: proc(host: Host, stage: Stage, latch: ^policy.Latch) {
	if host.probe != nil {host.probe(host.probe_data, stage, latch)}
}

// input and config are JSON documents. An empty config means none.
Request :: struct {
	builtin:     string,
	workflow_id: string,
	input:       string,
	config:      string,
	version:     Maybe(string),
	cancelled:   bool,
}

is_cache_builtin :: proc(id: string) -> bool {
	switch id {
	case "noko/cache-configure", "noko/cache-exchange", "noko/cache-put", "noko/cache-get", "noko/cache-delete",
	     "noko/cache-prune", "noko/cache-protect", "noko/cache-reconcile", "noko/cache-maintain":
		return true
	}
	return false
}

// handled false leaves an unrelated call for the caller to delegate. The
// output belongs to allocator and is released with delete. A response that ran
// out of memory is .Io with no output; a write may then have committed, and it
// is never repeated here.
execute :: proc(host: Host, request: Request, allocator := context.allocator) -> (output: string, handled: bool, err: cache.Error) {
	if !is_cache_builtin(request.builtin) {
		return "", false, .None
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	// A parse or a template that ran out of memory is silently short, so the
	// latch is tested before every call that stores what they built.
	latch := policy.Latch{backing = mem.dynamic_arena_allocator(&arena)}
	context.allocator = policy.latch_allocator(&latch)
	text, run_err := run(host, request, &latch)
	if run_err != .None {
		return "", true, run_err
	}
	// An encoding that ran out of memory is silently short.
	if latch.failed {return "", true, .Io}
	reach(host, .Cloning, &latch)
	out, clone_err := strings.clone(text, allocator)
	if clone_err != nil {return "", true, .Io}
	return out, true, .None
}

@(private)
Call :: struct {
	input:  policy.Value,
	config: policy.Value,
}

// Rendered config takes precedence over input.
@(private)
field :: proc(call: Call, key: string) -> (policy.Value, bool) {
	if value, ok := policy.member(call.config, key); ok {
		return value, true
	}
	return policy.member(call.input, key)
}

@(private)
text :: proc(call: Call, key: string) -> (string, bool) {
	value, ok := field(call, key)
	if !ok || value.kind != .String || len(strings.trim_space(value.text)) == 0 {
		return "", false
	}
	return value.text, true
}

@(private)
integer :: proc(call: Call, key: string, fallback: i64) -> (i64, bool) {
	value, ok := field(call, key)
	if !ok {
		return fallback, true
	}
	return policy.integer(value)
}

@(private)
contains :: proc(list: []string, wanted: string) -> bool {
	for item in list {
		if item == wanted {
			return true
		}
	}
	return false
}

// An object within the input budget that names no root or owner.
@(private)
authored :: proc(source: string) -> (value: policy.Value, ok: bool) {
	if len(source) > 4 * INPUT_LIMIT {
		return
	}
	value = policy.parse(source) or_return
	if value.kind != .Object || len(policy.canonical(value)) > INPUT_LIMIT {
		return value, false
	}
	for name in ([]string{"cacheRoot", "root", "owner", "storeId"}) {
		if _, found := policy.member(value, name); found {
			return value, false
		}
	}
	return value, true
}

@(private)
run :: proc(host: Host, request: Request, latch: ^policy.Latch) -> (string, cache.Error) {
	version, has_version := request.version.?
	if host.workflow_id == "" || request.workflow_id != host.workflow_id || request.cancelled || (has_version && version != "1") {
		return "", .Invalid
	}
	input, input_ok := authored(request.input)
	config, config_ok := authored(request.config if request.config != "" else "{}")
	if !input_ok || !config_ok {
		return "", .Invalid
	}
	budget := INPUT_LIMIT
	rendered, rendered_ok := policy.render(config, input, &budget, 0, INPUT_LIMIT)
	if !rendered_ok {
		return "", .Invalid
	}
	call := Call{input, rendered}
	now: i64
	if host.now_ms != nil {
		now = host.now_ms(host.now_data)
	} else {
		now = time.to_unix_nanoseconds(time.now()) / 1_000_000
	}
	if request.builtin == "noko/cache-maintain" {
		return maintain(host, call, now, latch)
	}
	cache_id, has_id := text(call, "cacheId")
	if !has_id {
		cache_id = DEFAULT_CACHE
	}
	scope, has_scope := text(call, "scope")
	if !has_scope {
		scope = host.workflow_id
	}
	if policy.reserved_name(cache_id) || policy.reserved_name(scope) || (scope != host.workflow_id && !contains(host.allowed_scopes, scope)) {
		return "", .Invalid
	}
	if request.builtin == "noko/cache-exchange" {
		return exchange(host, call, cache_id, scope, now, latch)
	}
	return mutate(host, call, request.builtin, cache_id, scope, now, latch)
}

@(private)
maintain :: proc(host: Host, call: Call, now: i64, latch: ^policy.Latch) -> (string, cache.Error) {
	value, has_ids := field(call, "cacheIds")
	ids, ids_ok := cache.decode_keys(value)
	if !has_ids || !ids_ok {
		return "", .Invalid
	}
	for id in ids {
		if !contains(host.maintenance_ids, id) {
			return "", .Invalid
		}
	}
	seconds: f64 = 120
	if duration, ok := field(call, "maxDurationSeconds"); ok {
		#partial switch duration.kind {
		case .Float:
			seconds = duration.float
		case .Int:
			whole, fits := policy.integer(duration)
			if !fits {
				return "", .Invalid
			}
			seconds = f64(whole)
		case:
			return "", .Invalid
		}
	}
	if !(seconds > 0 && seconds <= 3600) {
		return "", .Invalid
	}
	nanoseconds := max(i64(seconds * 1e9), 1)
	if latch.failed {return "", .Io}
	report, err := cache.maintain(host.store, ids, now, nanoseconds, host.monotonic)
	if err != .None {
		return "", err
	}
	defer cache.destroy_maintenance(&report)
	if report.status == "failed" {
		return "", .Io
	}
	reach(host, .Encoding, latch)
	return cache.encode_maintenance(report), .None
}

@(private)
exchange :: proc(host: Host, call: Call, cache_id, scope: string, now: i64, latch: ^policy.Latch) -> (string, cache.Error) {
	expected_value, has_expected := field(call, "expectedRevision")
	if !has_expected || (expected_value.kind != .Null && expected_value.kind != .String) {
		return "", .Invalid
	}
	expected: Maybe(string)
	if expected_value.kind == .String {
		expected = expected_value.text
	}
	key, has_key := text(call, "key")
	fetched, has_fetched := text(call, "fetchedAt")
	payload, has_payload := field(call, "payload")
	max_output, max_ok := integer(call, "maxOutputBytes", cache.MAXIMUM_FRAME_BYTES)
	if !has_key || !has_fetched || !has_payload || !max_ok {
		return "", .Invalid
	}
	entry := cache.Put{key = key, fetched_at = fetched, payload = policy.canonical(payload)}
	if latch.failed {return "", .Io}
	revision, err := cache.exchange(host.store, cache_id, scope, entry, expected, now, max_output)
	if err != .None {
		return "", err
	}
	reach(host, .Encoding, latch)
	return strings.concatenate({`{"revision":"`, string(revision[:]), `"}`}), .None
}

@(private)
mutate :: proc(host: Host, call: Call, builtin, cache_id, scope: string, now: i64, latch: ^policy.Latch) -> (string, cache.Error) {
	result: cache.Result
	err: cache.Error
	// A single key needs no allocation. These outlive the synchronous cache call.
	one_put: [1]cache.Put
	one_key: [1]string
	one_reference: [1]cache.Reference
	switch builtin {
	case "noko/cache-configure":
		ttl, ttl_ok := integer(call, "ttlSeconds", policy.DEFAULT_TTL_SECONDS)
		capacity, capacity_ok := integer(call, "maxBytes", policy.DEFAULT_CAPACITY)
		if !ttl_ok || !capacity_ok {
			return "", .Invalid
		}
		if latch.failed {return "", .Io}
		result, err = cache.configure(host.store, cache_id, {ttl, capacity}, now)
	case "noko/cache-prune":
		if latch.failed {return "", .Io}
		result, err = cache.prune(host.store, cache_id, now)
	case "noko/cache-put":
		entries: []cache.Put
		if value, ok := field(call, "entries"); ok {
			decoded, decoded_ok := cache.decode_puts(value)
			if !decoded_ok {
				return "", .Invalid
			}
			entries = decoded
		} else {
			key, has_key := text(call, "key")
			fetched, has_fetched := text(call, "fetchedAt")
			payload, has_payload := field(call, "payload")
			if !has_key || !has_fetched || !has_payload {
				return "", .Invalid
			}
			one_put[0] = {key = key, fetched_at = fetched, payload = policy.canonical(payload)}
			entries = one_put[:]
		}
		references: Maybe(string)
		if value, ok := field(call, "retainedReferences"); ok {
			references = policy.canonical(value)
		}
		if latch.failed {return "", .Io}
		result, err = cache.put(host.store, cache_id, scope, entries, now, references)
	case "noko/cache-get":
		wanted: []string
		if value, ok := field(call, "keys"); ok {
			decoded, decoded_ok := cache.decode_keys(value)
			if !decoded_ok {
				return "", .Invalid
			}
			wanted = decoded
		} else {
			key, has_key := text(call, "key")
			if !has_key {
				return "", .Invalid
			}
			one_key[0] = key
			wanted = one_key[:]
		}
		max_output, max_ok := integer(call, "maxOutputBytes", cache.MAXIMUM_FRAME_BYTES)
		if !max_ok {
			return "", .Invalid
		}
		if latch.failed {return "", .Io}
		result, err = cache.get(host.store, cache_id, scope, wanted, now, max_output)
	case "noko/cache-delete":
		entries: []cache.Reference
		if value, ok := field(call, "entries"); ok {
			decoded, decoded_ok := cache.decode_references(value)
			if !decoded_ok {
				return "", .Invalid
			}
			entries = decoded
		} else {
			key, has_key := text(call, "key")
			revision, has_revision := text(call, "expectedRevision")
			if !has_key || !has_revision {
				return "", .Invalid
			}
			one_reference[0] = {key, revision}
			entries = one_reference[:]
		}
		if latch.failed {return "", .Io}
		result, err = cache.delete_entries(host.store, cache_id, scope, entries, now)
	case "noko/cache-protect":
		value, has_entries := field(call, "entries")
		entries, entries_ok := cache.decode_protections(value)
		if !has_entries || !entries_ok {
			return "", .Invalid
		}
		if latch.failed {return "", .Io}
		result, err = cache.protect(host.store, cache_id, scope, entries, now)
	case "noko/cache-reconcile":
		value, has_references := field(call, "references")
		if !has_references {
			return "", .Invalid
		}
		snapshot := policy.canonical(value)
		if latch.failed {return "", .Io}
		result, err = cache.reconcile(host.store, cache_id, scope, snapshot, now)
	case:
		return "", .Invalid
	}
	if err != .None {
		return "", err
	}
	defer cache.destroy_result(&result)
	reach(host, .Encoding, latch)
	return cache.encode_result(result), .None
}
