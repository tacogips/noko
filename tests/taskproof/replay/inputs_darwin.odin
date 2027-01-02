package main

import "core:fmt"
import "core:strings"
import q "../../../vendor/raven/quint-odin"

Bounds :: struct { low, high: i64 }
Active :: enum { Boolean, Judgment }
Rule :: struct {
	name: string,
	domain: union {string, Bounds, []i64, Active},
}
Operation :: struct {
	name: string,
	rules: []Rule,
}

HISTORY_OPS := [?]Operation{
	{"init", nil}, {"assess", nil}, {"commit", nil}, {"rollback", nil},
	{"report", nil}, {"reopen", nil},
	{"select", {{"fixture", "first|prior_last|solo|solo_budget|single|round|different|reset|unknown_run|order|reverse|repeat|stale|duplicate|missing_prior|corrupt|human|empty_report|human_clear"}}},
	{"append", {{"row", Active.Judgment}}},
	{"scalar", {{"kind", "attempt|token|wall|proposal|visits|rounds|stall|monitor|binding|cost"},
		{"edge", "disabled|zero|below|equal|over|unknown|maximum|overflow|bound|unbound|malformed|proposal|last|missing_last|distinct_attempts|saturated"}}},
}

// Clock values label the reviewed boundary cases in the ITF. The native
// consumer still decides ownership, ordering, clock soundness and policy.
INTERRUPT_TIMES := [?]i64{48_000_000, 49_000_000, 49_999_999, 50_000_000, 51_000_000}
INTERRUPT_OBSERVED := [?]i64{0, 48_000_000, 49_000_000, 49_999_999, 50_000_000, 51_000_000}
INTERRUPT_SAMPLE := [?]Rule{
	{"wall", INTERRUPT_TIMES[:]}, {"tick", INTERRUPT_TIMES[:]}, {"stored", []i64{0, 50}},
}
INTERRUPT_OPS := [?]Operation{
	{"init", nil}, {"reopen", nil}, {"cancel_pending", nil}, {"lose", nil}, {"reconcile", nil},
	{"configure", {{"mode", "clock|hard|idle|overtaken|report|nested|race"}, {"actionName", "fail|warn|askDirector"},
		{"escalation", Active.Boolean}, {"localBackend", Active.Boolean}}},
	{"admit", {{"actor", Bounds{1, 2}}}},
	{"deliver", {{"actor", Bounds{1, 2}}, {"wall", INTERRUPT_OBSERVED[:]}}},
	{"sample", INTERRUPT_SAMPLE[:]},
	{"progress", {{"wall", []i64{49_000_000, 51_000_000}}, {"tick", []i64{49_000_000, 51_000_000}}}},
	{"nested", {{"wall", []i64{49_000_000}}, {"tick", []i64{49_000_000}}}},
	{"renew", {{"wall", []i64{49_000_000, 50_000_000}}}},
	{"late", {{"wall", []i64{51_000_000}}}},
	{"stop", {{"wall", INTERRUPT_OBSERVED[:]}}}, {"cancel", {{"wall", INTERRUPT_OBSERVED[:]}}},
	{"settle", {{"wall", []i64{49_000_000, 50_000_000, 51_000_000}}, {"binding", "none|current|ordinal|session|attempt|fence|pin|prefix"},
		{"cut", "commit|rollback|lost_reply|report"}}},
}

AUTHORITY_SECOND :: 1_000_000_000
ISSUED :: 100 * AUTHORITY_SECOND
LIVE_WALL :: ISSUED + 1
APPROVAL_END :: 130 * AUTHORITY_SECOND
AUTHORITY_TIMES := [?]i64{ISSUED - 1, ISSUED, LIVE_WALL, APPROVAL_END - 1, APPROVAL_END}
AUTHORITY_ELAPSED := [?]i64{-1, 0, 1, 10 * AUTHORITY_SECOND, 30 * AUTHORITY_SECOND - 1, 30 * AUTHORITY_SECOND}
AUTHORITY_TTL := [?]i64{10 * AUTHORITY_SECOND, 40 * AUTHORITY_SECOND}
AUTHORITY_DEADLINES := [?]i64{110 * AUTHORITY_SECOND, APPROVAL_END}
AUTHORITY_BINDINGS :: "current|store|host|source|answer|manifest|destination|issuer|instance|ticket|slot|generation|commitment|nonce|lease|suffix|prefixVisits|suffixVisits"
HUMAN_BINDINGS :: "human|attempt|session|evidence|toVersion|generation|fence|unreconciled|not_latest|not_applied|machine|successor"
AUTHORITY_OPS := [?]Operation{
	{"init", nil}, {"close", nil}, {"ordinary_start", nil}, {"answer", nil},
	{"reopen", nil}, {"observe", nil}, {"human_finish", nil},
	{"configure", {{"mode", "recovery|gate|transfer|single|budget|human"}}},
	{"suspend", {{"signature", Active.Boolean}, {"cut", "commit|rollback"}}},
	{"recover", {{"signature", Active.Boolean}, {"wall", []i64{LIVE_WALL, APPROVAL_END}}}},
	{"prompt", {{"actor", Bounds{1, 2}}, {"signature", Active.Boolean}, {"approved", Active.Boolean},
		{"binding", AUTHORITY_BINDINGS}, {"wall", AUTHORITY_TIMES[:]}, {"elapsed", AUTHORITY_ELAPSED[:]},
		{"ttl", AUTHORITY_TTL[:]}, {"approvalEnd", AUTHORITY_DEADLINES[:]}}},
	{"transfer", {{"actor", Bounds{1, 2}}, {"signature", Active.Boolean}, {"binding", AUTHORITY_BINDINGS},
		{"wall", AUTHORITY_TIMES[:]}, {"finalWall", AUTHORITY_TIMES[:]}, {"elapsed", AUTHORITY_ELAPSED[:]},
		{"ttl", AUTHORITY_TTL[:]}, {"approvalEnd", AUTHORITY_DEADLINES[:]}, {"cut", "commit|rollback|unknown|unknown_empty"}}},
	{"expire", {{"wall", []i64{200 * AUTHORITY_SECOND}}}},
	{"decide_successor", {{"prefixVisits", []i64{1, 2, 8191, 8192}}, {"suffixVisits", Bounds{0, 2}}}},
	{"authority_decision", {{"signature", Active.Boolean}, {"prefixVisits", Bounds{0, 1}}, {"suffixVisits", Bounds{0, 1}}}},
	{"validate_plan", {{"planLength", []i64{256, 257}}}},
	{"deliver", {{"actor", Bounds{0, 2}}, {"wall", []i64{LIVE_WALL}}}},
	{"enter", {{"actor", Bounds{0, 2}}, {"wall", []i64{LIVE_WALL}}, {"compose", Active.Boolean},
		{"stepName", "next|prefix"}}},
	{"save", {{"actor", Bounds{0, 2}}, {"wall", []i64{LIVE_WALL}}, {"compose", Active.Boolean},
		{"stepName", "next|last"}, {"ordinal", Bounds{0, 1}}, {"cut", "commit|failed_report|lost_reply"}}},
	{"human_decision", {{"binding", HUMAN_BINDINGS}}},
	{"human_start", {{"binding", HUMAN_BINDINGS}}},
	{"successor_with_human", {{"binding", "human"}}},
}

operation_table :: proc(model: Model) -> []Operation {
	switch model {
	case .History: return HISTORY_OPS[:]
	case .Interrupt: return INTERRUPT_OPS[:]
	case .Authority: return AUTHORITY_OPS[:]
	}
	return nil
}

one_of :: proc(value, choices: string) -> bool {
	left := choices
	for {
		index := strings.index_byte(left, '|')
		if index < 0 do return value == left
		if value == left[:index] do return true
		left = left[index+1:]
	}
}

inactive :: proc(value: q.Json_Value) -> bool {
	#partial switch v in value {
	case bool: return !v
	case string: return v == ""
	case q.Json_Object:
		if n, ok := wrapped_integer(value); ok do return n == "0"
		for field in v {
			if !inactive(field.value) do return false
		}
		return true
	}
	return false
}

// Call only after record_fields has verified the complete input wire shape.
input_valid :: proc(site: Site, op: string, input: q.Json_Object) -> bool {
	for operation in operation_table(site.model) {
		if operation.name != op do continue
		for field in input {
			if field.key == "op" do continue
			if !operand_valid(site, field, operation.rules) do return false
		}
		if site.model == .History && op == "scalar" {
			kind := member(input, "kind").(string)
			edge := member(input, "edge").(string)
			edges := "disabled|zero|below|equal|over|unknown|maximum|overflow"
			switch kind {
			case "binding": edges = "bound|unbound|malformed|proposal"
			case "cost": edges = "last|missing_last|distinct_attempts|saturated"
			case "monitor": edges = "zero|equal|over"
			}
			if !one_of(edge, edges) do return invalid(site, "input.edge", "unsupported edge for scalar kind")
		}
		return true
	}
	return invalid(site, "input.op", fmt.tprintf("unknown operation %q", op))
}

operand_valid :: proc(site: Site, field: q.Json_Member, rules: []Rule) -> bool {
	for rule in rules {
		if rule.name != field.key do continue
		switch domain in rule.domain {
		case string:
			if text, ok := field.value.(string); ok && one_of(text, domain) do return true
		case Bounds:
			b, _ := wrapped_integer(field.value)
			if n, ok := q.to_i64(b); ok && n >= domain.low && n <= domain.high do return true
		case []i64:
			b, _ := wrapped_integer(field.value)
			if n, ok := q.to_i64(b); ok {
				for allowed in domain {
					if n == allowed do return true
				}
			}
		case Active:
			switch domain {
			case .Boolean: return true // checked by the wire schema
			case .Judgment:
				row := field.value.(q.Json_Object)
				for constraint in ([?][2]string{{"gate", "g|h"}, {"execution", "e"}, {"stepId", "review"},
					{"verdict", "accepted|rejected|needs_work"}, {"finding", "|A|B"}}) {
					if !one_of(member(row, constraint[0]).(string), constraint[1]) {
						return invalid(site, fmt.tprintf("input.row.%s", constraint[0]), "invalid judgment operand")
					}
				}
				return true
			}
		}
		return invalid(site, fmt.tprintf("input.%s", field.key), "invalid operand for operation")
	}
	if inactive(field.value) do return true
	return invalid(site, fmt.tprintf("input.%s", field.key), "expected canonical inactive operand")
}
