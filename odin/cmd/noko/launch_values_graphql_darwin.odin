#+build darwin
package main

import "core:mem"
import dr "../../directrun"
import fr "../../flowrun"
import lv "../../launchvalues"
import tr "../../typedrun"
import gql "../../../vendor/odin-graphql/graphql"

// Split only option positions after the fixed --once prefix. Preserve every
// base argv token verbatim for launch_serve_parse.
@(private)
execute_value_operands :: proc(
	tail: []string, launch: []string, effective: []string,
) -> (base_len, values_len: int, has_max, ok: bool) {
	if len(tail) < 10 || tail[8] != "--once" {return}
	launch[0], launch[1] = "--launch", tail[1]
	base_len = 2 + copy(launch[2:], tail[6:9])
	for i := 9; i < len(tail); {
		option := tail[i]
		extra, takes_next := dr.launch_option(option)
		n := 1
		if takes_next {
			if i + 1 == len(tail) {return}
			n += 1
		}
		if extra {
			if n > len(effective) - values_len {return}
			values_len += copy(effective[values_len:], tail[i:][:n])
		} else {
			if n > len(launch) - base_len {return}
			base_len += copy(launch[base_len:], tail[i:][:n])
			if option == "--max-steps" {has_max = true}
		}
		i += n
	}
	ok = true
	return
}

@(private)
write_coerced_value :: proc(w: ^lv.Writer, value: gql.Value, depth: int, remaining: ^int) -> bool {
	if depth >= lv.MAX_DEPTH || remaining^ == 0 {return false}
	remaining^ -= 1
	switch value.kind {
	case .Absent, .Enum, .Float: return false
	case .Null: return lv.write(w, "null")
	case .Bool: return lv.write(w, "true" if value.b else "false")
	case .Int: return lv.write_integer(w, value.i)
	case .String: return lv.write_text(w, value.s)
	case .List:
		lv.write(w, "[") or_return
		for item, i in value.items {
			if i > 0 {lv.write(w, ",") or_return}
			write_coerced_value(w, item, depth + 1, remaining) or_return
		}
		return lv.write(w, "]")
	case .Object:
		if len(value.fields) > lv.MAX_MEMBERS {return false}
		lv.write(w, "{") or_return
		for field, i in value.fields {
			if i > 0 {lv.write(w, ",") or_return}
			lv.write_text(w, field.name) or_return
			lv.write(w, ":") or_return
			write_coerced_value(w, field.value, depth + 1, remaining) or_return
		}
		return lv.write(w, "}")
	}
	return false
}

@(private)
measure_object :: proc(
	value: gql.Value, frozen: lv.Value, is_patch: bool, arena: mem.Allocator,
) -> (tr.Control_Evidence, [32]u8, bool) {
	if value.kind != .Object {return .Invalid, {}, true}
	buffer, err := make([]u8, lv.MAX_BYTES, arena)
	if err != nil {return .Invalid, {}, false}
	defer {
		mem.zero_slice(buffer)
		delete(buffer, arena)
	}
	w := lv.Writer{buffer = buffer}
	remaining := lv.MAX_TOKENS
	if !write_coerced_value(&w, value, 0, &remaining) {return .Invalid, {}, true}
	doc, problem := lv.parse(buffer[:w.used], arena)
	if problem != .None {return .Invalid, {}, problem != .Out_Of_Memory}
	defer lv.release(&doc)
	root := lv.root(&doc)
	if is_patch && !lv.patch_shape(root) {return .Invalid, {}, true}
	digest := lv.digest(root)
	if len(value.fields) == 0 {return .Matches, digest, true}
	if lv.kind(frozen) == .Absent {return .Missing, digest, true}
	return (.Matches if digest == lv.digest(frozen) else .Different), digest, true
}

@(private)
measure_positive :: proc(
	input: gql.Value, name: string, expected, ceiling: u64,
) -> tr.Control_Evidence {
	v, present := typed_present(input, name)
	if !present {return .Omitted}
	if v.kind != .Int || v.i <= 0 || u64(v.i) > ceiling {return .Invalid}
	if expected == 0 {return .Missing}
	return .Matches if u64(v.i) == expected else .Different
}

@(private)
measure_execute_values :: proc(
	args: gql.Value, facts: tr.Execute_Facts, frozen: lv.Options, arena: mem.Allocator,
) -> (m: tr.Execute_Measurement, ok: bool) {
	m.legacy = facts
	input := typed_present(args, "input") or_return
	for pair in ([?]struct {name: string, control: tr.Execute_Control, frozen: lv.Value}{
		{"runtimeVariables", .Variables, frozen.variables}, {"nodePatch", .Node_Patch, frozen.patches},
	}) {
		v, has := typed_present(input, pair.name)
		if !has {continue}
		evidence, digest, measured := measure_object(v, pair.frozen, pair.control == .Node_Patch, arena)
		if !measured {return {}, false}
		m.controls[pair.control], m.values[pair.control] = evidence, digest
	}
	m.controls[.Concurrency] = measure_positive(input, "maxConcurrency", u64(frozen.concurrency), fr.MAX_CONCURRENCY)
	m.controls[.Loop] = measure_positive(input, "maxLoopIterations", u64(frozen.loop_iterations), fr.MAX_BUDGET)
	m.controls[.Step_Timeout] = measure_positive(input, "defaultTimeoutMs", frozen.step_timeout_ms, fr.MAX_DEADLINE_MS)
	if guard, has := typed_present(input, "disableDefaultLoopGuard"); has {
		bound, exists := frozen.disable_guard.?
		if guard.kind != .Bool || (guard.b && (facts.has_max_steps || m.controls[.Loop] != .Omitted)) {
			m.controls[.Disable_Guard] = .Invalid
		} else if !exists {
			m.controls[.Disable_Guard] = .Missing
		} else {
			m.controls[.Disable_Guard] = .Matches if guard.b == bound else .Different
		}
	}
	if facts.has_max_steps && frozen.max_steps == 0 {m.legacy.has_local_max = false}
	return m, true
}
