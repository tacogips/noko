package agentusage

// One additive measure as published. Unknown measures carry a zero sum.
Value :: struct {
	known: bool,
	sum:   u128,
}

// A measure is known only when it is complete over every summarized interval.
project_values :: proc(s: Summary) -> (out: [ADD_COUNT]Value) {
	for f in Add_Field {
		if classify_field(s, f) == .Complete {
			out[int(f)] = {known = true, sum = s.fields[int(f)].sum}
		}
	}
	return
}
