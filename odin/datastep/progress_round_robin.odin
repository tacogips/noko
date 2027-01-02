package datastep

@(private)
progress_round_robin :: proc(w: ^Work, p: Progress, partial: bool) -> (out: ^Value, r: Reason) {
	p := p
	items := control_get(p.config, "items")
	budget := control_bool(control_get(p.config, "budgetAvailable"), true, partial) or_return
	names: [16]^Value
	eligible: [16]bool
	n := 0
	if !control_open(items, partial) {
		rows := control_array(items, 0, 16) or_return
		n = len(rows)
		for row, i in rows {
			tick(w) or_return
			if control_open(row, partial) {continue}
			control_keys(row, {"id", "eligible"}, nil, partial) or_return
			id := control_get(row, "id")
			if !control_open(id, partial) {
				name := control_string(id, 1, 256) or_return
				tick_bytes(w, len(name)) or_return
				for c in name {
					if c < 32 || c >= 127 && c <= 159 {return nil, .Config}
				}
				previous := control_find_text(w, names[:i], name) or_return
				if previous >= 0 {return nil, .Identity}
				names[i] = id
			}
			eligible[i] = control_bool(control_get(row, "eligible"), false, partial) or_return
		}
	}
	cursor := 0
	if p.prior != nil && !control_open(p.prior, partial) {
		control_keys(p.prior, {"version","mode","maximumTurns","count","ids","cursor"}, nil, partial) or_return
		ids := control_get(p.prior, "ids")
		prior := progress_ids(w, ids, 16, partial) or_return
		known_length := !control_open(items, partial) || !control_open(ids, partial)
		length := len(prior) if control_open(items, partial) else n
		if !control_open(ids, partial) && !control_open(items, partial) {
			if len(prior) != n {return nil, .Identity}
			for id, i in prior {
				if names[i] == nil || control_open(id, partial) {continue}
				tick_bytes(w, min(len(id.text), len(names[i].text))) or_return
				if id.text != names[i].text {return nil, .Identity}
			}
		}
		pos := control_get(p.prior, "cursor")
		cursor = control_uint(pos, 0, max(1, length)-1 if known_length else 15, 0, partial) or_return
		if p.count_known && known_length {
			if length == 0 && p.count != 0 {return nil, .Identity}
			if p.count < length && !control_open(pos, partial) && cursor != p.count {return nil, .Identity}
		}
	}
	if partial {return nil, .None}
	first := p.count < n
	selected := -1
	reason := "selected"
	switch {
	case !budget: reason = "budget"
	case p.count == p.maximum: reason = "limit"
	case n == 0: reason = "empty"
	case first: selected = p.count
	case:
		for step in 0..<n {
			tick(w) or_return
			pos := (cursor+step)%n
			if eligible[pos] {selected = pos; break}
		}
		if selected < 0 {reason = "no-eligible"}
	}
	item: ^Value
	if selected >= 0 {
		p.count += 1
		cursor = (selected+1)%n
		item = names[selected]
	} else {
		item = mk_null(w) or_return
	}
	return progress_output(w, p, {
		{"ids", control_values(w, names[:n]) or_return},
		{"cursor", mk_int(w, cursor) or_return},
	}, {
		{"item", item},
		{"firstTurn", mk_bool(w, first && selected >= 0) or_return},
		{"reason", mk_string(w, reason) or_return},
	})
}
