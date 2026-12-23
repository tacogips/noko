package consoleview

// Pure decisions of the read-only host console
// (docs/migration/noko-console-observation.md). No IO, GraphQL, store, CLI or
// provider package is imported. Every string is borrowed from the caller, who
// keeps it alive as long as the value that holds it.

import "core:unicode/utf8"

MAX_TEXT :: 128
MAX_INSTANCES :: MAX_KEYS
MAX_ENV :: 32
MAX_STEPS :: 32
MAX_NODES :: 32
MAX_TRANSITIONS :: 64
MAX_ACTIVE :: 32
MAX_REVISION :: i64(2147483647)
MASK :: "********"
SCOPE_CONSOLE_READ :: "console-read"

// ---------------------------------------------------------------- safe text

// Visible names. Path separators are refused so a host path never passes.
text_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_TEXT || !utf8.valid_string(s) { return false }
	if s[0] == ' ' || s[len(s) - 1] == ' ' { return false }
	for r in s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) || r == '/' || r == '\\' { return false }
	}
	return true
}

// Canonical identifiers.
id_ok :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_TEXT { return false }
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', ':':
		case: return false
		}
	}
	return true
}

env_name_ok :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_TEXT || (s[0] >= '0' && s[0] <= '9') { return false }
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		case: return false
		}
	}
	return true
}

// ---------------------------------------------------------------- publication

Source_Kind :: enum u8 {
	Directory,
	Package,
}

source_kind_name :: proc "contextless" (k: Source_Kind) -> string {
	return "directory" if k == .Directory else "package"
}

// Empty source_id and name mean absent.
Definition :: struct {
	id, workflow_id, source_id, name: string,
	env:                             []string, // configured keys, never values
	required:                        []string,
}

Metadata :: struct {
	id:                            string,
	kind:                          Source_Kind,
	is_default, enabled_at_launch: bool,
}

// owner is the identity of the underlying controller, whatever wraps it.
Binding :: struct {
	key, bound_to: string,
	owner:         uintptr,
}

Candidate :: struct {
	profile:     string,
	revision:    i64,
	definitions: []Definition,
	metadata:    []Metadata,
	controllers: []Binding,
}

Publication :: struct {
	published: bool,
	value:     Candidate,
}

Publish_Result :: enum u8 {
	Ok,
	Invalid,
	Stale,
}

// The revision rule proved in proofs/ConsoleView.lean.
revision_admits :: proc "contextless" (has_prior: bool, prior, revision: i64, valid: bool) -> bool {
	return valid && revision >= 0 && revision <= MAX_REVISION && (!has_prior || prior < revision)
}

@(private)
names_ok :: proc(names: []string) -> bool {
	if len(names) > MAX_ENV { return false }
	for name, i in names {
		if !env_name_ok(name) { return false }
		for other in names[:i] {
			if other == name { return false }
		}
	}
	return true
}

// Exact key sets, checked on the lists before anything collapses into a map.
candidate_valid :: proc(c: Candidate, fixed_profile: string) -> bool {
	n := len(c.definitions)
	if !id_ok(c.profile) || c.profile != fixed_profile { return false }
	if c.revision < 0 || c.revision > MAX_REVISION || n > MAX_INSTANCES { return false }
	if len(c.metadata) != n || len(c.controllers) != n { return false }
	for d, i in c.definitions {
		if !id_ok(d.id) || !id_ok(d.workflow_id) { return false }
		if d.source_id != "" && !id_ok(d.source_id) { return false }
		if d.name != "" && !text_ok(d.name) { return false }
		if !names_ok(d.env) || !names_ok(d.required) { return false }
		for other in c.definitions[:i] {
			if other.id == d.id { return false }
		}
		metadata, controllers := 0, 0
		for m in c.metadata {
			if m.id == d.id { metadata += 1 }
		}
		for b in c.controllers {
			if b.key == d.id {
				controllers += 1
				if b.bound_to != d.id || b.owner == 0 { return false }
			}
		}
		if metadata != 1 || controllers != 1 { return false }
	}
	for b, i in c.controllers {
		for other in c.controllers[:i] {
			if other.owner == b.owner { return false }
		}
	}
	return true
}

// Replace the whole value or keep the whole prior value.
publish :: proc(pub: ^Publication, c: Candidate, fixed_profile: string) -> Publish_Result {
	valid := candidate_valid(c, fixed_profile)
	if !valid { return .Invalid }
	if !revision_admits(pub.published, pub.value.revision, c.revision, valid) { return .Stale }
	pub^ = {published = true, value = c}
	return .Ok
}

// Exact identity match. Definition order is the output order.
find :: proc "contextless" (pub: ^Publication, identity: string) -> (int, bool) {
	if !pub.published { return 0, false }
	for d, i in pub.value.definitions {
		if d.id == identity { return i, true }
	}
	return 0, false
}

metadata_of :: proc "contextless" (pub: ^Publication, identity: string) -> (Metadata, bool) {
	for m in pub.value.metadata {
		if m.id == identity { return m, true }
	}
	return {}, false
}

// Configured keys in sorted order. Values are never held here.
sorted_names :: proc "contextless" (names: []string, out: ^[MAX_ENV]string) -> []string {
	n := min(len(names), MAX_ENV)
	for i in 0 ..< n {
		j := i
		for j > 0 && out[j - 1] > names[i] {
			out[j] = out[j - 1]
			j -= 1
		}
		out[j] = names[i]
	}
	return out[:n]
}

configured :: proc "contextless" (d: Definition, name: string) -> bool {
	for key in d.env {
		if key == name { return true }
	}
	return false
}

// ---------------------------------------------------------------- controller

// The stable owner of one identity. Generations only rise.
Controller :: struct {
	attached:   bool,
	generation: u64,
}

attach :: proc "contextless" (c: ^Controller, generation: u64) -> bool {
	if c.attached || generation <= c.generation { return false }
	c^ = {attached = true, generation = generation}
	return true
}

// Only the matching generation detaches. A late retire cannot clear a successor.
detach :: proc "contextless" (c: ^Controller, generation: u64) -> bool {
	if !c.attached || c.generation != generation { return false }
	c.attached = false
	return true
}

// One immutable sample. known is false when the host has no evidence at all.
Sample :: struct {
	known, attached, admission_open: bool,
	generation:                      u64,
	running, queued:                 int,
}

Observed :: struct {
	status, detail: string,
	active:         bool,
	generation:     u64, // meaningful when active
	admission_open: bool, // meaningful when active
	running:        i32,
	queued:         i32,
}

observe :: proc "contextless" (s: Sample) -> (Observed, bool) {
	if !s.known { return {}, false }
	if !s.attached { return {status = "stopped", detail = "no active generation"}, true }
	if s.generation == 0 || s.running < 0 || s.queued < 0 || s.running > int(max(i32)) || s.queued > int(max(i32)) {
		return {}, false
	}
	return {
		status = "running",
		detail = "admission open" if s.admission_open else "admission closed",
		active = true,
		generation = s.generation,
		admission_open = s.admission_open,
		running = i32(s.running),
		queued = i32(s.queued),
	}, true
}

// ---------------------------------------------------------------- authority

// The launch binding of one console read grant.
Grant :: struct {
	scope, profile:     string,
	generation, run_id: u64,
}

grant_admits :: proc "contextless" (g: Grant, profile: string, generation, run_id: u64) -> bool {
	return g.scope == SCOPE_CONSOLE_READ && len(profile) > 0 && g.profile == profile &&
		generation != 0 && g.generation == generation && run_id != 0 && g.run_id == run_id
}

// What one read grant saw. It is compared again after all slow work.
Ticket :: struct {
	generation, ordinal: u64,
	revision:            i64,
}

release_ok :: proc "contextless" (granted, current: Ticket, attached, retired: bool) -> bool {
	return attached && !retired && granted == current
}

// ---------------------------------------------------------------- inventory

Transition :: struct {
	from, to, label, join: string,
}

Step :: struct {
	id, node_id, role: string,
}

Node :: struct {
	id, kind, role, addon: string,
}

Workflow :: struct {
	source_id, name, workflow_id, scope, source_kind, entry, manager: string,
	steps:                                                           []Step,
	transitions:                                                     []Transition,
	nodes:                                                           []Node,
	steps_truncated:                                                 bool,
}

Run :: struct {
	instance, workflow, status, current, updated_at: string,
	active:                                          []string,
}

// The private correlation of one inventory reply to one request.
Correlation :: struct {
	profile:                     string,
	revision:                    i64,
	generation, ordinal, run_id: u64,
	instance, workflow, source:  string,
}

// chain is 64 lowercase hex. An empty cause means a nonterminal head.
Receipt :: struct {
	revision:     u64,
	chain, cause: string,
}

Inventory :: struct {
	correlation:                         Correlation,
	has_receipt, has_run:                bool,
	receipt:                             Receipt,
	workflow:                            Workflow,
	run:                                 Run,
	workflows_truncated, runs_truncated: bool,
}

// RFC 3339 UTC with whole seconds.
timestamp_ok :: proc "contextless" (s: string) -> bool {
	shape := "dddd-dd-ddTdd:dd:ddZ"
	if len(s) != len(shape) { return false }
	for i in 0 ..< len(s) {
		if shape[i] == 'd' {
			if s[i] < '0' || s[i] > '9' { return false }
		} else if s[i] != shape[i] {
			return false
		}
	}
	two :: proc "contextless" (s: string, at: int) -> int { return int(s[at] - '0') * 10 + int(s[at + 1] - '0') }
	month, day := two(s, 5), two(s, 8)
	return month >= 1 && month <= 12 && day >= 1 && day <= 31 && two(s, 11) < 24 && two(s, 14) < 60 && two(s, 17) < 61
}

@(private)
step_known :: proc "contextless" (w: Workflow, id: string) -> bool {
	for s in w.steps {
		if s.id == id { return true }
	}
	return false
}

// A reference must resolve unless the host declared the graph truncated.
@(private)
step_ref_ok :: proc "contextless" (w: Workflow, id: string) -> bool {
	return id_ok(id) && (w.steps_truncated || step_known(w, id))
}

@(private)
optional_text_ok :: proc(s: string) -> bool {
	return s == "" || text_ok(s)
}

workflow_valid :: proc(w: Workflow) -> bool {
	if !id_ok(w.source_id) || !text_ok(w.name) || !id_ok(w.workflow_id) || !text_ok(w.scope) { return false }
	if w.source_kind != "directory" && w.source_kind != "package" { return false }
	if len(w.steps) > MAX_STEPS || len(w.nodes) > MAX_NODES || len(w.transitions) > MAX_TRANSITIONS { return false }
	for n, i in w.nodes {
		if !id_ok(n.id) || !optional_text_ok(n.kind) || !optional_text_ok(n.role) || !optional_text_ok(n.addon) { return false }
		for other in w.nodes[:i] {
			if other.id == n.id { return false }
		}
	}
	for s, i in w.steps {
		if !id_ok(s.id) || !id_ok(s.node_id) || !optional_text_ok(s.role) { return false }
		for other in w.steps[:i] {
			if other.id == s.id { return false }
		}
		found := w.steps_truncated
		for n in w.nodes {
			if n.id == s.node_id { found = true }
		}
		if !found { return false }
	}
	for t in w.transitions {
		if !step_known(w, t.from) || !step_ref_ok(w, t.to) || !optional_text_ok(t.label) { return false }
		if t.join != "" && !step_ref_ok(w, t.join) { return false }
	}
	return step_ref_ok(w, w.entry) && (w.manager == "" || step_ref_ok(w, w.manager))
}

// The receipt proves the terminal state. Step membership and time come from
// the trusted parent.
run_valid :: proc(r: Run, w: Workflow, instance: string, receipt: Receipt) -> bool {
	if r.instance != instance || r.workflow != w.workflow_id || !timestamp_ok(r.updated_at) { return false }
	if len(r.active) > MAX_ACTIVE { return false }
	for id, i in r.active {
		if !step_ref_ok(w, id) { return false }
		for other in r.active[:i] {
			if other == id { return false }
		}
	}
	if r.current != "" && !step_ref_ok(w, r.current) { return false }
	if receipt.cause != "" {
		return r.status == receipt.cause && len(r.active) == 0 && r.current == ""
	}
	return r.status == "running" || r.status == "queued" || r.status == "paused"
}

// Complete and exact correlation with this request and the confirmed receipt.
inventory_valid :: proc(inv: Inventory, want: Correlation, receipt: Receipt) -> bool {
	if inv.correlation != want || inv.workflow.workflow_id != want.workflow || inv.workflow.source_id != want.source {
		return false
	}
	if !workflow_valid(inv.workflow) { return false }
	if inv.has_run != inv.has_receipt { return false }
	if !inv.has_run { return true }
	return inv.receipt == receipt && run_valid(inv.run, inv.workflow, want.instance, receipt)
}

Reply :: enum u8 {
	Absent, // no inventory source was granted
	Failed, // missing, late, malformed or mismatched
	Empty, // an explicit complete observation of no operations
	Run,
}

Overview :: enum u8 {
	Unavailable,
	No_Runs,
	One_Run,
}

// Missing evidence never becomes a successful empty overview.
overview_source :: proc "contextless" (reply: Reply) -> Overview {
	switch reply {
	case .Absent, .Failed: return .Unavailable
	case .Empty: return .No_Runs
	case .Run: return .One_Run
	}
	return .Unavailable
}
