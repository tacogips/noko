package providers

// Pure transition decisions. A rejected command leaves next equal to cur. An
// accepted write advances the revision by exactly one. Reads change nothing.

is_write :: proc "contextless" (op: Op) -> bool {
	return op != .List && op != .Show
}

find_registration :: proc "contextless" (s: ^Snapshot, id: string) -> int {
	for i in 0 ..< s.reg_count {
		if text_of(&s.regs[i].id) == id {return i}
	}
	return -1
}

// Canonical decimal 0..MAX_REVISION.
parse_revision :: proc "contextless" (s: string) -> (u64, bool) {
	if len(s) == 0 || len(s) > 19 || (len(s) > 1 && s[0] == '0') {return 0, false}
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (MAX_REVISION - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
check_write_revision :: proc(cur: ^Snapshot, expected: u64) -> Reason {
	if expected != cur.revision {return .Stale}
	if cur.revision >= MAX_REVISION {return .Exhausted}
	return .None
}

@(private)
check_registration_id :: proc(id: string) -> Reason {
	if !valid_id(id) {return .Bad_Value}
	if reserved_id(id) {return .Reserved}
	return .None
}

@(private)
check_registration_env :: proc(driver: Driver, env: string) -> Reason {
	if !accepts_env(driver) || !valid_env(env) {return .Bad_Value}
	return .None
}

// Every guard that does not need new observations, in a fixed order:
// authority, revision, exhaustion, then the target.
precheck :: proc(cur: ^Snapshot, cmd: ^Command) -> Reason {
	if cmd.op not_in cmd.grant {return .Forbidden}
	id := text_of(&cmd.id)
	if is_write(cmd.op) {
		if r := check_write_revision(cur, cmd.expected); r != .None {return r}
	}
	switch cmd.op {
	case .List:
	case .Show:
		if _, ok := find_view(cur, id); !ok {return .Missing}
	case .Add:
		if r := check_registration_id(id); r != .None {return r}
		if _, ok := descriptor(cmd.driver); !ok {return .Bad_Value}
		if find_registration(cur, id) >= 0 {return .Exists}
		if cmd.has_env {
			if r := check_registration_env(cmd.driver, text_of(&cmd.env)); r != .None {return r}
		}
		if cmd.has_label && !valid_label(text_of(&cmd.label)) {return .Bad_Value}
		if cur.reg_count >= MAX_REGISTRATIONS {return .Full}
	case .Update:
		if reserved_id(id) {return .Reserved}
		i := find_registration(cur, id)
		if i < 0 {return .Missing}
		driver := cur.regs[i].driver
		if cmd.keep_driver && cmd.driver != .None && cmd.driver != driver {return .Mismatch}
		if cmd.has_label && !valid_label(text_of(&cmd.label)) {return .Bad_Value}
		if cmd.driver != .None {driver = cmd.driver}
		if _, ok := descriptor(driver); !ok {return .Bad_Value}
		env := cur.regs[i].env
		if cmd.has_env {
			if !valid_env(text_of(&cmd.env)) {return .Bad_Value}
			env = cmd.env
		}
		if env.n > 0 && !accepts_env(driver) {return .Bad_Value}
	case .Refresh:
		if cmd.id.n > 0 {
			if _, ok := find_view(cur, id); !ok {return .Missing}
		}
	case .Remove:
		if reserved_id(id) {return .Reserved}
		if find_registration(cur, id) < 0 {return .Missing}
	}
	return .None
}

// The visible entries a refresh selects, in view order.
selection :: proc "contextless" (cur: ^Snapshot, id: string, out: ^[MAX_VIEW]Instance) -> int {
	n := 0
	for i in 0 ..< view_count(cur) {
		v := view_at(cur, i)
		if id == "" || v.id == id {
			out[n] = v
			n += 1
		}
	}
	return n
}

@(private)
drop_observation :: proc "contextless" (s: ^Snapshot, id: string) {
	n := 0
	for i in 0 ..< s.obs_count {
		if text_of(&s.obs[i].id) == id {continue}
		s.obs[n] = s.obs[i]
		n += 1
	}
	for i in n ..< s.obs_count {s.obs[i] = {}}
	s.obs_count = n
}

// Reports must name exactly the selected entries, once each.
@(private)
reports_match :: proc(cur: ^Snapshot, cmd: ^Command) -> bool {
	selected: [MAX_VIEW]Instance
	n := selection(cur, text_of(&cmd.id), &selected)
	if len(cmd.reports) != n {return false}
	for i in 0 ..< n {
		r := &cmd.reports[i]
		if text_of(&r.id) != selected[i].id || r.driver != selected[i].driver || r.state == .None || r.at < 0 {return false}
	}
	return true
}

// cur and next must not alias.
decide :: proc(cur: ^Snapshot, cmd: ^Command, next: ^Snapshot) -> Reason {
	next^ = cur^
	if r := precheck(cur, cmd); r != .None {return r}
	id := text_of(&cmd.id)
	switch cmd.op {
	case .List, .Show:
		return .None
	case .Add:
		at := 0
		for at < cur.reg_count && text_of(&cur.regs[at].id) < id {at += 1}
		for i := cur.reg_count; i > at; i -= 1 {next.regs[i] = next.regs[i - 1]}
		reg := &next.regs[at]
		reg^ = Registration{id = cmd.id, driver = cmd.driver}
		if cmd.has_env {reg.env = cmd.env}
		if cmd.has_label {reg.label = cmd.label}
		if cmd.has_custom {reg.custom = cmd.custom}
		next.reg_count += 1
		drop_observation(next, id)
	case .Update:
		i := find_registration(cur, id)
		reg := &next.regs[i]
		if cmd.driver != .None {reg.driver = cmd.driver}
		if cmd.has_env {reg.env = cmd.env}
		if cmd.has_label {reg.label = cmd.label}
		if cmd.has_custom {reg.custom = cmd.custom}
		if reg^ != cur.regs[i] {drop_observation(next, id)}
	case .Refresh:
		if !reports_match(cur, cmd) {return .Mismatch}
		for &r in cmd.reports {
			drop_observation(next, text_of(&r.id))
			next.obs[next.obs_count] = r
			next.obs_count += 1
		}
	case .Remove:
		i := find_registration(cur, id)
		for k in i ..< cur.reg_count - 1 {next.regs[k] = next.regs[k + 1]}
		next.regs[cur.reg_count - 1] = {}
		next.reg_count -= 1
		drop_observation(next, id)
	}
	next.revision = cur.revision + 1
	return .None
}

// Structural validity of a loaded snapshot. Storage rejects anything else.
snapshot_valid :: proc(s: ^Snapshot) -> bool {
	if s.revision > MAX_REVISION || s.reg_count < 0 || s.reg_count > MAX_REGISTRATIONS {return false}
	if s.obs_count < 0 || s.obs_count > MAX_VIEW {return false}
	if s.revision == 0 && (s.reg_count != 0 || s.obs_count != 0) {return false}
	for i in 0 ..< s.reg_count {
		r := &s.regs[i]
		id := text_of(&r.id)
		if !valid_id(id) || reserved_id(id) {return false}
		if i > 0 && text_of(&s.regs[i - 1].id) >= id {return false}
		if _, ok := descriptor(r.driver); !ok {return false}
		if r.env.n > 0 && (!accepts_env(r.driver) || !valid_env(text_of(&r.env))) {return false}
		if r.label.n > 0 && !valid_label(text_of(&r.label)) {return false}
		if r.custom.count < 0 || r.custom.count > MAX_CUSTOM {return false}
		for k in 0 ..< r.custom.count {
			m := text_of(&r.custom.items[k])
			if !valid_model(m) {return false}
			for j in 0 ..< k {
				if text_of(&r.custom.items[j]) == m {return false}
			}
		}
	}
	for i in 0 ..< s.obs_count {
		o := &s.obs[i]
		v, ok := find_view(s, text_of(&o.id))
		if !ok || v.driver != o.driver || o.state == .None || o.at < 0 {return false}
		for j in 0 ..< i {
			if s.obs[j].id == o.id {return false}
		}
	}
	return true
}
