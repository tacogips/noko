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
	// Set by a listing: every identity, once. The list and the set live as long as
	// the rows of the call. An empty name then admits every name.
	every:         ^[dynamic]Offer,
	listed:        map[string]bool, // all six fields of an entry of every
	overflow:      bool, // more identities than INDEX_ROWS
}

// Called for every typed row, before deduplication and limits.
@(private)
watch_row :: proc(w: ^Offer_Watch, row: Value, registry, root: string) {
	name := text_of(row, "name")
	if !(w.every != nil && w.name == "") && name != w.name {return}
	version := text_of(row, "version")
	if w.version != "" && version != w.version {return}
	offer := Offer{registry, root, text_of(row, "directory"), text_of(row, "kind"), name, version}
	if w.matches == 0 {
		w.first, w.matches = offer, 1
	} else if offer != w.first {
		w.matches = 2
	}
	if w.every == nil {return}
	key := strings.concatenate({offer.registry, "\x00", offer.root, "\x00", offer.directory, "\x00", offer.kind, "\x00", offer.name, "\x00", offer.version})
	if key in w.listed {return}
	if len(w.every) >= INDEX_ROWS {
		w.overflow = true
		return
	}
	// A refused insert or append reaches the latch of the call.
	w.listed[key] = true
	append(w.every, offer)
}

// One evidence sample. Everything lives in the context allocator.
// ok: every scope was read without a problem. usable: the primary scope has a
// root; without one the other scope is not read. evidence is "" when the
// configuration root is absent. every is nil unless a listing collects into it.
@(private = "file")
offer_sample :: proc(query: Offer_Query, cwd, home: string, every: ^[dynamic]Offer = nil) -> (watch: Offer_Watch, evidence: string, usable, ok: bool) {
	stamp := strings.builder_make()
	primary, other := cwd, home
	if query.user_scope {primary, other = home, cwd}
	found := Offer_Watch{name = query.name, version = query.version, every = every}
	// lifetime: found outlives both Hits, which die with this call.
	first: Hits
	first.watch = &found
	primary_usable, problem := search_roots(primary, home, query.registry, &first, &stamp)
	if problem != "" {return}
	if primary_usable && query.all {
		second: Hits
		second.read = first.read
		second.watch = &found
		if _, failed := search_roots(other, home, query.registry, &second, &stamp); failed != "" {return}
	}
	return found, strings.to_string(stamp), primary_usable, true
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
	first, evidence, usable, read := offer_sample(query, cwd, home)
	same: bool
	if read {
		_, repeated, still_usable, ok := offer_sample(query, cwd, home)
		same = ok && still_usable == usable && repeated == evidence
	}
	if latch.failed {return {}, .Memory}
	if !read || !same || !usable {return {}, .Unreadable}
	switch first.matches {
	case 0: return {}, .Missing
	case 1:
	case: return {}, .Ambiguous
	}
	copied, ok := offer_copy(first.first, allocator)
	if !ok {return {}, .Memory}
	return copied, .Found
}

// Every distinct identity that the configured roots offer, in the order they are
// read. query.name "" means every name. Two samples must agree. .Missing: both
// samples read no usable root, or no match, and no offers. .Ambiguous is never
// returned: the caller sees both identities. The offers are released with
// offers_destroy.
find_offers :: proc(query: Offer_Query, cwd, home: string, allocator := context.allocator) -> (offers: []Offer, status: Offer_Status) {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return nil, .Memory}
	defer vmem.arena_destroy(&arena)
	return read_offers(query, cwd, home, vmem.arena_allocator(&arena), allocator)
}

offers_destroy :: proc(offers: []Offer, allocator := context.allocator) {
	for &offer in offers {offer_destroy(&offer, allocator)}
	delete(offers, allocator)
}

// find_offers over scratch, which holds both samples and is released as a whole
// by the caller.
@(private)
read_offers :: proc(query: Offer_Query, cwd, home: string, scratch, allocator: mem.Allocator) -> (offers: []Offer, status: Offer_Status) {
	if home == "" {return nil, .Unreadable}
	// lifetime: latch and scratch outlive every scratch container of this call.
	latch := Latch{backing = scratch}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	// lifetime: the lists borrow the rows of the samples, all held by scratch.
	listed := make([dynamic]Offer)
	repeated_list := make([dynamic]Offer)
	first, evidence, usable, read := offer_sample(query, cwd, home, &listed)
	same: bool
	if read {
		_, repeated, still_usable, ok := offer_sample(query, cwd, home, &repeated_list)
		same = ok && still_usable == usable && repeated == evidence
	}
	if latch.failed {return nil, .Memory}
	if !read || !same || first.overflow {return nil, .Unreadable}
	if !usable || len(listed) == 0 {return nil, .Missing}
	copies, err := make([]Offer, len(listed), allocator)
	if err != nil || len(copies) != len(listed) {return nil, .Memory}
	for offer, i in listed {
		copied, ok := offer_copy(offer, allocator)
		if !ok {
			offers_destroy(copies, allocator)
			return nil, .Memory
		}
		copies[i] = copied
	}
	return copies, .Found
}
