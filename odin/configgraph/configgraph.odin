// Package configgraph holds the pure grant and one-use decisions of
// `noko workflow serve --configuration`. It works on bounded value copies and
// imports nothing. The host and the replay runner call the same procedures.
package configgraph

// Targeted negative control for the replay gate. Production builds leave this
// empty. The accepted value is read_writes.
@(private)
MUTANT :: #config(CONFIGGRAPH_MUTANT, "")

// The sole capability chosen at launch.
Grant :: enum u8 {
	None,
	Read,
	Update_Appearance,
}

Kind :: enum u8 {
	Query,
	Mutation,
}

Root :: enum u8 {
	Other,
	Configuration,
	Update_Appearance,
}

// One launch. Every counter is at most one.
Gate :: struct {
	grant:      Grant,
	generation: u64,
	attempts:   u8,
	dispatches: u8,
	replies:    u8,
	settled:    bool,
	confirmed:  bool,
	retired:    bool,
}

gate_init :: proc "contextless" (g: ^Gate, grant: Grant, generation: u64) -> bool {
	g^ = {}
	if grant == .None || generation == 0 {return false}
	g.grant, g.generation = grant, generation
	return true
}

@(private)
live :: proc "contextless" (g: ^Gate, generation: u64) -> bool {
	return g.grant != .None && !g.retired && g.generation == generation
}

// Reserve the one attempt. A rejected or lost request keeps it spent.
gate_reserve :: proc "contextless" (g: ^Gate, generation: u64) -> bool {
	if !live(g, generation) || g.attempts != 0 {return false}
	g.attempts = 1
	return true
}

// Exactly the granted root with its own operation kind.
gate_allows :: proc "contextless" (g: ^Gate, generation: u64, kind: Kind, root: Root) -> bool {
	if !live(g, generation) {return false}
	switch g.grant {
	case .Read:
		if MUTANT == "read_writes" && kind == .Mutation && root == .Update_Appearance {return true}
		return kind == .Query && root == .Configuration
	case .Update_Appearance:
		return kind == .Mutation && root == .Update_Appearance
	case .None:
		return false
	}
	return false
}

// The one owner call of a launch. It needs a reserved attempt and the grant.
gate_dispatch :: proc "contextless" (g: ^Gate, generation: u64, kind: Kind, root: Root) -> bool {
	if !gate_allows(g, generation, kind, root) || g.attempts != 1 || g.dispatches != 0 {return false}
	g.dispatches = 1
	return true
}

// Record how the owner call ended. It is absorbing.
gate_settle :: proc "contextless" (g: ^Gate, generation: u64, confirmed: bool) -> bool {
	if !live(g, generation) || g.dispatches != 1 || g.settled {return false}
	g.settled, g.confirmed = true, confirmed
	return true
}

// One success reply, only after a confirmed owner result.
gate_reply :: proc "contextless" (g: ^Gate, generation: u64) -> bool {
	if !live(g, generation) || !g.confirmed || g.replies != 0 {return false}
	g.replies = 1
	return true
}

gate_retire :: proc "contextless" (g: ^Gate) {
	g.retired = true
}
