package consolehost

// Typed private frames of the console host. A frame is a 4 byte big endian
// length and then at most MAX_FRAME bytes. The payload is LF terminated
// records of TAB separated fields in one fixed order. An unknown, repeated,
// missing or surplus record or field refuses the whole frame.

import cv "../consoleview"
import sa "../servingadmission"

MAX_FRAME :: 16 * 1024
TOKEN_BYTES :: 64
MAX_FIELDS :: 9

GRANT_HEADER :: "noko-console-grant-v1"
INVENTORY_HEADER :: "noko-console-inventory-v1"

Cursor :: struct {
	text:   string,
	fields: [MAX_FIELDS]string,
}

// The next record must carry this tag and exactly n values.
@(private)
take :: proc(c: ^Cursor, tag: string, n: int) -> bool {
	end := -1
	for i in 0 ..< len(c.text) {
		if c.text[i] == '\n' {
			end = i
			break
		}
	}
	if end < 0 { return false }
	line := c.text[:end]
	count, from := 0, 0
	for i in 0 ..= len(line) {
		if i == len(line) || line[i] == '\t' {
			if count == len(c.fields) { return false }
			c.fields[count] = line[from:i]
			count += 1
			from = i + 1
		}
	}
	if count != n + 1 || c.fields[0] != tag { return false }
	c.text = c.text[end + 1:]
	return true
}

@(private)
peek :: proc(c: ^Cursor, tag: string) -> bool {
	return len(c.text) > len(tag) && c.text[:len(tag)] == tag && (c.text[len(tag)] == '\t' || c.text[len(tag)] == '\n')
}

// Canonical decimal, zero allowed.
@(private)
number :: proc(s: string) -> (u64, bool) {
	if s == "0" { return 0, true }
	return sa.parse_u64(s)
}

@(private)
flag :: proc(s: string) -> (bool, bool) {
	return s == "1", s == "0" || s == "1"
}

@(private)
hex64 :: proc(s: string) -> bool {
	if len(s) != 64 { return false }
	for i in 0 ..< len(s) {
		if !((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f')) { return false }
	}
	return true
}

// The decoded launch grant. Strings borrow the payload. Keep it at one address
// because definition lists point into it.
Launch :: struct {
	grant:          cv.Grant,
	bearer:         string,
	inventory:      bool,
	revision:       i64,
	definition:     cv.Definition,
	metadata:       cv.Metadata,
	env_store:      [cv.MAX_ENV]string,
	required_store: [cv.MAX_ENV]string,
}

launch_decode :: proc(payload: string, out: ^Launch) -> bool {
	out^ = {}
	if len(payload) > MAX_FRAME { return false }
	c := Cursor{text = payload}
	if !take(&c, GRANT_HEADER, 0) { return false }
	if !take(&c, "scope", 1) || c.fields[1] != cv.SCOPE_CONSOLE_READ { return false }
	out.grant.scope = c.fields[1]
	if !take(&c, "profile", 1) || !cv.id_ok(c.fields[1]) { return false }
	out.grant.profile = c.fields[1]
	ok: bool
	if !take(&c, "generation", 1) { return false }
	out.grant.generation, ok = sa.parse_u64(c.fields[1])
	if !ok || !take(&c, "run", 1) { return false }
	out.grant.run_id, ok = sa.parse_u64(c.fields[1])
	if !ok || !take(&c, "bearer", 1) || !hex64(c.fields[1]) { return false }
	out.bearer = c.fields[1]
	if !take(&c, "inventory", 1) { return false }
	out.inventory, ok = flag(c.fields[1])
	if !ok || !take(&c, "revision", 1) { return false }
	revision, rev_ok := number(c.fields[1])
	if !rev_ok || revision > u64(cv.MAX_REVISION) { return false }
	out.revision = i64(revision)
	if !take(&c, "instance", 7) { return false }
	f := c.fields
	d := &out.definition
	d.id, d.workflow_id, d.source_id, d.name = f[1], f[2], f[3], f[7]
	m := &out.metadata
	m.id = f[1]
	switch f[4] {
	case "directory": m.kind = .Directory
	case "package": m.kind = .Package
	case: return false
	}
	default_ok, enabled_ok: bool
	m.is_default, default_ok = flag(f[5])
	m.enabled_at_launch, enabled_ok = flag(f[6])
	if !default_ok || !enabled_ok { return false }
	envs, required := 0, 0
	for peek(&c, "env") {
		if envs == cv.MAX_ENV || !take(&c, "env", 1) { return false }
		out.env_store[envs] = c.fields[1]
		envs += 1
	}
	for peek(&c, "required") {
		if required == cv.MAX_ENV || !take(&c, "required", 1) { return false }
		out.required_store[required] = c.fields[1]
		required += 1
	}
	d.env, d.required = out.env_store[:envs], out.required_store[:required]
	return len(c.text) == 0
}

// Fixed storage behind one decoded inventory.
Projection :: struct {
	inventory:   cv.Inventory,
	steps:       [cv.MAX_STEPS]cv.Step,
	transitions: [cv.MAX_TRANSITIONS]cv.Transition,
	nodes:       [cv.MAX_NODES]cv.Node,
	active:      [cv.MAX_ACTIVE]string,
}

// Decoding only. cv.inventory_valid decides whether the value is admissible.
inventory_decode :: proc(payload: string, out: ^Projection) -> bool {
	out^ = {}
	if len(payload) > MAX_FRAME { return false }
	c := Cursor{text = payload}
	inv := &out.inventory
	want := &inv.correlation
	if !take(&c, INVENTORY_HEADER, 0) || !take(&c, "request", 5) { return false }
	want.profile = c.fields[1]
	revision, rev_ok := number(c.fields[2])
	generation, g_ok := sa.parse_u64(c.fields[3])
	ordinal, k_ok := sa.parse_u64(c.fields[4])
	run_id, n_ok := sa.parse_u64(c.fields[5])
	if !rev_ok || revision > u64(cv.MAX_REVISION) || !g_ok || !k_ok || !n_ok { return false }
	want.revision, want.generation, want.ordinal, want.run_id = i64(revision), generation, ordinal, run_id
	if !take(&c, "binding", 3) { return false }
	want.instance, want.workflow, want.source = c.fields[1], c.fields[2], c.fields[3]
	if peek(&c, "receipt") {
		if !take(&c, "receipt", 3) { return false }
		head, head_ok := number(c.fields[1])
		if !head_ok || !hex64(c.fields[2]) { return false }
		inv.has_receipt = true
		inv.receipt = {revision = head, chain = c.fields[2], cause = c.fields[3]}
	}
	if !take(&c, "operations", 1) { return false }
	operations := c.fields[1]
	if operations != "none" && operations != "run" { return false }
	if !take(&c, "workflow", 8) { return false }
	f := c.fields
	w := &inv.workflow
	w.source_id, w.name, w.workflow_id, w.scope = f[1], f[2], f[3], f[4]
	w.source_kind, w.entry, w.manager = f[5], f[6], f[7]
	ok: bool
	w.steps_truncated, ok = flag(f[8])
	if !ok { return false }
	steps, transitions, nodes, active := 0, 0, 0, 0
	for peek(&c, "step") {
		if steps == cv.MAX_STEPS || !take(&c, "step", 3) { return false }
		out.steps[steps] = {c.fields[1], c.fields[2], c.fields[3]}
		steps += 1
	}
	for peek(&c, "transition") {
		if transitions == cv.MAX_TRANSITIONS || !take(&c, "transition", 4) { return false }
		out.transitions[transitions] = {c.fields[1], c.fields[2], c.fields[3], c.fields[4]}
		transitions += 1
	}
	for peek(&c, "node") {
		if nodes == cv.MAX_NODES || !take(&c, "node", 4) { return false }
		out.nodes[nodes] = {c.fields[1], c.fields[2], c.fields[3], c.fields[4]}
		nodes += 1
	}
	w.steps, w.transitions, w.nodes = out.steps[:steps], out.transitions[:transitions], out.nodes[:nodes]
	if operations == "run" {
		if !take(&c, "run", 5) { return false }
		r := &inv.run
		inv.has_run = true
		r.instance, r.workflow, r.status, r.current, r.updated_at = c.fields[1], c.fields[2], c.fields[3], c.fields[4], c.fields[5]
		for peek(&c, "active") {
			if active == cv.MAX_ACTIVE || !take(&c, "active", 1) { return false }
			out.active[active] = c.fields[1]
			active += 1
		}
		r.active = out.active[:active]
	}
	if !take(&c, "runs_truncated", 1) { return false }
	inv.runs_truncated, ok = flag(c.fields[1])
	if !ok || !take(&c, "workflows_truncated", 1) { return false }
	inv.workflows_truncated, ok = flag(c.fields[1])
	return ok && len(c.text) == 0
}
