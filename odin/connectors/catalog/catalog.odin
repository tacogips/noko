// Pure connector catalog. Immutable, versioned descriptors of the local document
// operations plus a pure resolver that turns typed arguments into a bounded plan or a
// precise refusal. No filesystem, process, environment, host or vendor imports; the only
// project import is the pure anydoc package. A descriptor or a plan conveys no authority:
// the host separately lends one pinned private directory.
package connector_catalog

import anydoc "../../anydoc"

// Seeded defects for the negative controls in tests/documentcli/check.py. Empty in
// every real build.
MUTANT :: #config(CATALOG_MUTANT, "")

VERSION :: u32(1)
ID_DETECT :: "noko.document.detect"
ID_CONVERT :: "noko.document.convert"

Request_Tag :: enum u8 {
	None,
	Detect_Request,
	Convert_Request,
}

Result_Tag :: enum u8 {
	None,
	Classification,
	Markdown,
}

Delivery :: enum u8 {
	Synchronous,
	Streaming,
}

Effect :: enum u8 {
	Reads_Local,
	Writes_Local,
	Launches,
	Network,
}
Effects :: bit_set[Effect;u8]

Scope :: enum u8 {
	Read_Private_Directory,
	Write_Private_Directory,
	Network,
}
Scopes :: bit_set[Scope;u8]

Platform :: enum u8 {
	Darwin,
	Linux,
	Windows,
}
Platforms :: bit_set[Platform;u8]

Descriptor :: struct {
	id:             string,
	version:        u32,
	verb:           string,
	op:             anydoc.Operation,
	request:        Request_Tag,
	result:         Result_Tag,
	delivery:       Delivery,
	effect:         Effects,
	scopes:         Scopes,
	platforms:      Platforms,
	default_limits: anydoc.Limits,
	ceiling_limits: anydoc.Limits,
	label:          string,
	syntax:         string,
	example:        string,
	effect_in:      string,
	authorization:  string,
	offline:        string,
	limit:          string,
}

@(private, rodata)
TABLE := [?]Descriptor {
	{
		id = ID_DETECT, version = VERSION, verb = "detect", op = .Detect,
		request = .Detect_Request, result = .Classification, delivery = .Synchronous,
		effect = {.Reads_Local}, scopes = {.Read_Private_Directory}, platforms = {.Darwin},
		default_limits = anydoc.DEFAULT_LIMITS, ceiling_limits = anydoc.CEILING_LIMITS,
		label = "classify local CSV, text, Markdown, RTF, PDF, EPUB and Office documents without converting",
		syntax = "noko document detect --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--output json]",
		example = `noko document detect --authorize-read --directory "$DIR" --file report.csv --file notes.pdf`,
		effect_in = "reads a bounded prefix of each LEAF inside DIR but an eligible size-capped EPUB is read in full to index it, never converts or follows links",
		authorization = "--authorize-read asserts DIR is an absolute private (0700) local directory in your exclusive custody",
		offline = "itself; noko document detect --help",
		limit = "1 to 10 distinct LEAF names per call, results are classifications only",
	},
	{
		id = ID_CONVERT, version = VERSION, verb = "convert", op = .Convert,
		request = .Convert_Request, result = .Markdown, delivery = .Synchronous,
		effect = {.Reads_Local}, scopes = {.Read_Private_Directory}, platforms = {.Darwin},
		default_limits = anydoc.DEFAULT_LIMITS, ceiling_limits = anydoc.CEILING_LIMITS,
		label = "convert local CSV, text, Markdown, RTF, PDF text, EPUB and Office documents to untrusted Markdown",
		syntax = "noko document convert --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--max-output-kib N] [--output json]",
		example = `noko document convert --authorize-read --directory "$DIR" --file report.csv --policy continue`,
		effect_in = "reads each LEAF inside DIR (an eligible size-capped EPUB is read in full) and prints bounded Markdown as untrusted data, never executes it",
		authorization = "--authorize-read asserts DIR is an absolute private (0700) local directory in your exclusive custody",
		offline = `noko document detect --authorize-read --directory "$DIR" --file report.csv; noko document convert --help`,
		limit = "1 to 10 distinct LEAF names per call, 8 MB total output; binary XLS, other archives and OCR are refused",
	},
}

// Number of shipped descriptors.
count :: proc "contextless" () -> int {
	return len(TABLE)
}

// Descriptor by position, by value. ok is false for any index out of range.
at :: proc "contextless" (index: int) -> (d: Descriptor, ok: bool) {
	if index < 0 || index >= len(TABLE) {return {}, false}
	return TABLE[index], true
}

// Exact, byte-for-byte match of the ID at the shipped version. Case variants,
// prefixes and unknown versions miss.
lookup :: proc "contextless" (id: string, version: u32) -> (d: Descriptor, ok: bool) {
	for i in 0 ..< len(TABLE) {
		if TABLE[i].id == id && TABLE[i].version == version {return TABLE[i], true}
	}
	return {}, false
}

Table_Error :: enum u8 {
	None,
	Empty,
	Bad_Id,
	Duplicate_Id,
	Bad_Version,
	Bad_Verb,
	Duplicate_Verb,
	Route_Mismatch,
	Bad_Tag,
	Shared_Tag,
	Bad_Limits,
	Bad_Delivery,
	Bad_Platform,
	Bad_Effect,
	Bad_Scope,
	Not_Shipped,
	Bad_Usage,
	Missing_Route,
}

ID_PREFIX :: "noko.document."

// Whole-table validation, run before any selection.
validate :: proc (table: []Descriptor) -> Table_Error {
	if len(table) == 0 {return .Empty}
	seen_detect, seen_convert := false, false
	for d, i in table {
		if len(d.id) <= len(ID_PREFIX) || d.id[:len(ID_PREFIX)] != ID_PREFIX {return .Bad_Id}
		if d.version == 0 {return .Bad_Version}
		for j in 0 ..< i {
			if table[j].id == d.id {return .Duplicate_Id}
			if table[j].verb == d.verb {return .Duplicate_Verb}
		}
		if len(d.verb) == 0 || d.id[len(ID_PREFIX):] != d.verb {return .Bad_Verb}
		switch d.op {
		case .Detect:
			if d.verb != "detect" || seen_detect {return .Route_Mismatch}
			seen_detect = true
			if d.request != .Detect_Request || d.result != .Classification {return .Bad_Tag}
		case .Convert:
			if d.verb != "convert" || seen_convert {return .Route_Mismatch}
			seen_convert = true
			if d.request != .Convert_Request || d.result != .Markdown {return .Bad_Tag}
		case:
			return .Route_Mismatch
		}
		for j in 0 ..< i {
			if table[j].request == d.request || table[j].result == d.result {return .Shared_Tag}
		}
		if d.delivery != .Synchronous {return .Bad_Delivery}
		if d.platforms == {} {return .Bad_Platform}
		if d.effect == {} || .Launches in d.effect {return .Bad_Effect}
		// Effects and scopes must agree one for one.
		if (.Reads_Local in d.effect) != (.Read_Private_Directory in d.scopes) ||
		   (.Writes_Local in d.effect) != (.Write_Private_Directory in d.scopes) ||
		   (.Network in d.effect) != (.Network in d.scopes) {return .Bad_Scope}
		if d.effect != {.Reads_Local} {return .Not_Shipped}
		if !anydoc.limits_ok(d.default_limits) || !anydoc.limits_ok(d.ceiling_limits) || !limits_within(d.default_limits, d.ceiling_limits) {return .Bad_Limits}
		if len(d.label) == 0 || len(d.syntax) == 0 || len(d.example) == 0 || len(d.effect_in) == 0 ||
		   len(d.authorization) == 0 || len(d.offline) == 0 || len(d.limit) == 0 {return .Bad_Usage}
	}
	if !seen_detect || !seen_convert {return .Missing_Route}
	return .None
}

@(private)
limits_within :: proc (a, c: anydoc.Limits) -> bool {
	return a.documents <= c.documents && a.input_bytes <= c.input_bytes && a.markdown_bytes <= c.markdown_bytes &&
		a.batch_input_bytes <= c.batch_input_bytes && a.batch_output_bytes <= c.batch_output_bytes &&
		a.work <= c.work && a.reads <= c.reads
}

// Typed argument fields. Anything outside the named set, and Unknown itself, refuses.
Field :: enum u8 {
	Unknown,
	Policy, // number: anydoc.Policy
	Max_Input_Kib, // number: KiB
	Max_Output_Kib, // number: KiB, convert only
	Output, // number: 0 is json
	File, // text: leaf name, repeatable, ordered
	Converter, // overrides, always refused
	Url,
	Provider,
	Environment,
	Shell,
}

Arg :: struct {
	field:  Field,
	text:   string,
	number: u64,
}

Refusal :: enum u8 {
	None,
	Bad_Table,
	Unknown_Id,
	Unsupported_Version,
	Tag_Mismatch,
	Platform_Unavailable,
	Scope_Mismatch,
	No_Grant,
	Unknown_Field,
	Duplicate_Field,
	Override,
	Wrong_Operation,
	Bad_Value,
	Batch_Length,
	Rejected, // anydoc.admit refused; see Resolution.reject
}

// Facts the host asserts. `granted` is exactly the scopes the caller explicitly lent.
Environment_Facts :: struct {
	platform: Platform,
	granted:  Scopes,
}

// A bounded plan. `request.names` borrows the caller's storage and the plan conveys
// no authority and no path.
Plan :: struct {
	id:      string,
	version: u32,
	request: Request_Tag,
	result:  Result_Tag,
	op:      anydoc.Operation,
	scopes:  Scopes,
	batch:   anydoc.Request,
}

Resolution :: struct {
	refusal: Refusal,
	reject:  anydoc.Reject,
	plan:    Plan,
}

BYTES_PER_KIB :: u64(1024)

// The `Output` argument value for JSON, the only format.
OUTPUT_JSON :: u64(0)

// Largest KiB count whose byte value stays within a ceiling, checked before multiplying.
kib_ceiling :: proc "contextless" (ceiling_bytes: u64) -> u64 {
	if MUTANT == "kib_off_by_one" {return ceiling_bytes / BYTES_PER_KIB + 1}
	return ceiling_bytes / BYTES_PER_KIB
}

// Resolve against the shipped table.
resolve :: proc(id: string, version: u32, request: Request_Tag, result: Result_Tag, args: []Arg, env: Environment_Facts, storage: []string) -> Resolution {
	return resolve_table(TABLE[:], id, version, request, result, args, env, storage)
}

// Check order: table, ID, version, tag agreement, platform, scope, grant, then fields
// and anydoc.admit. Every refusal precedes any filesystem effect.
@(private)
resolve_table :: proc(table: []Descriptor, id: string, version: u32, request: Request_Tag, result: Result_Tag, args: []Arg, env: Environment_Facts, storage: []string) -> Resolution {
	if validate(table) != .None {return {refusal = .Bad_Table}}
	index := -1
	for d, i in table {
		if d.id == id {
			index = i
			break
		}
	}
	if index < 0 {return {refusal = .Unknown_Id}}
	d := table[index]
	if d.version != version {return {refusal = .Unsupported_Version}}
	if d.request != request || d.result != result {return {refusal = .Tag_Mismatch}}
	if env.platform not_in d.platforms {return {refusal = .Platform_Unavailable}}
	// The caller may lend exactly the descriptor's scopes and nothing wider.
	if env.granted - d.scopes != {} {return {refusal = .Scope_Mismatch}}
	if MUTANT != "grant_bypass" && d.scopes - env.granted != {} {return {refusal = .No_Grant}}

	batch := anydoc.Request {
		operation = d.op,
		policy    = .Stop,
		limits    = d.default_limits,
	}
	seen: [Field]bool
	files := 0
	for a in args {
		switch a.field {
		case .Unknown:
			return {refusal = .Unknown_Field}
		case .Converter, .Url, .Provider, .Environment, .Shell:
			return {refusal = .Override}
		case .File:
			files += 1
		case .Policy, .Max_Input_Kib, .Max_Output_Kib, .Output:
			if seen[a.field] {return {refusal = .Duplicate_Field}}
			seen[a.field] = true
		case:
			return {refusal = .Unknown_Field}
		}
	}
	if files == 0 || files > len(storage) || u64(files) > d.ceiling_limits.documents {return {refusal = .Batch_Length}}
	if seen[.Max_Output_Kib] && d.op != .Convert {return {refusal = .Wrong_Operation}}
	n := 0
	for a in args {
		switch a.field {
		case .File:
			storage[n] = a.text
			n += 1
		case .Policy:
			if a.number > u64(anydoc.Policy.Continue) {return {refusal = .Bad_Value}}
			batch.policy = anydoc.Policy(a.number)
		case .Output:
			if a.number != OUTPUT_JSON {return {refusal = .Bad_Value}}
		case .Max_Input_Kib:
			if a.number < 1 || a.number > kib_ceiling(d.ceiling_limits.input_bytes) {return {refusal = .Bad_Value}}
			batch.limits.input_bytes = a.number * BYTES_PER_KIB
		case .Max_Output_Kib:
			if a.number < 1 || a.number > kib_ceiling(d.ceiling_limits.markdown_bytes) {return {refusal = .Bad_Value}}
			batch.limits.markdown_bytes = a.number * BYTES_PER_KIB
		case .Unknown, .Converter, .Url, .Provider, .Environment, .Shell:
		}
	}
	batch.names = storage[:n]
	if r := anydoc.admit(&batch, true); r != .None {return {refusal = .Rejected, reject = r}}
	return {plan = Plan{id = d.id, version = d.version, request = d.request, result = d.result, op = d.op, scopes = d.scopes, batch = batch}}
}
