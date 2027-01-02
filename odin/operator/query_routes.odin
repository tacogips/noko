package operator

Query_ID :: enum u8 {
	Invalid,
	Subscription_Usage,
}

Query_Group :: enum u8 {
	Invalid,
	Subscription_Queries,
}

// Query metadata is descriptive. It confers no launch authority.
Query_Entry :: struct {
	key:       Query_ID,
	group:     Query_Group,
	id:        string,
	effect:    Effects,
	grant:     Grant,
	result:    Result,
	label:     string,
	syntax:    string,
	example:   string,
	effect_in: string,
	condition: string,
	offline:   string,
	limit:     string,
}

@(private = "file", rodata)
SUBSCRIPTION_USAGE := Query_Entry{
	key       = .Subscription_Usage,
	group     = .Subscription_Queries,
	id        = "noko.ai.subscription-usage",
	effect    = {.Reads_Profile, .Reads_Local, .Launches},
	grant     = .Launch,
	result    = .Json,
	label     = "read subscription usage as JSON",
	syntax    = "noko ai subscription-usage --profile-dir ROOT --profile NAME --vendor V --source S --quota-grant-fd N [--protocol-version 1.0] [--executable EXE]",
	example   = `noko ai subscription-usage --profile-dir "$ROOT" --profile blue --vendor muse-acp --source allowance --quota-grant-fd 3`,
	effect_in = "reads profile and local files and launches one authorized bridge",
	condition = "--quota-grant-fd N (3..2147483647) requires a matching inherited private pipe grant. For isolated service mode see noko serve --help --quota",
	offline   = "noko ai subscription-usage --help",
	limit     = "grant 65536 bytes in 1000 ms, attempt up to 10000 ms subject to earlier deadlines, max age 300000 ms, sample 4096 bytes, value 8192 bytes, output 1000 ms",
}

query_count :: proc "contextless" () -> int {
	return 1
}

// All successful lookups return a value whose strings have program lifetime.
query_at :: proc "contextless" (i: int) -> (Query_Entry, bool) {
	if i != 0 {return {}, false}
	return SUBSCRIPTION_USAGE, true
}

query_by_id :: proc "contextless" (key: Query_ID) -> (Query_Entry, bool) {
	if key != .Subscription_Usage {return {}, false}
	return SUBSCRIPTION_USAGE, true
}

query_lookup :: proc "contextless" (id: string) -> (Query_Entry, bool) {
	if id != SUBSCRIPTION_USAGE.id {return {}, false}
	return SUBSCRIPTION_USAGE, true
}

@(private = "file")
write_query :: proc "contextless" (w: ^Writer, entry: Query_Entry, heading: string) {
	put(w, heading)
	put(w, "  ")
	put(w, entry.id)
	put(w, "  ")
	put(w, entry.label)
	put(w, "\n")
	field(w, "syntax:  ", entry.syntax)
	field(w, "example: ", entry.example)
	field(w, "effect:  ", entry.effect_in)
	field(w, "auth:    ", entry.condition)
	field(w, "offline: ", entry.offline)
	field(w, "limit:   ", entry.limit)
}

@(private = "file")
render_query_entry :: proc "contextless" (entry: Query_Entry, heading: string, storage: []u8) -> ([]u8, bool) {
	size := Writer{}
	write_query(&size, entry, heading)
	if size.total > len(storage) {return nil, false}
	writer := Writer{buf = storage}
	write_query(&writer, entry, heading)
	return storage[:writer.total], true
}

// The result borrows storage until reuse. Failure leaves storage untouched.
render_query :: proc "contextless" (key: Query_ID, storage: []u8) -> ([]u8, bool) {
	entry, ok := query_by_id(key)
	if !ok {return nil, false}
	return render_query_entry(entry, "", storage)
}

// The result borrows storage until reuse. Failure leaves storage untouched.
render_queries :: proc "contextless" (storage: []u8) -> ([]u8, bool) {
	return render_query_entry(SUBSCRIPTION_USAGE, "Subscription queries:\n", storage)
}
