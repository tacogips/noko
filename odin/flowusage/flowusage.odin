package flowusage

// Workflow usage settlement for one successful local run. The collector from
// odin/flowrun holds accepted attempt snapshots. This package maps each local
// grant route to its Miko vendor, settles it through odin/agentusage, sums
// HTTP turns beside the ledger and projects the totals. No IO, no provider
// data and no raw frames. Any defect is `.Internal` so the caller never
// publishes a partial or invented total.

import "core:mem"
import au "../agentusage"
import fr "../flowrun"
import agent "../../vendor/miko/agent"

MAX_LINE :: au.MAX_LINE
PREFIX :: au.WORKFLOW_PREFIX

// Settled totals. A field is `known` only when every accepted row reported it.
Field :: au.Value

Totals :: struct {
	attempts:  u32,
	input:     Field,
	output:    Field,
	cached:    Field,
	total:     Field,
	reasoning: Field,
	cost_nano: Field,
}

// Explicit mapping of the grant routes. On failure the vendor is meaningless.
// An HTTP turn snapshot names no vendor, so it never enters the ledger.
@(private)
route_vendor :: proc(route: fr.Grant_Route) -> (agent.Vendor, bool) {
	switch route {
	case .Claude_Code:  return .ClaudeCode, true
	case .Codex:        return .Codex, true
	case .Antigravity:  return .Antigravity, true
	case .Pi_Rpc:       return .PiRpc, true
	case .Cursor_Acp:   return .CursorAcp, true
	case .Kiro_Acp:     return .KiroAcp, true
	case .OpenCode_Acp: return .OpenCodeAcp, true
	case .Muse_Acp:     return .MuseAcp, true
	case .Http_Turn:    return {}, false
	}
	return {}, false
}

// Rows of `.Http_Turn`, summed outside the ledger in ledger summary terms.
@(private)
Http_Rows :: struct {
	count:  u32,
	fields: [au.ADD_COUNT]au.Field_Summary,
}

// Same ticket dimensions the ledger enforces, applied to every row.
@(private)
row_admitted :: proc(run_id: u64, s: fr.Usage_Snapshot, index: int) -> bool {
	t := s.ticket
	if t.run_id != run_id || u64(t.serial) != u64(index) + 1 || t.serial > au.MAX_SLOTS || t.step >= au.MAX_STEPS {
		return false
	}
	if t.wave == 0 {
		return t.item == 0
	}
	return t.wave < t.serial && t.item < au.MAX_ITEMS
}

// The one ledger key of a vendor row. ok=false for every unmapped route.
@(private)
vendor_key :: proc(run_id: u64, s: fr.Usage_Snapshot) -> (au.Key, bool) {
	vendor, admitted := route_vendor(s.route)
	if !admitted {
		return {}, false
	}
	at := au.Position {
		serial = s.ticket.serial,
		step   = s.ticket.step,
		wave   = s.ticket.wave,
		item   = s.ticket.item,
	}
	return au.bind(vendor, run_id, u64(s.route) + 1, at)
}

// Add one HTTP sample with the ledger's checks, rounding and presence rules.
@(private)
http_add :: proc(h: ^Http_Rows, usage: agent.Usage) -> bool {
	sample, status := au.canonical_sample(usage)
	if status != .Applied {
		return false
	}
	for f in au.Add_Field {
		v, present := au.add_value(sample, f)
		if !present {
			continue
		}
		fs := &h.fields[int(f)]
		if fs.sum > max(u128) - u128(v) {
			return false
		}
		fs.sum += u128(v)
		fs.known_intervals += 1
		fs.full_rows += 1
	}
	h.count += 1
	return true
}

// Fold the collector in ascending serial order. Vendor rows settle into a
// private fresh ledger and HTTP rows into private sums. `l` must be zeroed
// storage owned by the caller and is wiped by the caller.
fold :: proc(c: ^fr.Usage_Collector, run_id: u64, l: ^au.Ledger) -> (Totals, fr.Code) {
	if c == nil || l == nil || run_id == 0 || c.failed {
		return {}, .Internal
	}
	if au.init(l, run_id) != .Applied {
		return {}, .Internal
	}
	http: Http_Rows
	for s, index in c.rows {
		if !s.valid {
			continue
		}
		if !row_admitted(run_id, s, index) {
			return {}, .Internal
		}
		if s.route == .Http_Turn {
			if !http_add(&http, s.usage) {
				return {}, .Internal
			}
			continue
		}
		key, bound := vendor_key(run_id, s)
		if !bound || au.settle_success(l, key, s.usage) != .Applied {
			return {}, .Internal
		}
	}
	return project_totals(c, run_id, l, &http)
}

// Read-only projection. Every occupied collector slot must be exactly one
// sealed ledger success under its own key, or one HTTP row with an empty slot.
@(private)
project_totals :: proc(c: ^fr.Usage_Collector, run_id: u64, l: ^au.Ledger, http: ^Http_Rows) -> (Totals, fr.Code) {
	if c == nil || l == nil || http == nil || run_id == 0 || c.failed || !l.initialized || l.run != run_id {
		return {}, .Internal
	}
	occupied, vendors, turns: u32
	for s, index in c.rows {
		if !s.valid {
			continue
		}
		if !row_admitted(run_id, s, index) {
			return {}, .Internal
		}
		occupied += 1
		row, status := au.read(l, s.ticket.serial)
		if s.route == .Http_Turn {
			if status != .Empty {
				return {}, .Internal
			}
			turns += 1
			continue
		}
		key, bound := vendor_key(run_id, s)
		if !bound || status != .Applied || row.key != key || row.epoch != 1 || row.disposition != .Success {
			return {}, .Internal
		}
		vendors += 1
	}
	sum, st := au.summary(l, .All)
	if st != .Applied || sum.pending != 0 || sum.sealed != vendors ||
	   sum.disp_counts[int(au.Disposition.Success)] != vendors ||
	   turns != http.count || occupied != c.count {
		return {}, .Internal
	}
	// HTTP rows join every denominator of a local summary copy.
	merged := sum
	for f in au.Add_Field {
		fs := &merged.fields[int(f)]
		own := http.fields[int(f)]
		if fs.sum > max(u128) - own.sum {
			return {}, .Internal
		}
		fs.sum += own.sum
		fs.known_intervals += own.known_intervals
		fs.total_intervals += u64(http.count)
		fs.full_rows += own.full_rows
	}
	// With no attempt at all nothing is known.
	values := au.project_values(merged)
	return Totals {
		attempts  = occupied,
		input     = values[int(au.Add_Field.Input)],
		output    = values[int(au.Add_Field.Output)],
		cached    = values[int(au.Add_Field.Cached_Input)],
		total     = values[int(au.Add_Field.Total)],
		reasoning = values[int(au.Add_Field.Reasoning_Output)],
		cost_nano = values[int(au.Add_Field.Cost)],
	}, .None
}

// Fold with a heap ledger from `a` that is wiped and freed on every path.
settle :: proc(c: ^fr.Usage_Collector, run_id: u64, a: mem.Allocator) -> (Totals, fr.Code) {
	l, err := new(au.Ledger, a)
	if err != nil {
		return {}, .Out_Of_Memory
	}
	defer {
		mem.zero_explicit(l, size_of(au.Ledger))
		free(l, a)
	}
	return fold(c, run_id, l)
}

// One LF terminated line of at most MAX_LINE bytes. The line is borrowed from
// `dst`, which is unchanged on failure.
render :: proc(t: Totals, dst: []u8) -> (string, fr.Code) {
	values: [au.ADD_COUNT]au.Value
	values[int(au.Add_Field.Input)] = t.input
	values[int(au.Add_Field.Output)] = t.output
	values[int(au.Add_Field.Cached_Input)] = t.cached
	values[int(au.Add_Field.Total)] = t.total
	values[int(au.Add_Field.Reasoning_Output)] = t.reasoning
	values[int(au.Add_Field.Cost)] = t.cost_nano
	line, status := au.render_totals(dst, t.attempts, values)
	if status != .Applied {
		return "", .Internal
	}
	return line, .None
}

// Settle and render in one call. `dst` must hold at least MAX_LINE bytes.
summary_line :: proc(c: ^fr.Usage_Collector, run_id: u64, dst: []u8, a: mem.Allocator) -> (string, fr.Code) {
	if len(dst) < MAX_LINE {
		return "", .Internal
	}
	t, code := settle(c, run_id, a)
	if code != .None {
		return "", code
	}
	return render(t, dst[:MAX_LINE])
}
