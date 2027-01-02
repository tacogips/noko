package datastep

// Numbers compare by exact decimal value. canonical compares strings and keys by
// NFD equivalence (transform), otherwise by bytes (schema).
@(private)
json_equal :: proc(w: ^Work, a, b: ^Value, canonical: bool) -> (bool, Reason) {
	if r := tick(w); r != .None {return false, r}
	if a.kind != b.kind {return false, .None}
	switch a.kind {
	case .Null, .False, .True:
		return true, .None
	case .Number:
		x, ok1, r1 := decimal_scan(w, a.text)
		if r1 != .None {return false, r1}
		y, ok2, r2 := decimal_scan(w, b.text)
		if r2 != .None {return false, r2}
		if !ok1 || !ok2 {return false, .Input}
		order, r3 := decimal_compare(w, x, y)
		if r3 != .None {return false, r3}
		return order == 0, .None
	case .String:
		if r := tick_bytes(w, len(a.text)+len(b.text)); r != .None {return false, r}
		if !canonical {return a.text == b.text, .None}
		x, r1 := value_nfd(w, a)
		if r1 != .None {return false, r1}
		y, r2 := value_nfd(w, b)
		if r2 != .None {return false, r2}
		return x == y, .None
	case .Array:
		if len(a.items) != len(b.items) {return false, .None}
		for item, i in a.items {
			same, r := json_equal(w, item, b.items[i], canonical)
			if r != .None || !same {return false, r}
		}
		return true, .None
	case .Object:
		if len(a.members) != len(b.members) {return false, .None}
		left, right := a.members, b.members
		if canonical {
			if r := ensure_canon(w, a); r != .None {return false, r}
			if r := ensure_canon(w, b); r != .None {return false, r}
			left, right = a.canon, b.canon
		}
		for m, i in left {
			if r := tick_bytes(w, len(m.key)); r != .None {return false, r}
			if m.key != right[i].key {return false, .None}
			same, r := json_equal(w, m.value, right[i].value, canonical)
			if r != .None || !same {return false, r}
		}
		return true, .None
	}
	return false, .None
}
