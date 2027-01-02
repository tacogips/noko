package modelcatalog

import "core:mem"
import "core:strings"
import pv "../providers"

// Reasoning efforts survive for these backends only.
keeps_efforts :: proc "contextless" (d: pv.Driver) -> bool {
	return d == .Codex || d == .OpenAI || d == .Antigravity
}

// Canonical backend ID, then exact model ID, both by UTF-8 bytes. The wire
// renaming happens later.
@(private)
key_order :: proc "contextless" (a_backend: pv.Driver, a_id: string, b_backend: pv.Driver, b_id: string) -> int {
	x, y := pv.driver_id(a_backend), pv.driver_id(b_backend)
	if x != y {return x < y ? -1 : 1}
	if a_id != b_id {return a_id < b_id ? -1 : 1}
	return 0
}

@(private)
Group :: struct {
	win:    int, // greatest (layer, serialized bytes)
	report: int, // greatest reported input, or -1
	tags:   Sources,
}

// True when the serialized form of a sorts after that of b.
@(private)
serialized_after :: proc(a, b: ^Entry, x, y: ^strings.Builder) -> bool {
	strings.builder_reset(x)
	strings.builder_reset(y)
	entry_json(x, a)
	entry_json(y, b)
	return strings.to_string(x^) > strings.to_string(y^)
}

// The greatest serialized form any admitted entry can take, so comparisons
// never grow a builder.
@(private)
serialized_bound :: proc(candidates: []Candidate) -> int {
	most := 0
	for &c in candidates {
		n := 160 + len(c.id) + len(c.label)
		for i in 0 ..< c.effort_count {n += len(c.efforts[i]) + 3}
		for option in c.options {n += len(option.name) + len(option.value) + 6}
		most = max(most, n)
	}
	return 6 * most // every byte escaped
}

// Group by backend and ID and keep the groups sorted. The result does not
// depend on candidate order. The caller owns the result, which borrows the
// candidate strings.
merge :: proc(candidates: []Candidate, allocator := context.allocator) -> (out: []Entry, r: Reason) {
	if len(candidates) > MAX_CANDIDATES {return nil, .Too_Many}
	for &c in candidates {
		if c.effort_count < 0 || c.effort_count > MAX_EFFORTS {return nil, .Too_Many}
	}
	if len(candidates) == 0 {return nil, .None}
	groups, gerr := make([]Group, len(candidates), allocator)
	if gerr != nil {return nil, .Memory}
	defer delete(groups, allocator)
	bound := serialized_bound(candidates)
	x, xerr := strings.builder_make_len_cap(0, bound, allocator)
	if xerr != nil {return nil, .Memory}
	defer strings.builder_destroy(&x)
	y, yerr := strings.builder_make_len_cap(0, bound, allocator)
	if yerr != nil {return nil, .Memory}
	defer strings.builder_destroy(&y)

	count := 0
	for &c, index in candidates {
		lo, hi := 0, count
		for lo < hi {
			mid := (lo + hi) / 2
			head := &candidates[groups[mid].win]
			if key_order(head.backend, head.id, c.backend, c.id) < 0 {lo = mid + 1} else {hi = mid}
		}
		found := false
		if lo < count {
			head := &candidates[groups[lo].win]
			found = key_order(head.backend, head.id, c.backend, c.id) == 0
		}
		if !found {
			if count > lo {mem.copy(&groups[lo + 1], &groups[lo], (count - lo) * size_of(Group))}
			count += 1
			groups[lo] = Group{win = index, report = -1, tags = c.sources + {c.layer}}
			if c.layer == .Reported {groups[lo].report = index}
			continue
		}
		g := &groups[lo]
		g.tags += c.sources + {c.layer}
		win := &candidates[g.win]
		if c.layer > win.layer || (c.layer == win.layer && serialized_after(&c.entry, &win.entry, &x, &y)) {
			g.win = index
		}
		if c.layer == .Reported && (g.report < 0 || serialized_after(&c.entry, &candidates[g.report].entry, &x, &y)) {
			g.report = index
		}
	}

	entries, eerr := make([]Entry, count, allocator)
	if eerr != nil {return nil, .Memory}
	for i in 0 ..< count {
		g := groups[i]
		e := &entries[i]
		e^ = candidates[g.win].entry
		e.sources = g.tags
		if !keeps_efforts(e.backend) {
			e.effort_count = 0
			e.efforts = {}
		}
		// Reported label and options override even a custom winner.
		if g.report >= 0 {
			e.label = candidates[g.report].label
			e.options = candidates[g.report].options
		}
	}
	return entries, .None
}

// Every declaration of one checked snapshot, through the same view and model
// projection the GraphQL catalog uses. Configured defaults are the Default
// layer and registrations are the Custom layer. reported rows are the host's
// fetched lists and form the Reported layer. No durable manifest exists, so
// that layer is not produced here. Strings borrow the snapshot and reported.
// The caller owns the slice.
snapshot_candidates :: proc(snap: ^pv.Snapshot, allocator := context.allocator, reported: []Candidate = nil) -> (out: []Candidate, r: Reason) {
	if len(reported) > MAX_REPORTED {return nil, .Too_Many}
	total := len(reported)
	models: [pv.MAX_VIEW_MODELS]pv.Model_View
	for i in 0 ..< pv.view_count(snap) {
		n := pv.instance_models(pv.view_at(snap, i), &models)
		for k in 0 ..< n {
			total += (.Default in models[k].sources ? 1 : 0) + (.Custom in models[k].sources ? 1 : 0)
		}
	}
	if total > MAX_CANDIDATES {return nil, .Too_Many}
	rows, err := make([]Candidate, total, allocator)
	if err != nil {return nil, .Memory}
	at := 0
	for i in 0 ..< pv.view_count(snap) {
		v := pv.view_at(snap, i)
		n := pv.instance_models(v, &models)
		for k in 0 ..< n {
			m := &models[k]
			if .Default in m.sources {
				row := &rows[at]
				row.backend, row.id, row.label = v.driver, m.id, m.id
				if m.effort != "" {
					row.efforts[0] = m.effort
					row.effort_count = 1
				}
				row.layer = .Default
				at += 1
			}
			if .Custom in m.sources {
				row := &rows[at]
				row.backend, row.id, row.label = v.driver, m.id, m.id
				row.layer = .Custom
				at += 1
			}
		}
	}
	for row in reported {
		rows[at] = row
		rows[at].layer = .Reported
		at += 1
	}
	return rows, .None
}

// What a `--provider` value names. present distinguishes an absent filter from
// an explicitly empty one.
Filter :: struct {
	present: bool,
	value:   string,
}

// The syntax guard, decided before any IO.
filter_syntax :: proc "contextless" (f: Filter) -> Reason {
	if !f.present {return .None}
	if _, ok := pv.driver_parse(f.value); ok {return .None}
	if pv.valid_id(f.value) {return .None}
	return .Provider_Invalid
}

// A recognized backend first, then an exact registration to its driver. .None
// selects every driver.
filter_driver :: proc "contextless" (snap: ^pv.Snapshot, f: Filter) -> (pv.Driver, Reason) {
	if r := filter_syntax(f); r != .None {return .None, r}
	if !f.present {return .None, .None}
	if d, ok := pv.driver_parse(f.value); ok {return d, .None}
	i := pv.find_registration(snap, f.value)
	if i < 0 {return .None, .Provider_Unknown}
	return snap.regs[i].driver, .None
}

// Keep the rows of one driver in place, preserving order.
restrict :: proc "contextless" (entries: []Entry, d: pv.Driver) -> []Entry {
	if d == .None {return entries}
	n := 0
	for i in 0 ..< len(entries) {
		if entries[i].backend == d {
			entries[n] = entries[i]
			n += 1
		}
	}
	return entries[:n]
}

// The first row with exactly this model ID, in catalog order.
show_index :: proc "contextless" (entries: []Entry, id: string) -> int {
	for i in 0 ..< len(entries) {
		if entries[i].id == id {return i}
	}
	return -1
}

// The complete list decision. storage is the merged slice the caller deletes.
// rows is the selected part of it. Both borrow the snapshot.
catalog :: proc(snap: ^pv.Snapshot, f: Filter, allocator := context.allocator, reported: []Candidate = nil) -> (storage, rows: []Entry, r: Reason) {
	driver, fr := filter_driver(snap, f)
	if fr != .None {return nil, nil, fr}
	candidates, cr := snapshot_candidates(snap, allocator, reported)
	if cr != .None {return nil, nil, cr}
	defer delete(candidates, allocator)
	merged, mr := merge(candidates, allocator)
	if mr != .None {return nil, nil, mr}
	// Entries copy their fields, so the candidate slice can be released. Their
	// strings borrow the snapshot and reported.
	return merged, restrict(merged, driver), .None
}
