package datastep

// Greedy split of encoded item sizes into batches. A batch closes when it holds
// size items, or when the next item would push "[a,b]" over limit bytes. ends[k]
// is the index after the last item of batch k. ok is false when one item cannot
// fit alone or ends is too short. The Lean theorem in proofs/Batch.lean states
// this rule.
batch_plan :: proc(sizes: []int, size, limit: int, ends: []int) -> (n: int, ok: bool) {
	if size < 1 || limit < 2 {return 0, false}
	bytes := 2
	count := 0
	for item, i in sizes {
		if item < 0 || item > limit-2 {return 0, false}
		if count == size || count > 0 && item > limit-bytes-1 {
			if n >= len(ends) {return 0, false}
			ends[n] = i
			n += 1
			bytes, count = 2, 0
		}
		bytes += item + (1 if count > 0 else 0)
		count += 1
	}
	if count > 0 {
		if n >= len(ends) {return 0, false}
		ends[n] = len(sizes)
		n += 1
	}
	return n, true
}

@(private)
Batch_Options :: struct {
	size, min_items, max_items, limit: int,
	key:                               string, // empty when uniqueBy is absent
	bind:                              bool,
}

@(private)
MAX_KEY_BYTES :: 256

// An optional integer member within [low, high].
@(private)
ranged :: proc(config: ^Value, name: string, fallback, low, high: int) -> (int, Reason) {
	v, ok := member(config, name)
	if !ok {return fallback, .None}
	n, good := plain_uint(v)
	if !good || n < low || n > high {return 0, .Config}
	return n, .None
}

@(private)
identity_key :: proc(v: ^Value) -> (string, Reason) {
	if v.kind != .String || len(v.text) == 0 || len(v.text) > MAX_KEY_BYTES {return "", .Config}
	return v.text, .None
}

@(private)
flag :: proc(config: ^Value, name: string) -> (bool, Reason) {
	v, ok := member(config, name)
	if !ok {return false, .None}
	if v.kind != .True && v.kind != .False {return false, .Config}
	return v.kind == .True, .None
}

@(private)
batch_options :: proc(config: ^Value) -> (o: Batch_Options, r: Reason) {
	o.size = ranged(config, "size", 1, 1, MAX_ROWS) or_return
	o.min_items = ranged(config, "minItems", 0, 0, MAX_ROWS) or_return
	o.max_items = ranged(config, "maxItems", MAX_ROWS, 0, MAX_ROWS) or_return
	o.limit = ranged(config, "maxBatchBytes", MAX_VALUE_BYTES, 2, MAX_VALUE_BYTES) or_return
	if v, ok := member(config, "uniqueBy"); ok {o.key = identity_key(v) or_return}
	o.bind = flag(config, "bindItems") or_return
	return o, .None
}

// The nonempty string identity of one item under key, matched by bytes.
@(private)
item_identity :: proc(item: ^Value, key: string) -> (string, bool) {
	v, ok := member(item, key)
	if !ok || v.kind != .String || len(v.text) == 0 {return "", false}
	return v.text, true
}

@(private)
string_less :: proc(a, b: string) -> bool {
	return a < b
}

// noko/array-batch.
@(private)
op_batch :: proc(w: ^Work, config: ^Value) -> (^Value, Reason) {
	items, ok := member(config, "items")
	if !ok {return nil, .Config}
	if items.kind != .Array {return nil, .Shape}
	o, r := batch_options(config)
	if r != .None {return nil, r}
	count := len(items.items)
	if o.min_items > o.max_items {return nil, .Config}
	if count < o.min_items || count > o.max_items {return nil, .Limit}
	if o.bind && o.key == "" {return nil, .Config}
	if o.key != "" {
		if r = unique_identities(w, items.items, o.key); r != .None {return nil, r}
	}
	sizes, err1 := make([]int, count, w.a)
	ends, err2 := make([]int, count, w.a)
	if err1 != nil || err2 != nil {return nil, .Out_Of_Memory}
	for item, i in items.items {
		if r = tick(w); r != .None {return nil, r}
		if item.height > MAX_VALUE_DEPTH {return nil, .Limit}
		sizes[i] = item.size
	}
	n, fits := batch_plan(sizes, o.size, o.limit, ends)
	if !fits {return nil, .Limit}
	batches, err := make([]^Value, n, w.a)
	if err != nil {return nil, .Out_Of_Memory}
	start := 0
	for k in 0 ..< n {
		part, perr := make([]^Value, ends[k]-start, w.a)
		if perr != nil {return nil, .Out_Of_Memory}
		copy(part, items.items[start:ends[k]])
		start = ends[k]
		batches[k], r = mk_array(w, part)
		if r != .None {return nil, r}
	}
	return batch_result(w, config, o, batches, count)
}

@(private)
unique_identities :: proc(w: ^Work, items: []^Value, key: string) -> Reason {
	ids, err := make([]string, len(items), w.a)
	if err != nil {return .Out_Of_Memory}
	for item, i in items {
		id, ok := item_identity(item, key)
		if !ok {return .Identity}
		if r := tick_bytes(w, len(id)); r != .None {return r}
		ids[i] = id
	}
	if r := tick(w, sort_cost(len(ids))); r != .None {return r}
	sort_strings(ids)
	for i in 1 ..< len(ids) {
		if ids[i] == ids[i-1] {return .Identity}
	}
	return .None
}

@(private)
batch_result :: proc(w: ^Work, config: ^Value, o: Batch_Options, batches: []^Value, count: int) -> (result: ^Value, r: Reason) {
	list := mk_array(w, batches) or_return
	item_count := mk_int(w, count) or_return
	batch_count := mk_int(w, len(batches)) or_return
	// Keys in byte order: batchCount, context, itemCount, items, receipt.
	members: [4]Member
	n := 0
	members[n] = {"batchCount", batch_count}
	n += 1
	ctx, has_context := member(config, "context")
	if has_context && !o.bind {
		if ctx.height > MAX_VALUE_DEPTH {return nil, .Limit}
		members[n] = {"context", ctx}
		n += 1
	}
	members[n] = {"itemCount", item_count}
	n += 1
	members[n] = {"items", list}
	n += 1
	sealed: [5]Member
	copy(sealed[:], members[:n])
	if o.bind {
		receipt := seal(w, batches, o.key, ctx if has_context else nil) or_return
		sealed[n] = {"receipt", receipt}
		n += 1
	}
	return object_of(w, sealed[:n])
}
