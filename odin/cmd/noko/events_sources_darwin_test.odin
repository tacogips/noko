#+test
#+build darwin
package main

import "core:mem/virtual"
import "core:sys/posix"
import "core:testing"
import evs "../../eventsserve"

@(test)
events_sources_checkpoint_reopen_and_ownership :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) do return
	defer ees_box_close(&box)
	root := box.config.root_fd
	a := virtual.arena_allocator(&box.arena)
	host := Ees_Sources{dir = root, allocator = context.allocator}
	r := Ees_Reader{binding = {id = "s"}, store = {lock = -1}}
	r.store.binding = evs.digest_fields({"s", "identity"})
	defer {
		if r.store.lock >= 0 do _ = posix.close(posix.FD(r.store.lock))
		delete(r.store.data, host.allocator)
	}
	if !testing.expect(t, ees_checkpoint_open(&host, &r, a)) do return
	other := Ees_Reader{binding = r.binding, store = {lock = -1, binding = r.store.binding}}
	testing.expect(t, !ees_checkpoint_open(&host, &other, a))
	if other.store.lock >= 0 do _ = posix.close(posix.FD(other.store.lock))
	batch := "1111111111111111111111111111111111111111111111111111111111111111"
	event := `{"source_id":"s","event_id":"e1","occurred_at":1,"payload":{}}`
	pending := Ees_Checkpoint{batch = batch, rules = `["r1"]`, candidate = {generation = 2, inventory = "[]"},
		position = {generation = 1, inventory = "[]"}}
	pending.events = make([dynamic]string, a)
	if _, err := append(&pending.events, event); err != nil {
		testing.expect(t, false, "fixture allocation")
		return
	}
	for marker in ([]string{"", "in-flight", ""}) {
		pending.marker = marker
		if !testing.expect(t, ees_checkpoint_save(&host, &r.store, pending, a)) do return
		testing.expect_value(t, posix.close(posix.FD(r.store.lock)), posix.result.OK)
		r.store.lock = -1
		host.bytes -= len(r.store.data)
		delete(r.store.data, host.allocator)
		r.store.data = nil
		if !testing.expect(t, ees_checkpoint_open(&host, &r, a)) do return
		value, ok := ees_checkpoint(&r.store, a)
		if !testing.expect(t, ok && len(value.events) == 1) do return
		testing.expect_value(t, value.marker, marker)
		testing.expect_value(t, value.position, pending.position)
		testing.expect_value(t, value.candidate, pending.candidate)
		testing.expect_value(t, value.events[0], event)
		testing.expect(t, !evs.source_commit_allowed(len(value.events) - value.head, value.marker != ""))
	}
	testing.expect(t, ees_checkpoint_save(&host, &r.store, {position = pending.candidate}, a))
	reopened, ok := ees_checkpoint(&r.store, a)
	testing.expect(t, ok && reopened.position == pending.candidate && reopened.batch == "")
}

@(test)
events_sources_checkpoint_refused_allocations :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) do return
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	host := Ees_Sources{dir = -1, allocator = context.allocator, read_only = true}
	store := Ees_Source_Store{dir = -1, lock = -1}
	stable := Ees_Checkpoint{position = {generation = 1, inventory = "[]"}}
	if !testing.expect(t, ees_checkpoint_save(&host, &store, stable, a)) do return
	defer delete(store.data, host.allocator)
	original := evs.digest_bytes(store.data)
	replacement := Ees_Checkpoint{position = {generation = 2, inventory = `[["another","hash"]]`}}
	completed := false
	for ordinal in 1 ..= 128 {
		virtual.arena_free_all(&scratch)
		refusal := Ees_Refusing{backing = a, fail_at = ordinal, sticky = true}
		written := ees_checkpoint_save(&host, &store, replacement, ees_refusing_allocator(&refusal))
		if !refusal.refused {
			testing.expect(t, written)
			completed = true
			break
		}
		testing.expect(t, !written && evs.digest_bytes(store.data) == original)
	}
	if !testing.expect(t, completed) do return
	published := evs.digest_bytes(store.data)
	owner := Ees_Refusing{backing = context.allocator, fail_at = 1}
	host.allocator = ees_refusing_allocator(&owner)
	written := ees_checkpoint_save(&host, &store, stable, a)
	host.allocator = context.allocator
	testing.expect(t, owner.refused && !written && evs.digest_bytes(store.data) == published)
	parsed, ok := ees_checkpoint(&store, a)
	testing.expect(t, ok && parsed.position == replacement.position)
}
