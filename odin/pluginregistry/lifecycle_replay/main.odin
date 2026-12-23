package main

// ITF replay runner for odin/pluginregistry/lifecycle.qnt. Every change runs
// through the public production decode, decide, encode and search calls over
// two registry documents in fixed buffers. Expected values are never copied
// into the runner state.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import reg ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"ua", "ub", "pa", "pb", "journal", "result", "writes", "ids"}
INP_FIELDS := [?]string{"op", "verb", "scope", "id", "digest", "tier", "explicit", "confirmed", "now", "query"}
ENTRY_FIELDS := [?]string{"present", "linked", "remote", "tier", "digest", "updated", "tick", "enabled", "drift", "effective"}

BASE_SECONDS :: 1_735_786_000
STORES := [2]string{"/fx/user/.noko/plugins", "/fx/project/.noko/plugins"}
SLOT_NAMES := [4]string{"ua", "ub", "pa", "pb"}
SLOT_IDS := [4]string{"alpha", "beta", "alpha", "beta"}
VERSIONS := [2]string{"1.0.0", "2.0.0"}
CAP :: 8192

Action :: struct {
	op, verb, scope, id, tier, query: string,
	explicit, confirmed:              bool,
	digest, now:                      i64,
}

Entry :: struct {
	present, linked, remote, enabled, drift: bool,
	tier, effective:                         string,
	digest, updated, tick:                   i64,
}

Expected :: struct {
	entries: [4]Entry,
	journal: bool,
	result:  string,
	writes:  i64,
	ids:     []string,
}

State :: struct {
	initialized: bool,
	docs:        [2][CAP]u8,
	sizes:       [2]int,
	drift:       [4]bool,
	journal:     bool,
	result:      string,
	writes:      i64,
	output:      [1024]u8,
	rows:        [16]string,
	row_count:   int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

one_of :: proc(v: q.Value, allowed: []string, detail: string) -> (out: string, err: q.Decode_Error) {
	x := q.expect_string(v) or_return
	for a in allowed {
		if a == x {return a, nil}
	}
	return "", fault(detail)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = one_of(q.field_value(inp, "op"), []string{"start", "commit", "abort", "drift", "journal", "reopen", "search"}, "unknown op") or_return
	act.verb = one_of(q.field_value(inp, "verb"), []string{"none", "install", "link", "unlink", "uninstall", "update", "trust"}, "unknown verb") or_return
	act.scope = one_of(q.field_value(inp, "scope"), []string{"user", "project"}, "unknown scope") or_return
	act.id = one_of(q.field_value(inp, "id"), []string{"alpha", "beta"}, "unknown id") or_return
	act.tier = one_of(q.field_value(inp, "tier"), []string{"Read", "Write", "Emit"}, "unknown tier") or_return
	act.query = one_of(q.field_value(inp, "query"), []string{"", "google", "x", "Gmail"}, "unknown query") or_return
	act.explicit = q.expect_bool(q.field_value(inp, "explicit")) or_return
	act.confirmed = q.expect_bool(q.field_value(inp, "confirmed")) or_return
	act.digest = q.expect_int(q.field_value(inp, "digest"), i64) or_return
	act.now = q.expect_int(q.field_value(inp, "now"), i64) or_return
	if act.digest < 1 || act.digest > 2 || act.now < 0 || act.now > 100 {
		return act, fault("number outside the model alphabet")
	}
	return
}

decode_entry :: proc(v: q.Value) -> (e: Entry, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, ENTRY_FIELDS[:]) or_return
	e.present = q.expect_bool(q.field_value(r, "present")) or_return
	e.linked = q.expect_bool(q.field_value(r, "linked")) or_return
	e.remote = q.expect_bool(q.field_value(r, "remote")) or_return
	e.enabled = q.expect_bool(q.field_value(r, "enabled")) or_return
	e.drift = q.expect_bool(q.field_value(r, "drift")) or_return
	e.tier = q.expect_string(q.field_value(r, "tier")) or_return
	e.effective = q.expect_string(q.field_value(r, "effective")) or_return
	e.digest = q.expect_int(q.field_value(r, "digest"), i64) or_return
	e.updated = q.expect_int(q.field_value(r, "updated"), i64) or_return
	e.tick = q.expect_int(q.field_value(r, "tick"), i64) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	for name, i in SLOT_NAMES {
		e.entries[i] = decode_entry(q.field_value(st, name)) or_return
	}
	e.journal = q.expect_bool(q.field_value(st, "journal")) or_return
	e.result = q.expect_string(q.field_value(st, "result")) or_return
	e.writes = q.expect_int(q.field_value(st, "writes"), i64) or_return
	list := q.expect_list(q.field_value(st, "ids")) or_return
	ids, alloc_err := make([]string, len(list), a)
	if alloc_err != nil {return e, fault("out of memory")}
	for item, i in list {
		ids[i] = q.expect_string(item) or_return
	}
	e.ids = ids
	return
}

digest_of :: proc(id: string, variant: int, out: ^[64]u8) -> string {
	buf: [128]u8
	manifest := fmt.bprintf(buf[:], "id='%s'\nname='N'\nversion='%s'\n", id, VERSIONS[variant - 1])
	return reg.digest_hex(transmute([]u8)manifest, out)
}

seed :: proc(s: ^State, slot: int, id, tier, kind, root, uri: string, first: bool) {
	hex: [64]u8
	written := fmt.bprintf(
		s.docs[slot][s.sizes[slot]:],
		`%s{{"enabled":true,"binary_digests":{{}},"trust_tier":"%s","id":"%s","installed_at":"2025-01-02T02:46:40Z","manifest_digest":"%s","root_path":"%s","source_kind":"%s","source_uri":"%s","updated_at":"2025-01-02T02:46:50Z"}}`,
		first ? `{"records":[` : ",",
		tier,
		id,
		digest_of(id, 1, &hex),
		root,
		kind,
		uri,
	)
	s.sizes[slot] += len(written)
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	s^ = State{}
	seed(s, 0, "alpha", "Write", "Installed", "/fx/user/.noko/plugins/installed/alpha", "file:///fx/src/alpha", true)
	seed(s, 0, "beta", "Read", "Linked", "/fx/src/beta", "file:///fx/src/beta", false)
	seed(s, 1, "alpha", "Write", "Installed", "/fx/project/.noko/plugins/installed/alpha", "https://example.invalid/a", true)
	for slot in 0 ..< 2 {
		s.sizes[slot] += copy(s.docs[slot][s.sizes[slot]:], "],\"version\":1}\n")
	}
	s.result = "ok"
	s.initialized = true
	return true
}

result_of :: proc(status: reg.Status) -> string {
	#partial switch status {
	case .Ok:
		return "ok"
	case .Not_Registered:
		return "absent"
	case .Mismatch:
		return "mismatch"
	case .Stale_Clock:
		return "stale"
	case .Journal:
		return "journal"
	case .Already_Registered:
		return "already"
	case .Wrong_Kind:
		return "kind"
	case .Not_Local:
		return "remote"
	case .Unconfirmed:
		return "unconfirmed"
	}
	return "other"
}

tier_of :: proc(name: string) -> reg.Tier {
	switch name {
	case "Write":
		return .Write
	case "Emit":
		return .Emit
	}
	return .Read
}

tier_name :: proc(tier: reg.Tier) -> string {
	switch tier {
	case .Read:
		return "Read"
	case .Write:
		return "Write"
	case .Emit:
		return "Emit"
	}
	return "?"
}

slot_of :: proc(scope, id: string) -> int {
	return (scope == "user" ? 0 : 2) + (id == "alpha" ? 0 : 1)
}

change :: proc(s: ^State, act: Action) -> bool {
	verb, known := reg.op_of(act.verb)
	if !known {return false}
	store := act.scope == "user" ? 0 : 1
	slot := slot_of(act.scope, act.id)
	doc, status := reg.decode(string(s.docs[store][:s.sizes[store]]), STORES[store], context.allocator)
	if status != .Ok {
		s.result = "undecodable"
		return true
	}
	defer reg.destroy_document(&doc)
	hex: [64]u8
	root: [64]u8
	uri: [80]u8
	managed: [96]u8
	source := fmt.bprintf(root[:], "/fx/src/%s", act.id)
	intent := reg.Intent {
		verb = verb,
		id = act.id,
		candidate = {
			id = act.id,
			digest = digest_of(act.id, int(act.digest), &hex),
			root_path = source,
			source_uri = fmt.bprintf(uri[:], "file://%s", source),
		},
		managed = fmt.bprintf(managed[:], "%s/installed/%s", STORES[store], act.id),
		tier = tier_of(act.tier),
		explicit = act.explicit,
		confirmed = act.confirmed,
		current = !s.drift[slot],
		now = {seconds = BASE_SECONDS + act.now},
	}
	changed, decided := reg.decide(&doc, intent, s.journal)
	s.result = result_of(decided)
	if act.op == "abort" {
		// A failed publication discards the decided document.
		if decided == .Ok && changed {s.result = "rolledback"}
		return true
	}
	if decided != .Ok || !changed {return true}
	data, encoded := reg.encode(&doc, context.allocator)
	if encoded != .Ok {return false}
	defer delete(data)
	if len(data) > CAP {return false}
	s.sizes[store] = copy(s.docs[store][:], data[:])
	s.writes += 1
	if verb != .Trust {s.drift[slot] = false}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	s.row_count = 0
	switch act.op {
	case "commit", "abort":
		return change(s, act)
	case "drift":
		slot := slot_of(act.scope, act.id)
		store := act.scope == "user" ? 0 : 1
		doc, status := reg.decode(string(s.docs[store][:s.sizes[store]]), STORES[store], context.allocator)
		if status != .Ok {return false}
		defer reg.destroy_document(&doc)
		if reg.find_visible(&doc, act.id) != nil {s.drift[slot] = true}
	case "journal":
		s.journal = true
	case "reopen":
	case "search":
		out := make([dynamic]u8)
		defer delete(out)
		if reg.search(act.query, .Text, &out) != .Ok || len(out) > len(s.output) {return false}
		text := string(s.output[:copy(s.output[:], out[:])])
		for len(text) > 0 && s.row_count < len(s.rows) {
			nl := strings.index_byte(text, '\n')
			if nl < 0 {return false}
			s.rows[s.row_count] = text[:nl]
			s.row_count += 1
			text = text[nl + 1:]
		}
	case:
		return false
	}
	s.result = "ok"
	return true
}

observe :: proc(s: ^State, slot: int, doc: ^reg.Document) -> (e: Entry) {
	e = {tier = "Read", effective = "none"}
	r := reg.find_visible(doc, SLOT_IDS[slot])
	if r == nil {return}
	current := !s.drift[slot]
	e.present = true
	e.linked = r.source == .Linked
	e.remote = !reg.local_record(r)
	e.enabled = r.enabled
	e.drift = s.drift[slot]
	e.tier = tier_name(r.tier)
	if tier, granted := reg.effective_tier(r, current); granted {e.effective = tier_name(tier)}
	for variant in 1 ..= len(VERSIONS) {
		hex: [64]u8
		if r.digest == digest_of(r.id, variant, &hex) {e.digest = i64(variant)}
	}
	e.updated = r.updated_at.seconds - BASE_SECONDS
	e.tick = i64(r.updated_at.nanos)
	return
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	for name, i in SLOT_NAMES {
		store := i / 2
		doc, status := reg.decode(string(s.docs[store][:s.sizes[store]]), STORES[store], context.allocator)
		if status != .Ok {return q.check_field(diffs, name, true, false)}
		actual := observe(s, i, &doc)
		reg.destroy_document(&doc)
		want := e.entries[i]
		ok = q.check_field(diffs, name, want.present, actual.present) && ok
		ok = q.check_field(diffs, name, want.linked, actual.linked) && ok
		ok = q.check_field(diffs, name, want.remote, actual.remote) && ok
		ok = q.check_field(diffs, name, want.enabled, actual.enabled) && ok
		ok = q.check_field(diffs, name, want.drift, actual.drift) && ok
		ok = q.check_field(diffs, name, want.tier, actual.tier) && ok
		ok = q.check_field(diffs, name, want.effective, actual.effective) && ok
		ok = q.check_field(diffs, name, want.digest, actual.digest) && ok
		ok = q.check_field(diffs, name, want.updated, actual.updated) && ok
		ok = q.check_field(diffs, name, want.tick, actual.tick) && ok
	}
	ok = q.check_field(diffs, "journal", e.journal, s.journal) && ok
	ok = q.check_field(diffs, "result", e.result, s.result) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_list(diffs, "ids", e.ids, s.rows[:s.row_count]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "pluginlifecycle",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
