// One registration per service connector family. A family file
// (family_<name>.odin) declares one Family and adds it from @(init), so that
// connectors can be added in parallel without editing a shared file. A row is
// data and conveys no authority.
package connector_registry

Effect :: enum u8 {
	Read,
	Write,
	Send,
	Delete,
}

Operation :: struct {
	id:     string,
	effect: Effect,
	scope:  string,
}

Family :: struct {
	id, title:                          string, // id: [a-z0-9][a-z0-9_-]{0,63}, also the store's service name
	hosts:                              []string, // for transport.Options.hosts
	credential_hosts:                   []string, // subset of hosts
	credential_header, credential_prefix: string,
	operations:                         []Operation,
	any_host:                           bool, // public web reader: no fixed hosts and no credential
	local:                              bool, // data on this Mac: no host and no credential
	configured_host:                    bool, // the user's configuration names the one host
	social:                             ^Social_Metadata,
}

MAX_FAMILIES :: 64

Registry_Error :: enum u8 {
	None,
	Too_Many,
	Duplicate,
	Bad_Id,
	Bad_Host,
	Bad_Operation,
}

@(private)
Table :: struct {
	rows:     [MAX_FAMILIES]^Family,
	n:        int,
	overflow: bool, // latched
}

@(private)
table: Table

@(private)
table_add :: proc "contextless" (t: ^Table, f: ^Family) {
	if t.n >= MAX_FAMILIES {
		t.overflow = true
		return
	}
	t.rows[t.n] = f
	t.n += 1
}

// Only from @(init) in a family file.
add :: proc "contextless" (f: ^Family) {
	table_add(&table, f)
}

@(private)
valid_id :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 64 {return false}
	for i in 0 ..< len(s) {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {continue}
		if i > 0 && (c == '_' || c == '-') {continue}
		return false
	}
	return true
}

// A lower-case DNS name with at least two labels, never an address. A family
// with a configured host applies this to the user's value.
valid_host :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 253 {return false}
	label, dots, letters := 0, 0, false
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '.':
			if label == 0 {return false}
			label, letters, dots = 0, false, dots + 1
			continue
		case c >= 'a' && c <= 'z':
			letters = true
		case c >= '0' && c <= '9', c == '-':
		case:
			return false
		}
		label += 1
	}
	return dots > 0 && label > 0 && letters
}

@(private)
table_validate :: proc "contextless" (t: ^Table) -> Registry_Error {
	if t.overflow {return .Too_Many}
	for f, i in t.rows[:t.n] {
		if f == nil || !valid_id(f.id) || f.title == "" {return .Bad_Id}
		for other in t.rows[:i] {
			if other.id == f.id {return .Duplicate}
		}
		if f.configured_host {
			// The host comes from the user's configuration, so the row names none.
			if f.any_host || f.local || len(f.hosts) != 0 || len(f.credential_hosts) != 0 || f.credential_header == "" {return .Bad_Host}
		} else if f.any_host || f.local {
			if f.any_host && f.local {return .Bad_Host}
			if len(f.hosts) != 0 || len(f.credential_hosts) != 0 || f.credential_header != "" {return .Bad_Host}
		} else if len(f.hosts) == 0 {
			return .Bad_Host
		}
		for h in f.hosts {
			if !valid_host(h) {return .Bad_Host}
		}
		for h in f.credential_hosts {
			listed := false
			for k in f.hosts {
				if k == h {listed = true}
			}
			if !listed {return .Bad_Host}
		}
		if !f.configured_host && (len(f.credential_hosts) == 0) != (f.credential_header == "") {return .Bad_Host}
		if len(f.operations) == 0 {return .Bad_Operation}
		if !social_metadata_valid(f) {return .Bad_Operation}
		for op, j in f.operations {
			if op.id == "" || op.scope == "" {return .Bad_Operation}
			for other in f.operations[:j] {
				if other.id == op.id {return .Bad_Operation}
			}
		}
	}
	return .None
}

validate :: proc() -> Registry_Error {
	return table_validate(&table)
}

@(private)
table_find :: proc "contextless" (t: ^Table, id: string) -> (^Family, bool) {
	if table_validate(t) != .None {return nil, false}
	for f in t.rows[:t.n] {
		if f.id == id {return f, true}
	}
	return nil, false
}

// Nothing is found while the table fails validate, so a bad table grants
// nothing.
find :: proc(id: string) -> (^Family, bool) {
	return table_find(&table, id)
}

@(private)
table_all :: proc(t: ^Table, out: []^Family) -> int {
	if table_validate(t) != .None {return 0}
	n := 0
	for f in t.rows[:t.n] {
		if n == len(out) {break}
		at := n
		for at > 0 && out[at - 1].id > f.id {
			out[at] = out[at - 1]
			at -= 1
		}
		out[at] = f
		n += 1
	}
	return n
}

// Fills out sorted by id (init order is not defined) and returns the count.
all :: proc(out: []^Family) -> int {
	return table_all(&table, out)
}
