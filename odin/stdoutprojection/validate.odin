package stdoutprojection

import "core:math"
import "core:unicode/utf8"

@(private)
accepts_type :: proc(t: ^Tree, i: Index, kind: Type) -> bool {
	k := t.nodes[i].kind
	switch kind {
	case .Unknown: return false
	case .Object: return k == .Object
	case .Array: return k == .Array
	case .String: return k == .String
	case .Integer:
		if k != .Number {return false}
		s := text_of(t, i)
		if !charge(t.work, len(s)) {return false}
		n := numeric(s)
		return n.integral_token || math.trunc(n.float) == n.float
	case .Number: return k == .Number
	case .Boolean: return is_bool(k)
	case .Null: return k == .Null
	}
	return false
}

@(private)
equal :: proc(a: ^Tree, ai: Index, b: ^Tree, bi: Index) -> bool {
	if !charge(a.work, 1) {return false}
	x, y := a.nodes[ai], b.nodes[bi]
	if x.kind != y.kind {return false}
	#partial switch x.kind {
	case .Number: return number_compare(a, ai, b, bi) == 0 && !a.work.exhausted
	case .Key, .String:
		s, t := text_of(a, ai), text_of(b, bi)
		return charge(a.work, min(len(s), len(t))) && s == t &&
			(x.kind != .Key || equal(a, x.child, b, y.child))
	case .Array, .Object:
		j, k := x.child, y.child
		for j != 0 && k != 0 {
			if !equal(a, j, b, k) {return false}
			j, k = a.nodes[j].next, b.nodes[k].next
		}
		return j == k
	case: return true
	}
}

@(private)
within :: proc(s: ^Tree, schema: Index, lower, upper: string, n: u64) -> bool {
	if i := member(s, schema, lower); i != 0 {
		bound, _ := plain_uint(s, i)
		if n < bound {return false}
	}
	if i := member(s, schema, upper); i != 0 {
		bound, _ := plain_uint(s, i)
		if n > bound {return false}
	}
	return !s.work.exhausted
}

@(private)
validate_value :: proc(s: ^Tree, schema: Index, t: ^Tree, i: Index) -> bool {
	if !charge(t.work, 1) {return false}
	if ty := member(s, schema, "type"); ty != 0 {
		allowed := false
		if s.nodes[ty].kind == .Array {
			for v := s.nodes[ty].child; v != 0; v = s.nodes[v].next {
				if !charge(t.work, 1) {return false}
				allowed |= accepts_type(t, i, type_of(s, v))
			}
		} else {
			allowed = accepts_type(t, i, type_of(s, ty))
		}
		if !allowed {return false}
	}
	if c := member(s, schema, "const"); c != 0 && !equal(t, i, s, c) {return false}
	if list := member(s, schema, "enum"); list != 0 {
		found := false
		for v := s.nodes[list].child; v != 0; v = s.nodes[v].next {
			if equal(t, i, s, v) {
				found = true
				break
			}
			if t.work.exhausted {return false}
		}
		if !found {return false}
	}
	#partial switch t.nodes[i].kind {
	case .Object:
		required := member(s, schema, "required")
		for k := s.nodes[required].child; k != 0; k = s.nodes[k].next {
			if !charge(t.work, 1) || member(t, i, text_of(s, k)) == 0 {return false}
		}
		props, extra := member(s, schema, "properties"), member(s, schema, "additionalProperties")
		for k := t.nodes[i].child; k != 0; k = t.nodes[k].next {
			if !charge(t.work, 1) {return false}
			rule := member(s, props, text_of(t, k))
			if rule == 0 {
				#partial switch s.nodes[extra].kind {
				case .False: return false
				case .True, .Missing: continue
				case: rule = extra
				}
			}
			if !validate_value(s, rule, t, t.nodes[k].child) {return false}
		}
	case .Array:
		items := member(s, schema, "items")
		unique := s.nodes[member(s, schema, "uniqueItems")].kind == .True
		count: u64
		for v := t.nodes[i].child; v != 0; v = t.nodes[v].next {
			if !charge(t.work, 1) {return false}
			if unique {
				for previous := t.nodes[i].child; previous != v; previous = t.nodes[previous].next {
					if equal(t, previous, t, v) || t.work.exhausted {return false}
				}
			}
			if items != 0 && !validate_value(s, items, t, v) {return false}
			count += 1
		}
		if !within(s, schema, "minItems", "maxItems", count) {return false}
	case .String:
		if member(s, schema, "minLength") != 0 || member(s, schema, "maxLength") != 0 {
			text := text_of(t, i)
			if !charge(t.work, len(text)) {return false}
			length, _, _ := utf8.grapheme_count(text)
			if !within(s, schema, "minLength", "maxLength", u64(length)) {return false}
		}
	case .Number:
		if min := member(s, schema, "minimum"); min != 0 && number_compare(t, i, s, min) < 0 {return false}
		if max := member(s, schema, "maximum"); max != 0 && number_compare(t, i, s, max) > 0 {return false}
	case:
	}
	for name in ([?]string{"anyOf","oneOf","allOf"}) {
		list := member(s, schema, name)
		if list == 0 {continue}
		matches := 0
		for v := s.nodes[list].child; v != 0; v = s.nodes[v].next {
			ok := validate_value(s, v, t, i)
			if t.work.exhausted || (!ok && name == "allOf") {return false}
			if ok {matches += 1}
		}
		if (name == "anyOf" && matches == 0) || (name == "oneOf" && matches != 1) {return false}
	}
	return !t.work.exhausted
}
