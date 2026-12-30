// The one grant value of a run with steps (docs/migration/noko-step-union.md
// sections 4 and 4.1): the canonical order of every step authority, the one
// function that seals it and, in admit.odin, the one rule that compares it.
// Pure: no IO, no allocation and only core packages.
package stepgrant

import "core:crypto/sha2"

// The byte of a section is the stored node kind that needs it. Git_Push has no
// section of its own: it is the second field of Git.
Authority :: enum u8 {
	Agent     = 3,
	Command   = 4,
	Records   = 7,
	Plugin    = 8,
	Container = 9,
	Git       = 11,
	Git_Push  = 15,
}
Needs :: bit_set[Authority; u16]
ALL :: Needs{.Agent, .Command, .Records, .Plugin, .Container, .Git, .Git_Push}

Agent :: struct {
	executable, working_dir, home, model: string,
}

Allowance :: struct {
	kind: u8,
	name: string,
}

// lifetime: every string and slice borrows the caller for one call.
Grant :: struct {
	given:       Needs,
	agent:       Agent,
	command_dir: string,
	records_dir: string,
	allowances:  []Allowance, // sorted by kind, then name, no duplicate
	plugin_dir:  string,
	targets:     [][32]u8, // sorted, no duplicate (target_value)
	endpoint:    string,
	repo:        string,
}

MAX_FIELD :: 4096

COMMAND_TAG :: "noko-command-grant-1"
GRANT_TAG :: "noko-step-grant-1"
TARGET_TAG :: "noko-step-target-1"

// The stored form of a need set: bit k is the authority with kind byte k. The
// compiler numbers the bits of a bit_set from its lowest value, so a transmute
// would not give these.
bits :: proc "contextless" (n: Needs) -> (out: u16) {
	for a in Authority {
		if a in n {out |= u16(1) << u8(a)}
	}
	return
}

// The inverse of bits. ok is false for a bit that names no authority.
from_bits :: proc "contextless" (value: u16) -> (out: Needs, ok: bool) {
	for a in Authority {
		if value & (u16(1) << u8(a)) != 0 {out += {a}}
	}
	if bits(out) != value {return {}, false}
	return out, true
}

// Check the in-memory mask itself before converting it to wire bits. bits
// enumerates defined authorities, so it would silently discard forged holes.
valid_needs :: proc "contextless" (n: Needs) -> bool {
	return transmute(u16)n & ~transmute(u16)ALL == 0 && (.Git_Push not_in n || .Git in n)
}

@(private)
allowance_before :: proc "contextless" (a, b: Allowance) -> bool {
	return a.kind < b.kind || a.kind == b.kind && a.name < b.name
}

@(private)
target_before :: proc "contextless" (a, b: [32]u8) -> bool {
	for i in 0 ..< 32 {
		if a[i] != b[i] {return a[i] < b[i]}
	}
	return false
}

// A usable value: Git_Push only with Git, no data for an authority that is not
// given, sorted lists, no field above MAX_FIELD.
// Empty fields and empty lists are canonical: whether a value makes sense is
// checked by its own admission, not here.
canonical :: proc(g: ^Grant) -> bool {
	if g == nil || !valid_needs(g.given) {return false}
	agent := [4]string{g.agent.executable, g.agent.working_dir, g.agent.home, g.agent.model}
	for f in agent {
		if len(f) > MAX_FIELD || .Agent not_in g.given && len(f) > 0 {return false}
	}
	if len(g.command_dir) > MAX_FIELD || .Command not_in g.given && len(g.command_dir) > 0 {return false}
	if len(g.records_dir) > MAX_FIELD || .Records not_in g.given && (len(g.records_dir) > 0 || len(g.allowances) > 0) {
		return false
	}
	for entry, i in g.allowances {
		if len(entry.name) >= MAX_FIELD || i > 0 && !allowance_before(g.allowances[i - 1], entry) {return false}
	}
	if len(g.plugin_dir) > MAX_FIELD || .Plugin not_in g.given && (len(g.plugin_dir) > 0 || len(g.targets) > 0) {
		return false
	}
	for target, i in g.targets {
		if i > 0 && !target_before(g.targets[i - 1], target) {return false}
	}
	if len(g.endpoint) > MAX_FIELD || .Container not_in g.given && len(g.endpoint) > 0 {return false}
	if len(g.repo) > MAX_FIELD || .Git not_in g.given && len(g.repo) > 0 {return false}
	return true
}

@(private)
put_length :: proc(ctx: ^sha2.Context_256, n: int) {
	v := u32(n)
	b := [4]u8{u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
	sha2.update(ctx, b[:])
}

@(private)
put_bytes :: proc(ctx: ^sha2.Context_256, data: []u8) {
	if len(data) > 0 {sha2.update(ctx, data)}
}

@(private)
put_string :: proc(ctx: ^sha2.Context_256, s: string) {
	put_bytes(ctx, transmute([]u8)s)
}

// f(x): the length as 4 bytes little endian, then x.
@(private)
put_field :: proc(ctx: ^sha2.Context_256, s: string) {
	put_length(ctx, len(s))
	put_string(ctx, s)
}

// The head of one section: its kind byte and the length of its payload.
@(private)
section :: proc(ctx: ^sha2.Context_256, a: Authority, payload: int) {
	kind := [1]u8{u8(a)}
	sha2.update(ctx, kind[:])
	put_length(ctx, payload)
}

// Exactly the bytes that runs of agents only always stored.
agent_seal :: proc(present: bool, agent: Agent) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	mark := [1]u8{1 if present else 0}
	sha2.update(&ctx, mark[:])
	if present {
		put_field(&ctx, agent.executable)
		put_field(&ctx, agent.working_dir)
		put_field(&ctx, agent.home)
		put_field(&ctx, agent.model)
	}
	sha2.final(&ctx, out[:])
	return
}

// The one value a run stores and a resume compares. ok is false when g is not
// canonical; the caller then refuses.
seal :: proc(g: ^Grant) -> (value: [32]u8, ok: bool) {
	if !canonical(g) {return {}, false}
	ctx: sha2.Context_256
	// The bytes of the base: agents and commands only.
	if g.given - {.Agent, .Command} == {} {
		agent := agent_seal(.Agent in g.given, g.agent)
		if .Command not_in g.given {return agent, true}
		sha2.init_256(&ctx)
		put_string(&ctx, COMMAND_TAG)
		put_field(&ctx, g.command_dir)
		sha2.update(&ctx, agent[:])
		sha2.final(&ctx, value[:])
		return value, true
	}
	sha2.init_256(&ctx)
	put_string(&ctx, GRANT_TAG)
	// Sections in ascending kind byte.
	if .Agent in g.given {
		a := g.agent
		section(&ctx, .Agent, 16 + len(a.executable) + len(a.working_dir) + len(a.home) + len(a.model))
		put_field(&ctx, a.executable)
		put_field(&ctx, a.working_dir)
		put_field(&ctx, a.home)
		put_field(&ctx, a.model)
	}
	if .Command in g.given {
		section(&ctx, .Command, 4 + len(g.command_dir))
		put_field(&ctx, g.command_dir)
	}
	if .Records in g.given {
		payload := 4 + len(g.records_dir)
		for entry in g.allowances {payload += 5 + len(entry.name)}
		section(&ctx, .Records, payload)
		put_field(&ctx, g.records_dir)
		for entry in g.allowances {
			// One field: the kind byte, then the name.
			put_length(&ctx, 1 + len(entry.name))
			kind := [1]u8{entry.kind}
			sha2.update(&ctx, kind[:])
			put_string(&ctx, entry.name)
		}
	}
	if .Plugin in g.given {
		section(&ctx, .Plugin, 4 + len(g.plugin_dir) + 36 * len(g.targets))
		put_field(&ctx, g.plugin_dir)
		for i in 0 ..< len(g.targets) {
			digest := g.targets[i]
			put_length(&ctx, 32)
			sha2.update(&ctx, digest[:])
		}
	}
	if .Container in g.given {
		section(&ctx, .Container, 4 + len(g.endpoint))
		put_field(&ctx, g.endpoint)
	}
	if .Git in g.given {
		section(&ctx, .Git, 4 + len(g.repo) + 5)
		put_field(&ctx, g.repo)
		put_length(&ctx, 1)
		push := [1]u8{1 if .Git_Push in g.given else 0}
		sha2.update(&ctx, push[:])
	}
	sha2.final(&ctx, value[:])
	return value, true
}

// Binds the plugin id a plan asks for to the target it resolved to.
target_value :: proc(id: string, target_digest: [32]u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	put_string(&ctx, TARGET_TAG)
	put_field(&ctx, id)
	digest := target_digest
	sha2.update(&ctx, digest[:])
	sha2.final(&ctx, out[:])
	return
}

// In place. Sorts and returns the length of the kept prefix without duplicates.
sort_targets :: proc(targets: [][32]u8) -> int {
	for i in 1 ..< len(targets) {
		for k := i; k > 0 && target_before(targets[k], targets[k - 1]); k -= 1 {
			targets[k], targets[k - 1] = targets[k - 1], targets[k]
		}
	}
	n := 0
	for i in 0 ..< len(targets) {
		if n > 0 && targets[n - 1] == targets[i] {continue}
		targets[n] = targets[i]
		n += 1
	}
	return n
}

// In place. A repeated allowance stays and makes the grant not canonical.
sort_allowances :: proc(list: []Allowance) {
	for i in 1 ..< len(list) {
		for k := i; k > 0 && allowance_before(list[k], list[k - 1]); k -= 1 {
			list[k], list[k - 1] = list[k - 1], list[k]
		}
	}
}
