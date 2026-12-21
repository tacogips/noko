package flowusage

// Workflow usage settlement for one successful local run. The collector from
// odin/flowrun holds accepted attempt snapshots. This package folds them
// through the checked odin/agentusage ledger and renders one bounded ASCII
// summary line. No IO, no provider data and no raw frames. Any defect is
// `.Internal` so the caller never publishes a partial or invented total.

import "core:mem"
import au "../agentusage"
import fr "../flowrun"

MAX_LINE :: 512
PREFIX :: "noko: workflow usage attempts="

// Settled totals. A field is `known` only when every accepted row reported it.
Field :: struct {
	known: bool,
	sum:   u128,
}

Totals :: struct {
	attempts:  u32,
	input:     Field,
	output:    Field,
	cached:    Field,
	total:     Field,
	reasoning: Field,
	cost_nano: Field,
}

// The ledger names only the Claude and Codex providers. Every other route
// has no ledger key and is never relabeled. Its rows are folded by `fold_own`.
@(private)
key_for :: proc(run_id: u64, s: fr.Usage_Snapshot) -> (au.Key, bool) {
	k := au.Key {
		run        = run_id,
		generation = 1,
		route_id   = 1,
		serial     = s.ticket.serial,
		step       = s.ticket.step,
		wave       = s.ticket.wave,
		item       = s.ticket.item,
	}
	#partial switch s.route {
	case .Claude_Code:
		k.provider, k.transport = .Claude_Code, .Claude_Stream
	case .Codex:
		k.provider, k.transport = .Codex, .Codex_App_Server
	case .Antigravity, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		return {}, false // never relabeled
	}
	return k, true
}

// Rows of the routes without a ledger provider. Same single interval rule as
// the ledger: a field is known only when every row reported it. Sums of at
// most 256 u64 values never overflow u128.
@(private)
Own_Rows :: struct {
	count: u32,
	known: [au.ADD_COUNT]u32,
	sum:   [au.ADD_COUNT]u128,
}

// Same dimension rules the ledger enforces for its own rows.
@(private)
own_key_ok :: proc(run_id: u64, s: fr.Usage_Snapshot) -> bool {
	t := s.ticket
	if t.run_id != run_id || t.serial == 0 || t.step >= au.MAX_STEPS {
		return false
	}
	if t.wave == 0 {
		return t.item == 0
	}
	return t.wave < t.serial && t.item < au.MAX_ITEMS
}

@(private)
fold_own :: proc(o: ^Own_Rows, run_id: u64, s: fr.Usage_Snapshot) -> bool {
	if !own_key_ok(run_id, s) {
		return false
	}
	sample, st := au.canonical_sample(s.usage)
	if st != .Applied {
		return false
	}
	for f in au.Add_Field {
		v, present := au.add_value(sample, f)
		if present {
			o.known[int(f)] += 1
			o.sum[int(f)] += u128(v)
		}
	}
	o.count += 1
	return true
}

// Fold the collector in ascending serial order into a private fresh ledger.
// `l` must be zeroed storage owned by the caller and is wiped by the caller.
fold :: proc(c: ^fr.Usage_Collector, run_id: u64, l: ^au.Ledger) -> (Totals, fr.Code) {
	if c == nil || l == nil || run_id == 0 || c.failed {
		return {}, .Internal
	}
	if au.init(l, run_id) != .Applied {
		return {}, .Internal
	}
	accepted: u32
	mapped: u32
	own: Own_Rows
	for row in c.rows {
		if !row.valid {
			continue
		}
		key, ok := key_for(run_id, row)
		if ok {
			if au.reserve(l, key) != .Applied {
				return {}, .Internal
			}
			rc := au.Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = row.usage}
			if au.finish(l, key, rc) != .Applied {
				return {}, .Internal
			}
			mapped += 1
		} else if !fold_own(&own, run_id, row) {
			return {}, .Internal
		}
		accepted += 1
	}
	if accepted != c.count || mapped + own.count != accepted {
		return {}, .Internal
	}
	sum, st := au.summary(l, .All)
	if st != .Applied || sum.pending != 0 || sum.sealed != mapped {
		return {}, .Internal
	}
	out := Totals{attempts = accepted}
	// Known only when every ledger row and every other row reported the field.
	// With no attempt at all nothing is known.
	set :: proc(sum: au.Summary, own: Own_Rows, mapped, accepted: u32, f: au.Add_Field) -> Field {
		if accepted == 0 || own.known[int(f)] != own.count {
			return {}
		}
		total := own.sum[int(f)]
		if mapped > 0 {
			if au.classify_field(sum, f) == .Complete {
				total += sum.fields[int(f)].sum
			} else {
				return {}
			}
		}
		return {known = true, sum = total}
	}
	out.input = set(sum, own, mapped, accepted, .Input)
	out.output = set(sum, own, mapped, accepted, .Output)
	out.cached = set(sum, own, mapped, accepted, .Cached_Input)
	out.total = set(sum, own, mapped, accepted, .Total)
	out.reasoning = set(sum, own, mapped, accepted, .Reasoning_Output)
	out.cost_nano = set(sum, own, mapped, accepted, .Cost)
	return out, .None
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

@(private)
put :: proc(buf: []u8, n: ^int, s: string) -> bool {
	if n^ + len(s) > len(buf) {
		return false
	}
	copy(buf[n^:], s)
	n^ += len(s)
	return true
}

@(private)
put_u128 :: proc(buf: []u8, n: ^int, v: u128, min_digits: int) -> bool {
	digits: [40]u8
	c: int
	x := v
	for x > 0 {
		digits[c] = u8('0' + x % 10)
		c += 1
		x /= 10
	}
	for c < min_digits {
		digits[c] = '0'
		c += 1
	}
	if c == 0 {
		return put(buf, n, "0")
	}
	if n^ + c > len(buf) {
		return false
	}
	for c > 0 {
		c -= 1
		buf[n^] = digits[c]
		n^ += 1
	}
	return true
}

@(private)
put_field :: proc(buf: []u8, n: ^int, name: string, f: Field) -> bool {
	put(buf, n, name) or_return
	if !f.known {
		return put(buf, n, "?")
	}
	return put_u128(buf, n, f.sum, 0)
}

// One LF terminated line of at most MAX_LINE bytes. Capacity is checked before
// every append. The line is borrowed from `dst`.
render :: proc(t: Totals, dst: []u8) -> (string, fr.Code) {
	n: int
	ok := put(dst, &n, PREFIX) &&
	      put_u128(dst, &n, u128(t.attempts), 0) &&
	      put_field(dst, &n, " input=", t.input) &&
	      put_field(dst, &n, " output=", t.output) &&
	      put_field(dst, &n, " cached=", t.cached) &&
	      put_field(dst, &n, " total=", t.total) &&
	      put_field(dst, &n, " reasoning=", t.reasoning) &&
	      put(dst, &n, " cost_usd=")
	if ok {
		if t.cost_nano.known {
			ok = put_u128(dst, &n, t.cost_nano.sum / au.NANO_SCALE, 0) &&
			     put(dst, &n, ".") &&
			     put_u128(dst, &n, t.cost_nano.sum % au.NANO_SCALE, 9)
		} else {
			ok = put(dst, &n, "?")
		}
	}
	if !ok || !put(dst, &n, "\n") || n > MAX_LINE {
		return "", .Internal
	}
	return string(dst[:n]), .None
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
