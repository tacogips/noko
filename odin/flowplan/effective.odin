package flowplan

import "core:crypto/sha2"
import "core:mem"
import "../agentaccess"
import lv "../launchvalues"

// Route settings describe the single configured, explicit grant available to
// this compilation. An empty field supplies no authority for that setting.
Effective_Input :: struct {
	options: lv.Options,
	host_steps, host_width: u32,
	sandbox_ceiling: agentaccess.Level,
	backend, model, effort: string,
	executable_digest: [32]u8,
}

compile_effective :: proc(source: []u8, input: ^Effective_Input, a: mem.Allocator) -> (Plan, Diagnostic) {
	if input == nil || input.host_steps == 0 || input.host_width == 0 {
		return nil, effective_error(.Invalid_Value)
	}
	opt := input.options
	if opt.concurrency > min(input.host_width, 256) || opt.deadline_ms == 0 {
		return nil, effective_error(.Invalid_Value)
	}
	for value in ([?]lv.Value{opt.variables, opt.patches}) {
		if lv.kind(value) == .Absent {continue}
		if lv.kind(value) != .Object {return nil, effective_error(.Wrong_Type)}
		if err := lv.validate(value); err != .None {return nil, effective_error(.Invalid_Value)}
	}
	return compile_in_mode(source, nil, a, .Legacy, input)
}

@(private)
effective_error :: proc(code: Code) -> Diagnostic {
	return {code = code, phase = .Resolution, at = {root = .Bindings}}
}

@(private)
default_value :: proc(p: ^Preparation, index: u32) -> lv.Value {
	token := p.param_defaults[index]
	if token == 0 {return {}}
	return {p.schema.source, p.schema.pool, p.schema.tape, token}
}

@(private)
resolve_effective_bindings :: proc(p: ^Preparation, count: u32, used: ^u32, variables: lv.Value) -> Binding_Error {
	cursor: u32
	for {
		key, _, ok := lv.next(variables, &cursor)
		if !ok {break}
		known := false
		for row in p.rows[:count] {
			if material(p.pool, row.name) == key {known = true; break}
		}
		if !known {return {code = .Unknown_Binding}}
	}
	binding_start := used^
	for row, i in p.rows[:count] {
		name := material(p.pool, row.name)
		for prior, j in p.rows[:i] {
			if name == material(p.pool, prior.name) {
				return {code = .Duplicate_Id, index = i, related = j}
			}
		}
		value := lv.member(variables, name)
		p.param_supplied[i] = lv.kind(value) != .Absent
		fallback := default_value(p, u32(i))
		if p.param_json[i] && lv.kind(fallback) != .Absent && lv.validate(fallback) != .None {
			return {code = .Invalid_Text, index = i, value = true}
		}
		if !p.param_supplied[i] {value = fallback}
		if lv.kind(value) == .Absent {return {code = .Missing_Binding, index = i}}
		if p.param_json[i] {
			buffer: [4096]u8
			defer mem.zero_slice(buffer[:])
			writer := lv.Writer{buffer = buffer[:]}
			if !lv.write_value(&writer, value) {return {code = .Limit, index = i, value = true}}
			span, ok := reserve_span(u32(len(p.pool)), used, u32(writer.used))
			if !ok {return {code = .Limit, index = i, value = true}}
			copy(p.pool[span.offset:][:span.size], buffer[:writer.used])
			p.values[i] = span
		} else {
			text := lv.text(value)
			if lv.kind(value) != .Text || !valid_text(text) {return {code = .Invalid_Text, index = i, value = true}}
			if !p.param_supplied[i] {
				p.values[i] = row.fallback
				continue
			}
			span, ok := reserve_span(u32(len(p.pool)), used, u32(len(text)))
			if !ok {return {code = .Limit, index = i, value = true}}
			copy(p.pool[span.offset:][:span.size], text)
			p.values[i] = span
		}
		if used^ - binding_start > lv.MAX_BYTES {return {code = .Limit, index = i, value = true}}
	}
	return {}
}

@(private)
apply_patches :: proc(p: ^Preparation, b: ^Backing, in_: ^Effective_Input) -> Diagnostic {
	cursor: u32
	for {
		id, patch, more := lv.next(in_.options.patches, &cursor)
		if !more {return {}}
		index, known := resolve_record(&p.merged.nodes, id)
		if !known {return effective_error(.Missing_Node)}
		if lv.kind(patch) != .Object {return effective_error(.Wrong_Type)}
		inner: u32
		for {
			field, value, present := lv.next(patch, &inner)
			if !present {break}
			if b.graph.nodes[index].kind != .Agent {return effective_error(.Denied)}
			if lv.kind(value) != .Text {return effective_error(.Wrong_Type)}
			setting := lv.text(value)
			expected: string
			switch field {
			case "agentSandbox":
				level, ok := agentaccess.parse(setting)
				access := &b.access[index]
				ceiling := .Read_Only if access.source == .Default else access.level
				if !ok {return effective_error(.Invalid_Value)}
				if level > ceiling || level > in_.sandbox_ceiling {return effective_error(.Denied)}
				access^ = {level, .Stated}
				continue
			case "executionBackend": expected = in_.backend
			case "model": expected = in_.model
			case "effort": expected = in_.effort
			case: return effective_error(.Unsupported)
			}
			if expected == "" || setting != expected {return effective_error(.Denied)}
		}
	}
}

@(private)
lower_effective :: proc(p: ^Preparation, b: ^Backing, in_: ^Effective_Input) -> Diagnostic {
	options := in_.options
	g := &b.graph
	if options.entry != "" {
		entry, ok := resolve_record(&p.merged.steps, options.entry)
		if !ok {return effective_error(.Missing_Entry)}
		start := g.steps[entry]
		kind := g.nodes[start.node].kind
		if start.role != .Ordinary || (kind != .Literal && kind != .Fail) {
			return effective_error(.Invalid_Entry)
		}
		g.entry = Step_Index(entry)
	}
	if d := apply_patches(p, b, in_); d.code != .None {return d}
	limit, ok := lv.step_limit(g.n_steps, g.max_issues if g.max_issues != 0 else 256, in_.host_steps,
		options.max_steps, options.loop_iterations, options.disable_guard == Maybe(bool)(true))
	if !ok {return effective_error(.Invalid_Value)}
	b.effective_limit = limit
	b.effective_width = options.concurrency if options.concurrency != 0 else in_.host_width

	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	lv.hash_text(&ctx, "noko-effective-instance-1")
	lv.hash_bytes(&ctx, b.revision[:])
	lv.hash_bytes(&ctx, p.instance[:])
	lv.hash_text(&ctx, options.entry)
	lv.hash_text(&ctx, p.merged.steps.rows[g.entry].decl.id)
	lv.hash_number(&ctx, u64(g.entry))
	lv.hash_number(&ctx, u64(lv.kind(options.variables)))
	lv.hash_number(&ctx, u64(b.n_params))
	for row, i in p.rows[:b.n_params] {
		name := material(p.pool, row.name)
		lv.hash_text(&ctx, name)
		lv.hash_number(&ctx, u64(p.param_json[i]))
		lv.hash_number(&ctx, u64(p.param_supplied[i]))
		value := lv.member(options.variables, name) if p.param_supplied[i] else default_value(p, u32(i))
		lv.hash_value(&ctx, value)
	}
	lv.hash_value(&ctx, options.patches)
	lv.hash_text(&ctx, in_.backend)
	lv.hash_text(&ctx, in_.model)
	lv.hash_text(&ctx, in_.effort)
	lv.hash_number(&ctx, u64(in_.sandbox_ceiling))
	lv.hash_bytes(&ctx, in_.executable_digest[:])
	lv.hash_number(&ctx, u64(g.n_nodes))
	for access in b.access[:g.n_nodes] {
		lv.hash_number(&ctx, u64(access.level))
		lv.hash_number(&ctx, u64(access.source))
	}
	lv.hash_number(&ctx, u64(in_.host_steps))
	lv.hash_number(&ctx, u64(in_.host_width))
	lv.hash_number(&ctx, u64(options.concurrency))
	lv.hash_number(&ctx, u64(b.effective_width))
	lv.hash_number(&ctx, u64(options.loop_iterations))
	guard, has_guard := options.disable_guard.?
	lv.hash_number(&ctx, u64(has_guard))
	lv.hash_number(&ctx, u64(guard))
	lv.hash_number(&ctx, u64(options.max_steps))
	lv.hash_number(&ctx, u64(limit))
	lv.hash_number(&ctx, options.step_timeout_ms)
	lv.hash_number(&ctx, options.deadline_ms)
	sha2.final(&ctx, b.instance[:])
	return {}
}
