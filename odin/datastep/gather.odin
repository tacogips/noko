package datastep

// The rules of the Rust receipt.rs: seal binds each batch to its digest, gather
// checks a runner-built join against that receipt.

@(private)
MAX_GROUP_BYTES :: 1024

// {"batchDigests":[..],"context":ctx|null,"identityKey":key,"version":1}
@(private)
seal :: proc(w: ^Work, batches: []^Value, key: string, ctx: ^Value) -> (result: ^Value, r: Reason) {
	digests, err := make([]^Value, len(batches), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for batch, i in batches {
		hex := canonical_digest(w, batch) or_return
		digests[i] = mk_string(w, hex) or_return
	}
	list := mk_array(w, digests) or_return
	held := ctx
	if held == nil {held = mk_null(w) or_return}
	identity := mk_string(w, key) or_return
	version := mk_number(w, "1") or_return
	return object_of(w, {{"batchDigests", list}, {"context", held}, {"identityKey", identity}, {"version", version}})
}

@(private)
Gather_Options :: struct {
	group:     string,
	selection: Pointer,
	selected:  bool,
	partial:   bool,
}

@(private)
group_id :: proc(v: ^Value) -> (string, Reason) {
	if v.kind != .String || len(v.text) == 0 || len(v.text) > MAX_GROUP_BYTES {return "", .Config}
	return v.text, .None
}

@(private)
selection_pointer :: proc(w: ^Work, v: ^Value) -> (Pointer, Reason) {
	if v.kind != .String || len(v.text) > MAX_GROUP_BYTES || len(v.text) == 0 || v.text[0] != '/' {
		return {}, .Pointer
	}
	return pointer_compile(w, v.text)
}

@(private)
gather_options :: proc(w: ^Work, config: ^Value) -> (o: Gather_Options, r: Reason) {
	group, ok := member(config, "groupId")
	if !ok {return {}, .Config}
	o.group = group_id(group) or_return
	if v, has := member(config, "selectedIdsFrom"); has {
		o.selection = selection_pointer(w, v) or_return
		o.selected = true
	}
	o.partial = flag(config, "allowPartial") or_return
	return o, .None
}

@(private)
Receipt :: struct {
	key:     string,
	ctx:     ^Value,
	digests: []^Value,
}

@(private)
read_receipt :: proc(v: ^Value) -> (Receipt, bool) {
	if v.kind != .Object || len(v.members) != 4 {return {}, false}
	version, a := member(v, "version")
	key, b := member(v, "identityKey")
	ctx, c := member(v, "context")
	digests, d := member(v, "batchDigests")
	if !a || !b || !c || !d {return {}, false}
	if version.kind != .Number || version.text != "1" {return {}, false}
	if key.kind != .String || len(key.text) == 0 || len(key.text) > MAX_KEY_BYTES {return {}, false}
	if digests.kind != .Array {return {}, false}
	return {key.text, ctx, digests.items}, true
}

@(private)
Branch :: struct {
	value:  ^Value,
	failed: bool,
}

// Orders the branches by their index and checks their states.
@(private)
read_branches :: proc(w: ^Work, join: ^Value, receipt: Receipt, partial: bool) -> (out: []Branch, failures: int, r: Reason) {
	complete, has_complete := member(join, "allBranchesCompleted")
	branches, has_branches := member(join, "branches")
	if !has_complete || complete.kind != .True && complete.kind != .False {return nil, 0, .Join}
	if !partial && complete.kind != .True {return nil, 0, .Join}
	if !has_branches || branches.kind != .Array || len(branches.items) > MAX_ROWS ||
	   len(receipt.digests) != len(branches.items) {
		return nil, 0, .Join
	}
	ordered, err := make([]Branch, len(branches.items), w.a)
	if err != nil {return nil, 0, .Out_Of_Memory}
	for branch in branches.items {
		tick(w) or_return
		status, has_status := member(branch, "status")
		index, has_index := member(branch, "index")
		if !has_status || !has_index || status.kind != .String {return nil, 0, .Join}
		failed := status.text == "failed"
		if status.text != "completed" && (!failed || !partial) {return nil, 0, .Join}
		at, good := plain_uint(index)
		if !good || at >= len(ordered) || ordered[at].value != nil {return nil, 0, .Join}
		ordered[at] = {branch, failed}
		if failed {failures += 1}
	}
	if (complete.kind == .True) != (failures == 0) {return nil, 0, .Join}
	return ordered, failures, .None
}

// The identities of one batch, sorted, after its digest was confirmed.
@(private)
batch_identities :: proc(w: ^Work, items: ^Value, key: string, digest: ^Value) -> (ids: []string, r: Reason) {
	if items.kind != .Array || len(items.items) == 0 || len(items.items) > MAX_ROWS {return nil, .Join}
	actual := canonical_digest(w, items) or_return
	if digest.kind != .String || digest.text != actual {return nil, .Receipt}
	list, err := make([]string, len(items.items), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for item, i in items.items {
		id, ok := item_identity(item, key)
		if !ok {return nil, .Identity}
		tick_bytes(w, len(id)) or_return
		list[i] = id
	}
	tick(w, sort_cost(len(list))) or_return
	sort_strings(list)
	for i in 1 ..< len(list) {
		if list[i] == list[i-1] {return nil, .Identity}
	}
	return list, .None
}

// The ids a worker output selects, sorted. Each one must belong to its batch.
@(private)
chosen_identities :: proc(w: ^Work, branch: ^Value, o: Gather_Options, batch: []string) -> (ids: []string, r: Reason) {
	output, has := member(branch, "output")
	if !has {return nil, .Join}
	values, found := lookup(w, output, o.selection, true) or_return
	if !found {return nil, .Missing}
	if values.kind != .Array || len(values.items) > MAX_ROWS {return nil, .Shape}
	list, err := make([]string, len(values.items), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for v, i in values.items {
		if v.kind != .String || !contains_sorted(batch, v.text) {return nil, .Identity}
		tick_bytes(w, len(v.text)) or_return
		list[i] = v.text
	}
	tick(w, sort_cost(len(list))) or_return
	sort_strings(list)
	return list, .None
}

// noko/array-gather over one join object.
@(private)
op_gather :: proc(w: ^Work, config, join: ^Value) -> (result: ^Value, r: Reason) {
	o := gather_options(w, config) or_return
	if join.kind != .Object {return nil, .Join}
	if join.height > MAX_VALUE_DEPTH || join.size > w.limits.join_bytes {return nil, .Limit}
	group, has_group := member(join, "groupId")
	if !has_group || group.kind != .String || group.text != o.group {return nil, .Join}
	held, has_context := member(join, "context")
	if !has_context {return nil, .Receipt}
	receipt, good := read_receipt(held)
	if !good {return nil, .Receipt}
	ordered, failures := read_branches(w, join, receipt, o.partial) or_return

	all_ids, err1 := make([dynamic]string, 0, 64, w.a)
	out, err2 := make([dynamic]^Value, 0, 64, w.a)
	failed, err3 := make([dynamic]^Value, 0, 8, w.a)
	if err1 != nil || err2 != nil || err3 != nil {return nil, .Out_Of_Memory}
	total := 0
	for branch, index in ordered {
		tick(w) or_return
		if branch.value == nil {return nil, .Join}
		items, has := member(branch.value, "item")
		if !has {return nil, .Join}
		ids := batch_identities(w, items, receipt.key, receipt.digests[index]) or_return
		for id in ids {
			if _, err := append(&all_ids, id); err != nil {return nil, .Out_Of_Memory}
		}
		total += len(items.items)
		if total > MAX_ROWS {return nil, .Limit}
		if branch.failed {
			for item in items.items {
				id, _ := member(item, receipt.key)
				if _, err := append(&failed, id); err != nil {return nil, .Out_Of_Memory}
			}
			continue
		}
		selected := ids
		if o.selected {selected = chosen_identities(w, branch.value, o, ids) or_return}
		for item in items.items {
			id, _ := item_identity(item, receipt.key)
			if !contains_sorted(selected, id) {continue}
			if _, err := append(&out, item); err != nil {return nil, .Out_Of_Memory}
		}
	}
	// No identity may appear in two batches.
	tick(w, sort_cost(len(all_ids))) or_return
	sort_strings(all_ids[:])
	for i in 1 ..< len(all_ids) {
		if all_ids[i] == all_ids[i-1] {return nil, .Identity}
	}
	items_value := mk_array(w, out[:]) or_return
	item_count := mk_int(w, total) or_return
	selected_count := mk_int(w, len(out)) or_return
	members: [6]Member
	n := 0
	members[n] = {"context", receipt.ctx}
	n += 1
	members[n] = {"itemCount", item_count}
	n += 1
	members[n] = {"items", items_value}
	n += 1
	members[n] = {"selectedCount", selected_count}
	n += 1
	if o.partial {
		failed_list := mk_array(w, failed[:]) or_return
		failure_count := mk_int(w, failures) or_return
		members[n] = {"failedItemIds", failed_list}
		n += 1
		members[n] = {"failedBatchCount", failure_count}
		n += 1
	}
	return object_of(w, members[:n])
}
