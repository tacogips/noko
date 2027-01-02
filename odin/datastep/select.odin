package datastep

import "core:slice"

@(private)
MAX_SPECS :: 16
@(private)
MAX_RANKS :: 256

@(private)
Condition :: struct {
	path:    Pointer,
	values:  []string, // sorted
	exclude: bool,
}

@(private)
Order :: struct {
	path:         Pointer,
	fallback:     string,
	has_fallback: bool,
	ranks:        []Rank, // sorted by name; nil when unranked
	ranked:       bool,
}

@(private)
Rank :: struct {
	name: string,
	at:   int,
}

@(private)
Sort_Key :: struct {
	rank: int,
	text: string,
}

@(private)
Row :: struct {
	index: int,
	keys:  []Sort_Key,
}

@(private)
rank_less :: proc(a, b: Rank) -> bool {
	return a.name < b.name
}

// Equal keys keep the input order.
@(private)
row_less :: proc(a, b: Row) -> bool {
	for key, i in a.keys {
		other := b.keys[i]
		if key.rank != other.rank {return key.rank < other.rank}
		if key.text != other.text {return key.text < other.text}
	}
	return a.index < b.index
}

@(private)
string_list :: proc(w: ^Work, v: ^Value, limit: int) -> ([]string, Reason) {
	if v.kind != .Array || len(v.items) > limit {return nil, .Config}
	out, err := make([]string, len(v.items), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for item, i in v.items {
		if item.kind != .String {return nil, .Config}
		if r := tick_bytes(w, len(item.text)); r != .None {return nil, r}
		out[i] = item.text
	}
	return out, .None
}

@(private)
compile_condition :: proc(w: ^Work, v: ^Value) -> (c: Condition, r: Reason) {
	if v.kind != .Object || len(v.members) != 2 {return {}, .Config}
	path, ok := member(v, "path")
	if !ok {return {}, .Config}
	c.path = pointer_value(w, path) or_return
	if equals, has := member(v, "equals"); has {
		if equals.kind != .String {return {}, .Config}
		values, err := make([]string, 1, w.a)
		if err != nil {return {}, .Out_Of_Memory}
		values[0] = equals.text
		c.values = values
		return c, .None
	}
	list, has := member(v, "in")
	if !has {
		list, has = member(v, "notIn")
		c.exclude = true
	}
	if !has {return {}, .Config}
	c.values = string_list(w, list, MAX_ROWS) or_return
	if r = tick(w, sort_cost(len(c.values))); r != .None {return {}, r}
	sort_strings(c.values)
	return c, .None
}

@(private)
compile_order :: proc(w: ^Work, v: ^Value) -> (o: Order, r: Reason) {
	if v.kind != .Object {return {}, .Config}
	for m in v.members {
		if m.key != "path" && m.key != "default" && m.key != "rank" {return {}, .Config}
	}
	path, ok := member(v, "path")
	if !ok {return {}, .Config}
	o.path = pointer_value(w, path) or_return
	if fallback, has := member(v, "default"); has {
		if fallback.kind != .String {return {}, .Config}
		o.fallback, o.has_fallback = fallback.text, true
	}
	list, has := member(v, "rank")
	if !has {return o, .None}
	names := string_list(w, list, MAX_RANKS) or_return
	ranks, err := make([]Rank, len(names), w.a)
	if err != nil {return {}, .Out_Of_Memory}
	for name, i in names {ranks[i] = {name, i}}
	slice.sort_by(ranks, rank_less)
	for i in 1 ..< len(ranks) {
		if ranks[i].name == ranks[i-1].name {return {}, .Config}
	}
	o.ranks, o.ranked = ranks, true
	return o, .None
}

// An unknown value sorts after every ranked one.
@(private)
rank_of :: proc "contextless" (ranks: []Rank, name: string) -> int {
	low, high := 0, len(ranks)
	for low < high {
		mid := low + (high-low)/2
		switch {
		case ranks[mid].name == name: return ranks[mid].at
		case ranks[mid].name < name: low = mid+1
		case: high = mid
		}
	}
	return len(ranks)
}

@(private)
Query :: struct {
	conditions: []Condition,
	orders:     []Order,
	limit:      int,
}

@(private)
spec_list :: proc(config: ^Value, name: string) -> ([]^Value, Reason) {
	v, ok := member(config, name)
	if !ok {return nil, .None}
	if v.kind != .Array || len(v.items) > MAX_SPECS {return nil, .Config}
	return v.items, .None
}

// The configuration apart from the items, which are data.
@(private)
compile_query :: proc(w: ^Work, config: ^Value) -> (q: Query, r: Reason) {
	q.limit = MAX_ROWS
	if v, ok := member(config, "limit"); ok {
		n, good := value_int(v)
		if !good || n < 0 || n > MAX_ROWS {return {}, .Config}
		q.limit = int(n)
	}
	where_all := spec_list(config, "whereAll") or_return
	sort_by := spec_list(config, "sortBy") or_return
	conditions, err1 := make([]Condition, len(where_all), w.a)
	orders, err2 := make([]Order, len(sort_by), w.a)
	if err1 != nil || err2 != nil {return {}, .Out_Of_Memory}
	for v, i in where_all {conditions[i] = compile_condition(w, v) or_return}
	for v, i in sort_by {orders[i] = compile_order(w, v) or_return}
	q.conditions, q.orders = conditions, orders
	return q, .None
}

// Evaluates one row. Every row, also an excluded one, must have usable values.
@(private)
select_row :: proc(w: ^Work, q: Query, item: ^Value, keys: []Sort_Key) -> (accepted: bool, r: Reason) {
	accepted = true
	for c in q.conditions {
		v, found := lookup(w, item, c.path, false) or_return
		if !found {return false, .Missing}
		if v.kind != .String {return false, .Shape}
		tick_bytes(w, len(v.text)) or_return
		if contains_sorted(c.values, v.text) == c.exclude {accepted = false}
	}
	for o, i in q.orders {
		v, found := lookup(w, item, o.path, false) or_return
		text: string
		switch {
		case found && v.kind == .String: text = v.text
		case found: return false, .Shape
		case o.has_fallback: text = o.fallback
		case: return false, .Missing
		}
		tick_bytes(w, len(text)) or_return
		if o.ranked {
			keys[i] = {rank = rank_of(o.ranks, text)}
		} else {
			keys[i] = {text = text}
		}
	}
	return accepted, .None
}

// noko/array-select.
@(private)
op_select :: proc(w: ^Work, config: ^Value) -> (result: ^Value, r: Reason) {
	items, ok := member(config, "items")
	if !ok {return nil, .Config}
	if items.kind != .Array || len(items.items) > MAX_ROWS {return nil, .Shape}
	if config.size > w.limits.value_bytes {return nil, .Limit}
	q := compile_query(w, config) or_return
	count := len(items.items)
	rows, err1 := make([]Row, count, w.a)
	keys, err2 := make([]Sort_Key, count*len(q.orders), w.a)
	if err1 != nil || err2 != nil {return nil, .Out_Of_Memory}
	matched := 0
	for item, i in items.items {
		tick(w) or_return
		row_keys := keys[i*len(q.orders):][:len(q.orders)]
		accepted := select_row(w, q, item, row_keys) or_return
		if accepted {
			rows[matched] = {i, row_keys}
			matched += 1
		}
	}
	tick(w, sort_cost(matched)) or_return
	if len(q.orders) != 0 {slice.sort_by(rows[:matched], row_less)}
	chosen, err := make([]^Value, min(matched, q.limit), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for &slot, i in chosen {slot = items.items[rows[i].index]}
	list := mk_array(w, chosen) or_return
	input_count := mk_int(w, count) or_return
	matched_count := mk_int(w, matched) or_return
	return object_of(w, {{"inputCount", input_count}, {"items", list}, {"matchedCount", matched_count}})
}
