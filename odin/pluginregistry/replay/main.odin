package main

// ITF replay runner for odin/pluginregistry/model.qnt. Every operation runs
// through the production decode, decide and encode calls over two registry
// documents held in fixed buffers. Expected values are never copied into the
// runner state.

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import reg ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"ua", "ub", "ug", "pa", "drift", "journal", "rows", "hidden", "result", "writes", "lines"}
INP_FIELDS := [?]string{"op", "scope", "id", "want", "now", "fmt", "events"}
ENTRY_FIELDS := [?]string{"enabled", "updated"}

BASE_SECONDS :: 1_735_786_000
STORES := [2]string{"/fx/user/.noko/plugins", "/fx/project/.noko/plugins"}
CAP :: 4096

Action :: struct {
	op, scope, id, format: string,
	want:                  bool,
	now, events:           i64,
}

Entry :: struct {
	enabled: bool,
	updated: i64,
}

Expected :: struct {
	entries:                [4]Entry,
	drift, journal, hidden: bool,
	rows:                   []string,
	result:                 string,
	writes, lines:          i64,
}

State :: struct {
	initialized:    bool,
	docs:           [2][CAP]u8,
	sizes:          [2]int,
	drift, journal: bool,
	hidden:         bool,
	rows:           [4]string,
	row_count:      int,
	result:         string,
	writes, lines:  i64,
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
	act.op = one_of(q.field_value(inp, "op"), []string{"start", "list", "toggle", "log", "drift", "journal"}, "unknown op") or_return
	act.scope = one_of(q.field_value(inp, "scope"), []string{"user", "project"}, "unknown scope") or_return
	act.id = one_of(q.field_value(inp, "id"), []string{"alpha", "beta", "ghost", "zeta"}, "unknown id") or_return
	act.format = one_of(q.field_value(inp, "fmt"), []string{"text", "json"}, "unknown format") or_return
	act.want = q.expect_bool(q.field_value(inp, "want")) or_return
	act.now = q.expect_int(q.field_value(inp, "now"), i64) or_return
	act.events = q.expect_int(q.field_value(inp, "events"), i64) or_return
	if act.now < 0 || act.now > 100 || act.events < 0 || act.events > 2 {
		return act, fault("number outside the model alphabet")
	}
	return
}

decode_entry :: proc(v: q.Value) -> (e: Entry, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, ENTRY_FIELDS[:]) or_return
	e.enabled = q.expect_bool(q.field_value(r, "enabled")) or_return
	e.updated = q.expect_int(q.field_value(r, "updated"), i64) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	for name, i in ([4]string{"ua", "ub", "ug", "pa"}) {
		e.entries[i] = decode_entry(q.field_value(st, name)) or_return
	}
	e.drift = q.expect_bool(q.field_value(st, "drift")) or_return
	e.journal = q.expect_bool(q.field_value(st, "journal")) or_return
	e.hidden = q.expect_bool(q.field_value(st, "hidden")) or_return
	e.result = q.expect_string(q.field_value(st, "result")) or_return
	e.writes = q.expect_int(q.field_value(st, "writes"), i64) or_return
	e.lines = q.expect_int(q.field_value(st, "lines"), i64) or_return
	list := q.expect_list(q.field_value(st, "rows")) or_return
	rows, alloc_err := make([]string, len(list), a)
	if alloc_err != nil {return e, fault("out of memory")}
	for item, i in list {
		rows[i] = q.expect_string(item) or_return
	}
	e.rows = rows
	return
}

manifest_text :: proc(buf: []u8, id, version: string) -> string {
	return fmt.bprintf(buf, "id='%s'\nname='N'\nversion='%s'\n", id, version)
}

hex_of :: proc(data: string, out: ^[64]u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)data)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for b, i in sum {
		out[2 * i], out[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
	return string(out[:])
}

seed :: proc(s: ^State, slot: int, id: string, enabled: bool, tier: string, first: bool) {
	scope := slot == 0 ? "user" : "project"
	text: [128]u8
	hex: [64]u8
	digest := hex_of(manifest_text(text[:], id, "1.0.0"), &hex)
	written := fmt.bprintf(
		s.docs[slot][s.sizes[slot]:],
		`%s{{"enabled":%t,"binary_digests":{{}},"trust_tier":%s,"id":"%s","installed_at":"2025-01-02T02:46:40Z","manifest_digest":"%s","root_path":"/fx/src/%s-%s","source_kind":"Linked","source_uri":"file:///fx/src/%s-%s","updated_at":"2025-01-02T02:46:50Z"}}`,
		first ? `{"records":[` : ",",
		enabled,
		tier,
		id,
		digest,
		scope,
		id,
		scope,
		id,
	)
	s.sizes[slot] += len(written)
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	s^ = State{}
	seed(s, 0, "alpha", true, `"Read"`, true)
	seed(s, 0, "beta", false, `"Read"`, false)
	seed(s, 0, "ghost", true, "null", false)
	seed(s, 1, "alpha", true, `"Read"`, true)
	for slot in 0 ..< 2 {
		s.sizes[slot] += copy(s.docs[slot][s.sizes[slot]:], "],\"version\":1}\n")
	}
	s.result = "ok"
	s.initialized = true
	return true
}

Admitting :: struct {
	slot:  int,
	drift: bool,
	text:  [128]u8,
}

admit :: proc(user: rawptr, record: ^reg.Record) -> (string, reg.Status) {
	ctx := cast(^Admitting)user
	version := ctx.drift && ctx.slot == 0 && record.id == "alpha" ? "2.0.0" : "1.0.0"
	manifest := manifest_text(ctx.text[:], record.id, version)
	return reg.admit_manifest(record, transmute([]u8)manifest)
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
	}
	return "other"
}

TOKENS := [?]string {
	"alpha-on", "alpha-off", "alpha-on-v1", "alpha-off-v1",
	"beta-on", "beta-off", "beta-on-v1", "beta-off-v1",
}

// A row of the production output as one model token. Anything else is kept
// visible as an unexpected row.
token :: proc(id: string, enabled: bool, version: string) -> string {
	buf: [64]u8
	suffix := version == "" ? "" : version == "1.0.0" ? "-v1" : "-other"
	want := fmt.bprintf(buf[:], "%s-%s%s", id, enabled ? "on" : "off", suffix)
	for t in TOKENS {
		if t == want {return t}
	}
	return "unexpected"
}

between :: proc(s, open, close: string) -> string {
	at := strings.index(s, open)
	if at < 0 {return ""}
	rest := s[at + len(open):]
	end := strings.index(rest, close)
	return end < 0 ? "" : rest[:end]
}

push_row :: proc(s: ^State, row: string) {
	if s.row_count < len(s.rows) {
		s.rows[s.row_count] = row
		s.row_count += 1
	}
}

read_rows :: proc(s: ^State, output: string, format: reg.Format) {
	rest := output
	if format == .Text {
		for len(rest) > 0 {
			nl := strings.index_byte(rest, '\n')
			if nl < 0 {break}
			line := rest[:nl]
			rest = rest[nl + 1:]
			tab := strings.index_byte(line, '\t')
			if tab < 0 {
				push_row(s, "unexpected")
				continue
			}
			push_row(s, token(line[:tab], line[tab + 1:] == "enabled", ""))
		}
		return
	}
	for {
		end := strings.index_byte(rest, '}')
		if end < 0 {break}
		object := rest[:end]
		rest = rest[end + 1:]
		id := between(object, `"name":"`, `"`)
		state := between(object, `"state":"`, `"`)
		version := between(object, `"version":"`, `"`)
		push_row(s, token(id, state == "enabled", version))
	}
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	s.row_count, s.hidden, s.lines = 0, false, 0
	switch act.op {
	case "drift":
		s.drift, s.result = true, "ok"
		return true
	case "journal":
		s.journal, s.result = true, "ok"
		return true
	case "list", "toggle", "log":
	case:
		return false
	}
	scope: reg.Scope = act.scope == "user" ? .User : .Project
	slot := reg.base_dir(scope, "user", "project") == "user" ? 0 : 1
	doc, status := reg.decode(string(s.docs[slot][:s.sizes[slot]]), STORES[slot], context.allocator)
	if status != .Ok {
		s.result = "undecodable"
		return true
	}
	defer reg.destroy_document(&doc)
	ctx := Admitting{slot = slot, drift = s.drift}
	switch act.op {
	case "list":
		format: reg.Format = act.format == "json" ? .Json : .Text
		out := make([dynamic]u8)
		defer delete(out)
		hidden, listed := reg.list(&doc, format, s.journal, admit, &ctx, &out)
		s.result = result_of(listed)
		if listed == .Ok {
			s.hidden = hidden
			read_rows(s, string(out[:]), format)
		}
	case "toggle":
		now := reg.Instant{seconds = BASE_SECONDS + act.now}
		changed, toggled := reg.toggle(&doc, act.id, act.want, now, s.journal, admit, &ctx)
		s.result = result_of(toggled)
		if toggled == .Ok && changed {
			data, encoded := reg.encode(&doc, context.allocator)
			if encoded != .Ok {return false}
			defer delete(data)
			if len(data) > CAP {return false}
			s.sizes[slot] = copy(s.docs[slot][:], data[:])
			s.writes += 1
		}
	case "log":
		gate := reg.log_gate(&doc, act.id, s.journal)
		s.result = result_of(gate)
		if gate == .Ok {
			log := [2]string{"{\"n\":\"canary\"}\n", "{\"n\":\"canary\"}\n{\"m\":1}\n"}
			input := act.events == 0 ? "" : log[act.events - 1]
			out := make([dynamic]u8)
			defer delete(out)
			if reg.redact_log(transmute([]u8)input, context.allocator, &out) != .Ok {return false}
			rest := string(out[:])
			for strings.has_prefix(rest, "[redacted]\n") {
				rest = rest[len("[redacted]\n"):]
				s.lines += 1
			}
			if rest != "" {s.lines = -1}
		}
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	names := [4]string{"ua", "ub", "ug", "pa"}
	ids := [4]string{"alpha", "beta", "ghost", "alpha"}
	slots := [4]int{0, 0, 0, 1}
	ok := true
	for i in 0 ..< 4 {
		slot := slots[i]
		actual: Entry
		present := false
		doc, status := reg.decode(string(s.docs[slot][:s.sizes[slot]]), STORES[slot], context.allocator)
		if status == .Ok {
			for r in doc.records {
				if r.id != ids[i] {continue}
				present = true
				actual = {r.enabled, r.updated_at.seconds - BASE_SECONDS}
			}
			reg.destroy_document(&doc)
		}
		ok = q.check_field(diffs, names[i], true, present) && ok
		if present {
			ok = q.check_field(diffs, names[i], e.entries[i].enabled, actual.enabled) && ok
			ok = q.check_field(diffs, names[i], e.entries[i].updated, actual.updated) && ok
		}
	}
	ok = q.check_field(diffs, "drift", e.drift, s.drift) && ok
	ok = q.check_field(diffs, "journal", e.journal, s.journal) && ok
	ok = q.check_field(diffs, "hidden", e.hidden, s.hidden) && ok
	ok = q.check_field(diffs, "result", e.result, s.result) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "lines", e.lines, s.lines) && ok
	ok = q.check_list(diffs, "rows", e.rows, s.rows[:s.row_count]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "pluginregistry",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
