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

// The discovery extension is closed over these IDs in lexicographic order.
Social_Family :: enum u8 {
	Invalid,
	Google_Analytics,
	Google_Marketing,
	Instagram,
	Meta_Marketing,
	Thread,
	TikTok_Business,
	X,
	YouTube,
}

social_family_name :: proc "contextless" (family: Social_Family) -> string {
	switch family {
	case .Invalid: return ""
	case .Google_Analytics: return "google-analytics"
	case .Google_Marketing: return "google-marketing"
	case .Instagram: return "instagram"
	case .Meta_Marketing: return "meta-marketing"
	case .Thread: return "thread"
	case .TikTok_Business: return "tiktok-business"
	case .X: return "x"
	case .YouTube: return "youtube"
	}
	return ""
}

social_family :: proc "contextless" (name: string) -> Social_Family {
	for family in Social_Family {
		if family != .Invalid && social_family_name(family) == name {return family}
	}
	return .Invalid
}

Social_Effect :: enum u8 {
	Reads_Local,
	Reads_Store,
	Writes_Store,
	Listens,
	Reads_Profile,
	Writes_Profile,
	Network,
}

Social_Result :: enum u8 {
	Invalid,
	Line,
	Report,
	Json,
	Snapshot,
	Stream,
	Text,
}

// Static projection of one executable spec row, in Family.operations order.
// Include the full command in syntax and examples and the canonical operation
// grant in each example. Descriptions specify the exact rights and limits.
Social_Operation :: struct {
	id, name:                 string, // noko.connector.F.OP and OP
	syntax, example, example2: string,
	effects:                  bit_set[Social_Effect; u8],
	effect, rights, limits:    string,
	result:                   Social_Result,
}

// Dispatch-only selectors. Words follow the family ID. An alias names a
// canonical operation and confers no grant. An empty operation denotes a
// strictly family-local command, such as auth status or graphql schema.
Social_Command :: struct {
	words:     []string,
	operation: string,
}

Social_Metadata :: struct {
	operations: []Social_Operation,
	commands:   []Social_Command,
	guide:      string, // static family setup, local inspection and usage
}

// This is a help block limit, independent of the family's request bounds.
SOCIAL_HELP_BLOCK_CAP :: 8192

// Returns only complete, validated social registrations. The fixed keys also
// preserve the extension order independently of init order.
social_families :: proc "contextless" () -> ([Social_Family]^Family, bool) {
	families: [Social_Family]^Family
	if table_validate(&table) != .None {return {}, false}
	for family in table.rows[:table.n] {
		if family.social != nil {
			families[social_family(family.id)] = family
		}
	}
	return families, true
}

@(private)
social_token :: proc "contextless" (text: string) -> bool {
	if text == "" {return false}
	for c, i in transmute([]u8)text {
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {continue}
		if i == 0 || (c != '-' && c != '_' && c != '.') {return false}
		if c == '.' && (i == len(text)-1 || text[i-1] == '.') {return false}
	}
	return true
}

@(private)
social_id_matches :: proc "contextless" (qualified, family, name: string) -> bool {
	PREFIX :: "noko.connector."
	if len(qualified) < len(PREFIX) || qualified[:len(PREFIX)] != PREFIX {return false}
	tail := qualified[len(PREFIX):]
	return len(tail) > len(family) && tail[:len(family)] == family &&
	       tail[len(family)] == '.' && tail[len(family)+1:] == name
}

@(private)
social_example_prefix :: proc "contextless" (text, family, name: string) -> bool {
	PREFIX :: "noko connector "
	if len(text) < len(PREFIX) || text[:len(PREFIX)] != PREFIX {return false}
	tail := text[len(PREFIX):]
	if len(tail) <= len(family) || tail[:len(family)] != family || tail[len(family)] != ' ' {return false}
	op := tail[len(family)+1:]
	return len(op) > len(name) && op[:len(name)] == name && op[len(name)] == ' '
}

@(private)
social_text :: proc "contextless" (text: string, allow_lines: bool) -> bool {
	for c in transmute([]u8)text {
		if c == '\n' && allow_lines {continue}
		if c < ' ' || c == 127 {return false}
	}
	return true
}

@(private)
social_row_valid :: proc "contextless" (family: string, row: Social_Operation, op: Operation) -> bool {
	if op.effect > .Delete || op.id != row.name || !social_token(row.name) ||
	   !social_id_matches(row.id, family, row.name) ||
	   row.result <= .Invalid || row.result > .Text ||
	   !social_example_prefix(row.syntax, family, row.name) ||
	   !social_example_prefix(row.example, family, row.name) ||
	   (row.example2 != "" && !social_example_prefix(row.example2, family, row.name)) ||
	   row.effect == "" || row.rights == "" || row.limits == "" {
		return false
	}
	// Reserve the space for labels, fixed fields and line breaks.
	remaining := SOCIAL_HELP_BLOCK_CAP - 512
	for field in ([?]string{row.id, row.name, row.syntax, row.example, row.example2, row.effect, row.rights, row.limits}) {
		if len(field) > remaining || !social_text(field, false) {return false}
		remaining -= len(field)
	}
	return true
}

@(private)
social_metadata_valid :: proc "contextless" (family: ^Family) -> bool {
	kind := social_family(family.id)
	meta := family.social
	if kind == .Invalid {return meta == nil}
	if meta == nil || family.any_host || family.configured_host ||
	   len(meta.operations) != len(family.operations) ||
	   meta.guide == "" || len(meta.guide) > SOCIAL_HELP_BLOCK_CAP ||
	   !social_text(meta.guide, true) {
		return false
	}
	for row, i in meta.operations {
		if !social_row_valid(family.id, row, family.operations[i]) {return false}
	}
	for command, i in meta.commands {
		if len(command.words) == 0 {return false}
		for word in command.words {
			if !social_token(word) {return false}
		}
		alias_found := command.operation == ""
		for operation in family.operations {
			if command.words[0] == operation.id {return false}
			if command.operation == operation.id {alias_found = true}
		}
		if !alias_found {return false}
		for prior in meta.commands[:i] {
			if social_words_match(prior.words, command.words) ||
			   social_words_match(command.words, prior.words) {return false}
		}
	}
	return true
}

// Match an exact, tokenized prefix. The family parser owns the remaining argv.
social_words_match :: proc "contextless" (argv, words: []string) -> bool {
	if len(words) == 0 || len(argv) < len(words) {return false}
	for word, i in words {
		if argv[i] != word {return false}
	}
	return true
}
