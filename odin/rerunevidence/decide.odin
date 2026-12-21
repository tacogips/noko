package rerunevidence

same_instance :: proc(a, b: Instance) -> bool {
	return a.step == b.step && a.wave == b.wave && a.item == b.item
}

// Latest committed attempt of one instance in revision order.
latest :: proc(history: []Attempt, who: Instance) -> (found: Attempt, ok: bool) {
	for a in history {
		if same_instance(a.instance, who) {
			found, ok = a, true
		}
	}
	return
}

// History must be strictly increasing in revision and, per instance, in
// attempt number.
ordered :: proc(history: []Attempt) -> bool {
	if len(history) > MAX_ATTEMPTS {return false}
	for i in 0 ..< len(history) {
		if i > 0 && history[i].revision <= history[i - 1].revision {return false}
		for j in 0 ..< i {
			if same_instance(history[j].instance, history[i].instance) && history[j].attempt >= history[i].attempt {
				return false
			}
		}
	}
	return true
}

// Decide the ordered carry for the required slots. The latest attempt is
// chosen before success is examined, so a newer failure, open attempt,
// revocation or uncertain outcome shadows every older success. On success
// `out` receives one origin per slot in slot order and n equals len(slots).
decide :: proc(history: []Attempt, slots: []Instance, out: []Origin) -> (n: int, d: Decision) {
	if len(slots) == 0 {
		return 0, Decision{reason = .No_Slots}
	}
	if len(slots) > MAX_SLOTS || len(out) < len(slots) {
		return 0, Decision{reason = .Too_Many}
	}
	if !ordered(history) {
		return 0, Decision{reason = .Disordered}
	}
	for s, i in slots {
		for t in slots[:i] {
			if same_instance(s, t) {
				return 0, Decision{reason = .Duplicate_Slot, blocking = s, slot = u32(i)}
			}
		}
	}
	for s, i in slots {
		a, found := latest(history, s)
		reason := Reason.None
		if !found {
			reason = .Missing
		} else {
			switch a.outcome {
			case .Success:
			case .Failure: reason = .Latest_Failed
			case .Open: reason = .Latest_Open
			case .Revoked: reason = .Latest_Revoked
			case .Uncertain: reason = .Latest_Uncertain
			}
		}
		if reason != .None {
			return 0, Decision{reason = reason, blocking = s, slot = u32(i)}
		}
		out[i] = Origin{slot = u32(i), attempt = a}
	}
	return len(slots), Decision{ok = true}
}

// Name the producer the operator can select to regenerate after a refusal.
selectable_producer :: proc(d: Decision) -> (Instance, bool) {
	switch d.reason {
	case .Latest_Failed, .Latest_Open, .Latest_Revoked, .Latest_Uncertain, .Missing:
		return d.blocking, true
	case .None, .No_Slots, .Too_Many, .Duplicate_Slot, .Disordered, .Bad_Depth:
	}
	return {}, false
}

// Fresh deliveries for a child, one per slot in order. Each cites its origin.
deliveries :: proc(child, source: u64, origins: []Origin, out: []Delivery) -> (n: int, ok: bool) {
	if child == 0 || source == 0 || child == source || len(out) < len(origins) {
		return 0, false
	}
	for o, i in origins {
		if o.slot != u32(i) {return 0, false}
		out[i] = Delivery{child = child, source = source, slot = o.slot, origin = o}
	}
	return len(origins), true
}

// Bounded import hop count for derived sources.
depth_ok :: proc(hops: u32) -> Decision {
	if hops > MAX_DEPTH {
		return Decision{reason = .Bad_Depth}
	}
	return Decision{ok = true}
}

// Count distinct newly executed tickets from committed dispatch records.
// Imports and reservations are reported separately and never executed.
tally :: proc(records: []Record) -> (c: Counts, ok: bool) {
	if len(records) > MAX_ATTEMPTS * 4 {return c, false}
	for r, i in records {
		switch r.kind {
		case .Reserve: c.reservations += 1
		case .Accept: c.accepted += 1
		case .Import: c.imports += 1
		case .Dispatch:
			dup := false
			for p in records[:i] {
				if p.kind == .Dispatch && p.serial == r.serial {
					dup = true
				}
			}
			if !dup {c.executed += 1}
		}
	}
	return c, true
}
