package datastep

@(private)
SWEEP_ROWS :: 64*5

@(private)
Sweep_Proof :: struct {
	identity, token: ^Value,
}

@(private)
Sweep :: struct {
	names: [SWEEP_ROWS]^Value,
	excluded, eligible: [SWEEP_ROWS]bool,
	token_head: [SWEEP_ROWS]int, // one-based token indices, zero is empty
	tokens: [SWEEP_ROWS]^Value,
	next_token: [SWEEP_ROWS]int,
	n, token_count: int,
	done: bool,
}

@(private)
sweep_lookup :: proc(w: ^Work, s: ^Sweep, id: ^Value) -> (int, Reason) {
	return control_find_text(w, s.names[:s.n], id.text)
}

@(private)
sweep_remember :: proc(w: ^Work, s: ^Sweep, id: ^Value) -> (index: int, r: Reason) {
	i := sweep_lookup(w, s, id) or_return
	if i >= 0 {return i, .None}
	if s.n == SWEEP_ROWS {return -1, .Limit}
	i = s.n
	s.names[i] = id
	s.n += 1
	return i, .None
}

// Tokens remain sorted by their byte spelling within each identity.
@(private)
sweep_token :: proc(w: ^Work, s: ^Sweep, i: int, token: ^Value, insert: bool) -> (found: bool, r: Reason) {
	if i < 0 || token == nil {return false, .None}
	link := &s.token_head[i]
	for link^ != 0 {
		at := link^-1
		prior := s.tokens[at]
		tick_bytes(w, min(len(prior.text), len(token.text))) or_return
		if prior.text == token.text {return true, .None}
		if prior.text > token.text {break}
		link = &s.next_token[at]
	}
	if insert {
		if s.token_count == SWEEP_ROWS {return false, .Limit}
		at := s.token_count
		s.tokens[at], s.next_token[at] = token, link^
		s.token_count += 1
		link^ = at+1
	}
	return false, .None
}

@(private)
sweep_load :: proc(w: ^Work, s: ^Sweep, p: Progress, partial: bool) -> (r: Reason) {
	prior := p.prior
	if prior == nil || control_open(prior, partial) {return .None}
	control_keys(prior, {"version","mode","maximumTurns","count","done","known","excluded","eligible","seen"}, nil, partial) or_return
	s.done = control_bool(control_get(prior, "done"), false, partial) or_return
	known := control_get(prior, "known")
	capacity := 5*p.count if p.count_known else SWEEP_ROWS
	names := progress_ids(w, known, capacity, partial) or_return
	s.n = len(names)
	unknown_names := control_open(known, partial)
	for id, i in names {
		if control_open(id, partial) {unknown_names = true; continue}
		s.names[i] = id
	}
	max_names := capacity if control_open(known, partial) else s.n
	for which in ([]string{"excluded", "eligible"}) {
		values := progress_ids(w, control_get(prior, which), max_names, partial) or_return
		for id in values {
			if control_open(id, partial) {continue}
			i := sweep_lookup(w, s, id) or_return
			if i < 0 {
				if !unknown_names {return .Identity}
				continue
			}
			if which == "excluded" {s.excluded[i] = true} else {s.eligible[i] = true}
		}
	}
	seen := control_get(prior, "seen")
	if control_open(seen, partial) {return .None}
	rows := control_array(seen, 0 if control_open(known, partial) else s.n, max_names) or_return
	token_count := 0
	row_ids: [SWEEP_ROWS]^Value
	for row, row_index in rows {
		tick(w) or_return
		if control_open(row, partial) {continue}
		control_keys(row, {"identity", "tokens"}, nil, partial) or_return
		id := control_get(row, "identity")
		i := -1
		if !control_open(id, partial) {
			name := control_string(id, 1, 256) or_return
			repeat := control_find_text(w, row_ids[:row_index], name) or_return
			if repeat >= 0 {return .Identity}
			row_ids[row_index] = id
			i = sweep_lookup(w, s, id) or_return
			if i < 0 && !unknown_names {return .Identity}
		}
		tokens := progress_ids(w, control_get(row, "tokens"), p.maximum*2, partial) or_return
		token_count += len(tokens)
		if token_count > capacity {return .Identity}
		if i >= 0 {
			for token in tokens {
				if control_open(token, partial) {continue}
				sweep_token(w, s, i, token, true) or_return
			}
		}
	}
	return .None
}

@(private)
sweep_read_event :: proc(w: ^Work, e: ^Value, partial: bool) -> (
	identity: ^Value, token: ^Value, flags: bit_set[Sweep_Flag], proofs: [4]Sweep_Proof, n: int, r: Reason,
) {
	control_keys(e, nil, {"identity","token","advanced","accepted","idle","published","boundary","proofs"}, partial) or_return
	identity, token = control_get(e, "identity"), control_get(e, "token")
	identity_text := progress_optional_id(identity, partial) or_return
	token_text := progress_optional_id(token, partial) or_return
	if identity_text == "" {identity = nil}
	if token_text == "" {token = nil}
	for f in Sweep_Flag {
		on := control_bool(control_get(e, SWEEP_FLAGS[f]), false, partial) or_return
		if on {flags += {f}}
	}
	raw := control_get(e, "proofs")
	if raw == nil || control_open(raw, partial) {return}
	rows := control_array(raw, 0, 4) or_return
	names: [4]^Value
	for row, i in rows {
		tick(w) or_return
		if control_open(row, partial) {continue}
		control_keys(row, {"identity","token"}, nil, partial) or_return
		id, value := control_get(row, "identity"), control_get(row, "token")
		if !control_open(id, partial) {
			name := control_string(id, 1, 256) or_return
			past := control_find_text(w, names[:i], name) or_return
			if past >= 0 {r = .Identity; return}
			names[i] = id
		}
		if !control_open(value, partial) {control_string(value, 1, 256) or_return}
		proofs[n] = {id, value}
		n += 1
	}
	return
}

@(private)
Sweep_Flag :: enum {Advanced, Accepted, Idle, Published, Boundary}
@(private, rodata)
SWEEP_FLAGS := [Sweep_Flag]string {.Advanced = "advanced", .Accepted = "accepted", .Idle = "idle", .Published = "published", .Boundary = "boundary"}

@(private)
progress_identity :: proc(w: ^Work, p: Progress, partial: bool) -> (out: ^Value, r: Reason) {
	p := p
	s: Sweep
	sweep_load(w, &s, p, partial) or_return
	if p.event != nil && !control_open(p.event, partial) {
		id, token, flags, proofs, n := sweep_read_event(w, p.event, partial) or_return
		if !partial && !s.done && p.count < p.maximum {
			p.count += 1
			if .Boundary in flags {
				s.done = true
			} else {
				sweep_advance(w, &s, id, token, flags, proofs[:n]) or_return
			}
		}
	}
	if partial {return nil, .None}
	return sweep_output(w, &s, p)
}

@(private)
sweep_advance :: proc(w: ^Work, s: ^Sweep, identity, token: ^Value, flags: bit_set[Sweep_Flag], proofs: []Sweep_Proof) -> (r: Reason) {
	accepted, published := .Accepted in flags, .Published in flags
	fresh: [4]Sweep_Proof
	n := 0
	if accepted && published {
		for proof in proofs {
			i := sweep_lookup(w, s, proof.identity) or_return
			repeated := sweep_token(w, s, i, proof.token, false) or_return
			if !repeated {fresh[n] = proof; n += 1}
		}
	}
	if identity != nil {
		i := sweep_remember(w, s, identity) or_return
		if s.excluded[i] {
			s.done = true
		} else {
			s.excluded[i] = true
			repeated := sweep_token(w, s, i, token, true) or_return
			s.eligible[i] = accepted && .Advanced in flags && token != nil && !repeated
		}
	} else if !published {
		has_eligible := false
		for i in 0..<s.n {
			tick(w) or_return
			has_eligible |= s.eligible[i]
		}
		if accepted && .Idle in flags && has_eligible {
			for i in 0..<s.n {
				tick(w) or_return
				s.excluded[i] = !s.eligible[i]
				s.eligible[i] = false
			}
		} else {
			s.done = true
		}
	}
	if accepted && published && len(proofs) != 0 && n == 0 && identity == nil {s.done = true}
	for proof in fresh[:n] {
		i := sweep_remember(w, s, proof.identity) or_return
		s.excluded[i], s.eligible[i] = true, true
		sweep_token(w, s, i, proof.token, true) or_return
	}
	return .None
}

@(private)
sweep_output :: proc(w: ^Work, s: ^Sweep, p: Progress) -> (out: ^Value, r: Reason) {
	excluded, eligible, seen: [SWEEP_ROWS]^Value
	ex, el := 0, 0
	tokens: [SWEEP_ROWS]^Value
	for i in 0..<s.n {
		tick(w) or_return
		if s.excluded[i] {excluded[ex] = s.names[i]; ex += 1}
		if s.eligible[i] {eligible[el] = s.names[i]; el += 1}
		n := 0
		for link := s.token_head[i]; link != 0; link = s.next_token[link-1] {
			tick(w) or_return
			tokens[n] = s.tokens[link-1]
			n += 1
		}
		seen[i] = object_of(w, {
			{"identity", s.names[i]},
			{"tokens", control_values(w, tokens[:n]) or_return},
		}) or_return
	}
	ex_values := control_values(w, excluded[:ex]) or_return
	return progress_output(w, p, {
		{"done", mk_bool(w, s.done) or_return},
		{"known", control_values(w, s.names[:s.n]) or_return},
		{"excluded", ex_values},
		{"eligible", control_values(w, eligible[:el]) or_return},
		{"seen", control_values(w, seen[:s.n]) or_return},
	}, {
		{"canContinue", mk_bool(w, !s.done && p.count < p.maximum) or_return},
		{"excludedIds", ex_values},
	})
}
