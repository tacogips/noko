package callinputs

import "core:crypto/sha2"
import "core:mem"

MAX_SCENARIO_BYTES :: 1 << 20

Scenario_Error :: enum u8 {None, Invalid, Limit, Out_Of_Memory}
Response_Kind :: enum u8 {Absent, Output, Error}
Response :: struct {
	kind: Response_Kind,
	delay_ms: u32,
	output: []u8, // borrows Scenario until release
}

@(private)
Response_Record :: struct {
	kind: Response_Kind,
	delay_ms, start, end: u32,
}

Scenario :: struct {
	allocator: mem.Allocator,
	pool, output: []u8,
	nodes: []Node,
	responses: [MAX_NODES]Response_Record,
	cursor: [MAX_NODES]u32,
	first_node: u32,
	digest: [32]u8,
}

release_scenario :: proc(owner: ^^Scenario) {
	if owner == nil || owner^ == nil {return}
	s := owner^
	owner^ = nil
	a := s.allocator
	if s.output != nil {
		mem.zero_explicit(raw_data(s.output),len(s.output))
		delete(s.output,a)
	}
	if s.pool != nil {
		mem.zero_explicit(raw_data(s.pool),len(s.pool))
		delete(s.pool,a)
	}
	if s.nodes != nil {
		mem.zero_slice(s.nodes)
		delete(s.nodes,a)
	}
	mem.zero_explicit(s,size_of(Scenario))
	free(s,a)
}

@(private)
bounded_uint :: proc(node: Node, limit: u64) -> (u64,bool) {
	if node.kind != .Number || len(node.text) == 0 {return 0,false}
	n: u64
	for c in transmute([]u8)node.text {
		if c < '0' || c > '9' {return 0,false}
		digit := u64(c-'0')
		if digit > limit || n > (limit-digit)/10 {return 0,false}
		n = n*10 + digit
	}
	return n,true
}

@(private)
valid_usage :: proc(nodes: []Node, usage: u32) -> bool {
	if nodes[usage].kind != .Object {return false}
	for at := nodes[usage].first; at != 0; at = nodes[at].next {
		switch nodes[at].key {
		case "inputTokens", "outputTokens", "totalTokens", "cacheReadInputTokens",
		     "cacheCreationInputTokens", "reasoningTokens", "contextWindow":
			// JSON counters have the exact binary64 bound from read_number.
			if _, ok := bounded_uint(nodes[at],9_007_199_254_740_991); !ok {return false}
		case:
			return false
		}
	}
	return true
}

@(private)
decode_response :: proc(s: ^Scenario, at: u32, writer: ^Writer, result_limit: int, shorthand: bool) -> bool {
	if s.nodes[at].kind != .Object {return false}
	output, delay, error_text, usage, provider, model, condition, payload: u32
	for k := s.nodes[at].first; k != 0; k = s.nodes[k].next {
		switch s.nodes[k].key {
		case "output": output = k
		case "delayMs": delay = k
		case "error": error_text = k
		case "usage": usage = k
		case "provider": provider = k
		case "model": model = k
		case "when": condition = k
		case "payload": payload = k
		case: return false
		}
	}
	if usage != 0 && !valid_usage(s.nodes,usage) {return false}
	r := Response_Record{kind=.Output,start=u32(writer.used)}
	if shorthand {
		if output != 0 || delay != 0 || error_text != 0 || provider == 0 || model == 0 || condition == 0 || payload == 0 {
			return false
		}
		for field in ([?]u32{provider,model,condition}) {
			if s.nodes[field].kind != .String || len(s.nodes[field].text) == 0 {return false}
		}
		if !write(writer,`{"payload":`) || !write_value(writer,s.nodes,payload) ||
		   !write(writer,`,"when":`) || !write_value(writer,s.nodes,condition) || !write(writer,`}`) {return false}
	} else {
		if provider != 0 || model != 0 || condition != 0 || payload != 0 {return false}
		if error_text != 0 {
			if output != 0 || usage != 0 || delay != 0 || s.nodes[error_text].kind != .String ||
			   len(s.nodes[error_text].text) == 0 || len(s.nodes[error_text].text) > result_limit {return false}
			s.responses[at] = {kind=.Error}
			return true
		}
		if output == 0 || s.nodes[output].kind != .Object {return false}
		if delay != 0 {
			ms, ok := bounded_uint(s.nodes[delay],600_000)
			if !ok || usage != 0 {return false}
			r.delay_ms = u32(ms)
		}
		if !write_value(writer,s.nodes,output) {return false}
	}
	if writer.used-int(r.start) > result_limit {return false}
	r.end = u32(writer.used)
	s.responses[at] = r
	return true
}

// Complete validation precedes any selection. All storage is allocated once
// and owned by the returned scenario. next_response only updates cursors.
parse_scenario :: proc(source: []u8, result_limit: int, a: mem.Allocator) -> (^Scenario,Scenario_Error) {
	if len(source) == 0 || len(source) > MAX_SCENARIO_BYTES || result_limit <= 0 {return nil,.Limit}
	s, err := new(Scenario,a)
	if err != nil {return nil,.Out_Of_Memory}
	s.allocator = a
	ok := false
	defer if !ok {release_scenario(&s)}
	s.pool, err = make([]u8,len(source),a)
	if err != nil {return nil,.Out_Of_Memory}
	s.nodes, err = make([]Node,MAX_NODES,a)
	if err != nil {return nil,.Out_Of_Memory}
	s.output, err = make([]u8,len(source),a)
	if err != nil {return nil,.Out_Of_Memory}
	reader := Reader{nodes=s.nodes,pool=s.pool,count=1}
	root, parsed := read_document(&reader,source)
	if !parsed || s.nodes[root].kind != .Object {return nil,.Invalid}
	mode, nodes: u32
	for at := s.nodes[root].first; at != 0; at = s.nodes[at].next {
		switch s.nodes[at].key {
		case "mode": mode = at
		case "nodes": nodes = at
		case "turns":
			if s.nodes[at].kind != .Object {return nil,.Invalid}
		case: return nil,.Invalid
		}
	}
	if mode == 0 || s.nodes[mode].kind != .String || s.nodes[mode].text != "strict" ||
	   nodes == 0 || s.nodes[nodes].kind != .Object || s.nodes[nodes].first == 0 {return nil,.Invalid}
	s.first_node = s.nodes[nodes].first
	writer := Writer{out=s.output}
	for at := s.first_node; at != 0; at = s.nodes[at].next {
		node := s.nodes[at]
		if len(node.key) == 0 || len(node.key) > 128 {return nil,.Invalid}
		#partial switch node.kind {
		case .Array:
			if node.first == 0 {return nil,.Invalid}
			for r := node.first; r != 0; r = s.nodes[r].next {
				if !decode_response(s,r,&writer,result_limit,false) {return nil,.Invalid}
			}
			s.cursor[at] = node.first
		case .Object:
			if !decode_response(s,at,&writer,result_limit,true) {return nil,.Invalid}
			s.cursor[at] = at
		case: return nil,.Invalid
		}
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h,source)
	sha2.final(&h,s.digest[:])
	ok = true
	return s,.None
}

scenario_digest :: proc(s: ^Scenario) -> [32]u8 {return s.digest}

@(private)
queue_index :: proc(s: ^Scenario, node: string) -> u32 {
	if s == nil {return 0}
	for at := s.first_node; at != 0; at = s.nodes[at].next {
		if s.nodes[at].key == node {return at}
	}
	return 0
}

scenario_covers :: proc(s: ^Scenario, node: string) -> bool {
	return queue_index(s,node) != 0
}

next_response :: proc(s: ^Scenario, node: string) -> Response {
	queue := queue_index(s,node)
	if queue == 0 {return {}}
	at := s.cursor[queue]
	if at == 0 {return {}}
	s.cursor[queue] = s.nodes[at].next if s.nodes[queue].kind == .Array else 0
	r := s.responses[at]
	return {r.kind,r.delay_ms,s.output[r.start:r.end]}
}
