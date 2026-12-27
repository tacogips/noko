package flowcore

import "../flowgraph"

Mixed_Targets :: struct {
	present: bool,
	worker: u32,
	callee_digest: [32]u8,
}

Mixed_Target :: struct {
	step: u32,
	kind: Node_Kind,
	output: enum u8 {None, Batch_Selection},
	retry_failed: bool,
}

// The only index-to-worker mapping for mixed waves. Runtime input never
// controls the target or the entitlement to retry.
mixed_target :: proc(p: ^Plan, source, item: u32) -> (Mixed_Target, bool) {
	if p == nil || int(source) >= p.n_steps || source >= len(p.steps) || item >= 2 {return {}, false}
	row := &p.steps[source]
	if !row.mixed.present || !row.dynamic_source || !row.dependencies || row.retry_failed ||
	   row.role != .Ordinary || row.succ != .Fanout || row.conc != 2 || row.failure_policy != .Collect_All ||
	   row.a == row.mixed.worker || row.a == row.b || row.mixed.worker == row.b ||
	   int(row.b) >= p.n_steps || row.b >= len(p.steps) {return {}, false}
	join := &p.steps[row.b]
	if join.role != .Join || join.owner != source || join.succ != .Finish {return {}, false}
	for step, i in ([2]u32{row.a, row.mixed.worker}) {
		if int(step) >= p.n_steps || step >= len(p.steps) {return {}, false}
		worker := &p.steps[step]
		if worker.role != .Worker || worker.owner != source || worker.follow != row.b ||
		   worker.succ != .Finish || !worker.dynamic_worker ||
		   int(worker.node) >= p.n_nodes || worker.node >= len(p.nodes) {return {}, false}
		node := &p.nodes[worker.node]
		if i == 0 && (node.kind != .Command || !node.repeatable) ||
		   i == 1 && node.kind != .Workflow {return {}, false}
	}
	return {
		step = row.a if item == 0 else row.mixed.worker,
		kind = .Command if item == 0 else .Workflow,
		output = .Batch_Selection,
		retry_failed = item == 0,
	}, true
}

// Called with a checked raw item span from items_find.
mixed_singleton :: proc "contextless" (raw: []u8) -> bool {
	at := value_space(raw, 0)
	if at >= len(raw) || raw[at] != '[' {return false}
	at = value_space(raw, at+1)
	if at >= len(raw) || raw[at] != '{' {return false}
	at = value_space(raw, value_end(raw, at))
	return at < len(raw) && raw[at] == ']' && value_space(raw, at+1) == len(raw)
}

// A successful result is one closed JSON object. Escaped strings are compared
// after decoding. The expected ID comes from the actual indexed Batch output.
mixed_selection_valid :: proc(data: []u8, id: string) -> bool {
	if len(data) > MAX_TEXT_BYTES || flowgraph.scan_json(data) != .None {return false}
	at := value_space(data, 0)
	if at >= len(data) || data[at] != '{' {return false}
	at = value_space(data, at+1)
	if at >= len(data) || data[at] != '"' {return false}
	end := string_end(data, at)
	key: [3]u8
	if n, ok := decode_name(data[at:end],key[:]); !ok || n != len(key) || string(key[:]) != "ids" {return false}
	at = value_space(data, value_space(data, end)+1)
	if at >= len(data) || data[at] != '[' {return false}
	at = value_space(data, at+1)
	if at < len(data) && data[at] == '"' {
		end = string_end(data, at)
		value: [MAX_BRANCH_ID]u8
		if n, ok := decode_name(data[at:end],value[:]); !ok || string(value[:n]) != id {return false}
		at = value_space(data, end)
	}
	if at >= len(data) || data[at] != ']' {return false}
	at = value_space(data, at+1)
	return at < len(data) && data[at] == '}' && value_space(data,at+1) == len(data)
}
