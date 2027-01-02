package consolehost

// The version two frames of the durable inventory console. Decoding only. The
// host decides what is admissible. Strings borrow the payload.

import cv "../consoleview"
import sa "../servingadmission"

GRANT_V2_HEADER :: "noko-console-grant-v2"
INVENTORY_V2_HEADER :: "noko-console-inventory-v2"

PARTITION_USER :: "user"
PARTITION_PROJECT :: "project"

// The launch owner token of the controller that is this process.
OWNER_SELF :: "self"

MAX_SOURCES :: cv.MAX_KEYS
MAX_ACTIVE_RECORDS :: 128

partition_ok :: proc "contextless" (s: string) -> bool {
	return s == PARTITION_USER || s == PARTITION_PROJECT
}

// The version two read grant. Membership is an exact allowlist.
Launch_V2 :: struct {
	grant:       cv.Grant,
	bearer:      string,
	partition:   string,
	allow_store: [cv.MAX_KEYS]string,
	allow_count: int,
}

launch_allow :: proc "contextless" (l: ^Launch_V2) -> []string {
	return l.allow_store[:l.allow_count]
}

is_launch_v2 :: proc "contextless" (payload: string) -> bool {
	return len(payload) > len(GRANT_V2_HEADER) && payload[:len(GRANT_V2_HEADER)] == GRANT_V2_HEADER &&
		payload[len(GRANT_V2_HEADER)] == '\n'
}

launch_v2_decode :: proc(payload: string, out: ^Launch_V2) -> bool {
	out^ = {}
	if len(payload) > MAX_FRAME { return false }
	c := Cursor{text = payload}
	if !take(&c, GRANT_V2_HEADER, 0) { return false }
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
	if !take(&c, "target", 1) || !partition_ok(c.fields[1]) { return false }
	out.partition = c.fields[1]
	// Local histories of the granted keys are part of the permission.
	if !take(&c, "histories", 1) || c.fields[1] != "1" { return false }
	for peek(&c, "allow") {
		if out.allow_count == cv.MAX_KEYS || !take(&c, "allow", 1) { return false }
		out.allow_store[out.allow_count] = c.fields[1]
		out.allow_count += 1
	}
	return len(c.text) == 0 && cv.allow_valid(launch_allow(out))
}

Operation :: enum u8 {
	List,
	Detail,
	Overview,
}

operation_names := [Operation]string {
	.List     = "list",
	.Detail   = "detail",
	.Overview = "overview",
}

Member :: struct {
	id:            string,
	row_revision:  u64,
	workflow_scope: string,
	plan_revision: string, // 64 hex
	plan_instance: string, // 64 hex
}

Meta :: struct {
	id, source_id:           string,
	kind:                    cv.Source_Kind,
	is_default, enabled:     bool,
}

// owner is zero exactly for the controller of this process.
Controller_Record :: struct {
	id, bound_to: string,
	owner:        u64,
}

Sample_Record :: struct {
	id:                 string,
	owner, generation:  u64,
	attached, open:     bool,
	running, queued:    u64,
}

Source_Record :: struct {
	id, name, manager: string,
}

Run_Record :: struct {
	id:                   string,
	session, revision:    u64,
	status, current:      string,
	updated_at:           string,
	active_from, actives: int,
}

// Fixed storage behind one decoded reply.
Reply_V2 :: struct {
	profile, partition:                  string,
	generation, ordinal:                 u64,
	operation:                           Operation,
	load:                                bool,
	revision:                            i64,
	members:                             [cv.MAX_KEYS]Member,
	metas:                               [cv.MAX_KEYS]Meta,
	controllers:                         [cv.MAX_KEYS]Controller_Record,
	samples:                             [cv.MAX_KEYS]Sample_Record,
	sources:                             [MAX_SOURCES]Source_Record,
	runs:                                [cv.MAX_RUNS]Run_Record,
	active:                              [MAX_ACTIVE_RECORDS]string,
	n_members, n_metas, n_controllers:   int,
	n_samples, n_sources, n_runs:        int,
	n_active:                            int,
	runs_truncated, workflows_truncated: bool,
}

@(private)
positive :: proc(s: string) -> (u64, bool) {
	return sa.parse_u64(s)
}

inventory_v2_decode :: proc(payload: string, out: ^Reply_V2) -> bool {
	out^ = {}
	if len(payload) > MAX_FRAME { return false }
	c := Cursor{text = payload}
	if !take(&c, INVENTORY_V2_HEADER, 0) || !take(&c, "request", 5) { return false }
	out.profile, out.partition = c.fields[1], c.fields[2]
	if !cv.id_ok(out.profile) || !partition_ok(out.partition) { return false }
	g_ok, k_ok: bool
	out.generation, g_ok = positive(c.fields[3])
	out.ordinal, k_ok = positive(c.fields[4])
	if !g_ok || !k_ok { return false }
	named := false
	for name, op in operation_names {
		if name == c.fields[5] { out.operation, named = op, true }
	}
	if !named || !take(&c, "publication", 2) { return false }
	if c.fields[1] != "load" && c.fields[1] != "reuse" { return false }
	out.load = c.fields[1] == "load"
	revision, rev_ok := number(c.fields[2])
	if !rev_ok || revision > u64(cv.MAX_REVISION) { return false }
	out.revision = i64(revision)
	if out.load && !load_decode(&c, out) { return false }
	if !samples_decode(&c, out) { return false }
	if out.operation == .Overview && !evidence_decode(&c, out) { return false }
	return len(c.text) == 0
}

@(private)
load_decode :: proc(c: ^Cursor, out: ^Reply_V2) -> bool {
	for peek(c, "member") {
		if out.n_members == cv.MAX_KEYS || !take(c, "member", 5) { return false }
		f := c.fields
		rows, ok := positive(f[2])
		if !ok || !cv.id_ok(f[1]) || !partition_ok(f[3]) || !hex64(f[4]) || !hex64(f[5]) { return false }
		out.members[out.n_members] = {f[1], rows, f[3], f[4], f[5]}
		out.n_members += 1
	}
	for peek(c, "meta") {
		if out.n_metas == cv.MAX_KEYS || !take(c, "meta", 5) { return false }
		f := c.fields
		kind: cv.Source_Kind
		switch f[3] {
		case "directory": kind = .Directory
		case "package": kind = .Package
		case: return false
		}
		is_default, d_ok := flag(f[4])
		enabled, e_ok := flag(f[5])
		if !d_ok || !e_ok || !cv.id_ok(f[1]) || !cv.id_ok(f[2]) { return false }
		out.metas[out.n_metas] = {f[1], f[2], kind, is_default, enabled}
		out.n_metas += 1
	}
	for peek(c, "controller") {
		if out.n_controllers == cv.MAX_KEYS || !take(c, "controller", 3) { return false }
		f := c.fields
		owner: u64
		if f[3] != OWNER_SELF {
			ok: bool
			owner, ok = positive(f[3])
			if !ok { return false }
		}
		out.controllers[out.n_controllers] = {f[1], f[2], owner}
		out.n_controllers += 1
	}
	return true
}

@(private)
samples_decode :: proc(c: ^Cursor, out: ^Reply_V2) -> bool {
	for peek(c, "sample") {
		if out.n_samples == cv.MAX_KEYS || !take(c, "sample", 7) { return false }
		f := c.fields
		owner, o_ok := positive(f[2])
		attached, a_ok := flag(f[3])
		open, p_ok := flag(f[4])
		generation, g_ok := number(f[5])
		running, r_ok := number(f[6])
		queued, q_ok := number(f[7])
		if !o_ok || !a_ok || !p_ok || !g_ok || !r_ok || !q_ok { return false }
		out.samples[out.n_samples] = {f[1], owner, generation, attached, open, running, queued}
		out.n_samples += 1
	}
	return true
}

@(private)
evidence_decode :: proc(c: ^Cursor, out: ^Reply_V2) -> bool {
	for peek(c, "source") {
		if out.n_sources == MAX_SOURCES || !take(c, "source", 3) { return false }
		out.sources[out.n_sources] = {c.fields[1], c.fields[2], c.fields[3]}
		out.n_sources += 1
	}
	for peek(c, "run") {
		if out.n_runs == cv.MAX_RUNS || !take(c, "run", 6) { return false }
		f := c.fields
		session, s_ok := positive(f[2])
		revision, r_ok := positive(f[3])
		if !s_ok || !r_ok { return false }
		run := Run_Record{id = f[1], session = session, revision = revision, status = f[4], current = f[5], updated_at = f[6], active_from = out.n_active}
		for peek(c, "active") {
			if out.n_active == MAX_ACTIVE_RECORDS || !take(c, "active", 1) { return false }
			out.active[out.n_active] = c.fields[1]
			out.n_active += 1
			run.actives += 1
		}
		out.runs[out.n_runs] = run
		out.n_runs += 1
	}
	if !take(c, "truncated", 2) { return false }
	runs_ok, workflows_ok: bool
	out.runs_truncated, runs_ok = flag(c.fields[1])
	out.workflows_truncated, workflows_ok = flag(c.fields[2])
	return runs_ok && workflows_ok
}
