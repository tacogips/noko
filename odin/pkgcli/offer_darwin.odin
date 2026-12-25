#+build darwin
// Offline lookup of one package offer by name, from the roots `package search` reads.
// The identity it reports is what a guarded install compares. It grants nothing.
package pkgcli

import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"

// Where one offer comes from. Every text is owned by the caller's allocator.
Offer :: struct {
	registry:  string, // configured registry ID
	root:      string, // absolute local registry root
	directory: string, // package directory relative to root
	kind:      string, // "workflow", "plugin" or "combined"
	name:      string,
	version:   string, // as the root supplies it, "" when it supplies none
}

Offer_Query :: struct {
	name:       string, // exact package name
	version:    string, // "" admits any supplied version
	registry:   string, // ID or URL as `--registry` takes it, "" for all
	user_scope: bool, // the primary configuration is under home, not cwd
	all:        bool, // also read the other scope
}

Offer_Status :: enum u8 {
	Unreadable, // configuration or roots could not be read the same way twice
	Found,
	Missing,
	Ambiguous, // more than one identity matches; none is chosen
	Memory,
}

// The first matching identity and whether another one differs from it.
@(private)
Offer_Watch :: struct {
	name, version: string,
	first:         Offer, // borrows the rows of the call
	matches:       int, // 0, 1 or 2 for "more than one"
}

// Called for every typed row, before deduplication and limits.
@(private)
watch_row :: proc(w: ^Offer_Watch, row: Value, registry, root: string) {
	if text_of(row, "name") != w.name {return}
	version := text_of(row, "version")
	if w.version != "" && version != w.version {return}
	offer := Offer{registry, root, text_of(row, "directory"), text_of(row, "kind"), w.name, version}
	if w.matches == 0 {
		w.first, w.matches = offer, 1
	} else if offer != w.first {
		w.matches = 2
	}
}

// One evidence sample. Everything lives in the context allocator.
@(private = "file")
offer_sample :: proc(query: Offer_Query, cwd, home: string) -> (watch: Offer_Watch, evidence: string, ok: bool) {
	stamp := strings.builder_make()
	primary, other := cwd, home
	if query.user_scope {primary, other = home, cwd}
	found := Offer_Watch{name = query.name, version = query.version}
	// lifetime: found outlives both Hits, which die with this call.
	first: Hits
	first.watch = &found
	usable, problem := search_roots(primary, home, query.registry, &first, &stamp)
	if problem != "" || !usable {return}
	if query.all {
		second: Hits
		second.read = first.read
		second.watch = &found
		if _, failed := search_roots(other, home, query.registry, &second, &stamp); failed != "" {return}
	}
	return found, strings.to_string(stamp), true
}

offer_destroy :: proc(offer: ^Offer, allocator := context.allocator) {
	delete(offer.registry, allocator)
	delete(offer.root, allocator)
	delete(offer.directory, allocator)
	delete(offer.kind, allocator)
	delete(offer.name, allocator)
	delete(offer.version, allocator)
	offer^ = {}
}

@(private = "file")
offer_copy :: proc(from: Offer, allocator := context.allocator) -> (out: Offer, ok: bool) {
	copied: Offer
	defer if !ok {offer_destroy(&copied, allocator)}
	copied.registry = copy_text(from.registry, allocator) or_return
	copied.root = copy_text(from.root, allocator) or_return
	copied.directory = copy_text(from.directory, allocator) or_return
	copied.kind = copy_text(from.kind, allocator) or_return
	copied.name = copy_text(from.name, allocator) or_return
	copied.version = copy_text(from.version, allocator) or_return
	out = copied
	ok = true
	return out, ok
}

// Read the configured roots twice and report the single identity that matches. The
// offer is non-empty only on .Found and is released with offer_destroy.
find_offer :: proc(query: Offer_Query, cwd, home: string, allocator := context.allocator) -> (offer: Offer, status: Offer_Status) {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return {}, .Memory}
	defer vmem.arena_destroy(&arena)
	return read_offer(query, cwd, home, vmem.arena_allocator(&arena), allocator)
}

// find_offer over scratch, which holds both samples and is released as a whole by
// the caller.
@(private)
read_offer :: proc(query: Offer_Query, cwd, home: string, scratch, allocator: mem.Allocator) -> (offer: Offer, status: Offer_Status) {
	if query.name == "" {return {}, .Missing}
	if home == "" {return {}, .Unreadable}
	// lifetime: latch and scratch outlive every scratch container of this call.
	latch := Latch{backing = scratch}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	first, evidence, read := offer_sample(query, cwd, home)
	again, same: bool
	if read {
		_, repeated, ok := offer_sample(query, cwd, home)
		again, same = ok, ok && repeated == evidence
	}
	if latch.failed {return {}, .Memory}
	if !read || !again || !same {return {}, .Unreadable}
	switch first.matches {
	case 0: return {}, .Missing
	case 1:
	case: return {}, .Ambiguous
	}
	copied, ok := offer_copy(first.first, allocator)
	if !ok {return {}, .Memory}
	return copied, .Found
}
