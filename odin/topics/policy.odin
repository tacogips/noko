// Bounded delegation settings of one topic and the pure placement decision.
// Values are inline and owned, so no caller bytes are retained. These settings
// restrict delegation. They never grant launch, provider or remote authority.
package topics

import wb "../workboard"

MAX_ENTRIES :: 8
MAX_ENTRY :: 64

Entry :: struct {
	n:     u8,
	bytes: [MAX_ENTRY]u8,
}

// Ordered distinct entries. Slots at and after n stay zero.
List :: struct {
	n:     u8,
	items: [MAX_ENTRIES]Entry,
}

Tag_List :: distinct List
Node_List :: distinct List
Workflow_List :: distinct List

// The zero value is the default: no tags, no node filter, no preferences.
Policy :: struct {
	tags:           Tag_List,
	// False is an absent allowlist. True with zero nodes is local only.
	restrict_nodes: bool,
	nodes:          Node_List,
	workflows:      Workflow_List,
}

entry_string :: proc(e: ^Entry) -> string {
	return string(e.bytes[:e.n])
}

@(private)
alphanumeric :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
}

// Canonical entry: 1..64 bytes, an ASCII alphanumeric first, then ASCII
// alphanumerics or one of . _ - : /
entry_valid :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_ENTRY || !alphanumeric(s[0]) {return false}
	for i in 1 ..< len(s) {
		c := s[i]
		if !alphanumeric(c) && c != '.' && c != '_' && c != '-' && c != ':' && c != '/' {return false}
	}
	return true
}

// Append one entry. False leaves the list unchanged: malformed, duplicate or full.
list_add :: proc(l: ^$L, s: string) -> bool {
	if int(l.n) >= MAX_ENTRIES || !entry_valid(s) || list_has(l, s) {return false}
	e := &l.items[l.n]
	e.n = u8(copy(e.bytes[:], s))
	l.n += 1
	return true
}

list_has :: proc(l: ^$L, s: string) -> bool {
	for i in 0 ..< min(int(l.n), MAX_ENTRIES) {
		if entry_string(&l.items[i]) == s {return true}
	}
	return false
}

// Rebuild from the used entries and compare, so forged lengths, duplicates and
// dirty unused bytes are all refused. Lengths are checked before indexing.
@(private)
list_valid :: proc(l: ^$L) -> bool {
	if int(l.n) > MAX_ENTRIES {return false}
	clean: L
	for i in 0 ..< int(l.n) {
		if int(l.items[i].n) > MAX_ENTRY || !list_add(&clean, entry_string(&l.items[i])) {return false}
	}
	return clean == l^
}

policy_valid :: proc(p: ^Policy) -> bool {
	if !list_valid(&p.tags) || !list_valid(&p.nodes) || !list_valid(&p.workflows) {return false}
	return p.restrict_nodes || p.nodes == {}
}

// Where a delegated operation would run.
Candidate :: struct {
	local:        bool,
	node:         string, // environment ID of a remote candidate
	capabilities: []string, // capabilities that a remote candidate advertises
}

Placement :: enum u8 {
	Eligible,
	Node_Excluded, // the allowlist does not name this remote node
	Unsupported_Remote, // remote execution is not supported by this model
	Checkout_Missing, // a presynced repository needs a warm checkout on the node
}

CHECKOUT_PREFIX :: "checkout:"

// Local work is eligible under every node state. A remote candidate is filtered
// by the allowlist and is then still refused, even when a name matches.
placement :: proc(p: ^Policy, c: Candidate) -> Placement {
	if c.local {return .Eligible}
	if p.restrict_nodes && !list_has(&p.nodes, c.node) {return .Node_Excluded}
	return .Unsupported_Remote
}

// Placement of one topic. A presynced repository also requires the exact
// checkout:<slug> capability before the unsupported remote refusal. A matching
// capability never authorizes remote work.
topic_placement :: proc(id: Topic_ID, r: ^Repository, p: ^Policy, c: Candidate) -> Placement {
	base := placement(p, c)
	if base != .Unsupported_Remote || r.kind != .Git_Repo || r.mode != .Pre_Synced_Checkout {return base}
	local := id
	name := wb.topic_string(&local)
	slug := name[len(wb.TOPIC_PREFIX):]
	for capability in c.capabilities {
		if len(capability) == len(CHECKOUT_PREFIX) + len(slug) && capability[:len(CHECKOUT_PREFIX)] == CHECKOUT_PREFIX && capability[len(CHECKOUT_PREFIX):] == slug {
			return .Unsupported_Remote
		}
	}
	return .Checkout_Missing
}
