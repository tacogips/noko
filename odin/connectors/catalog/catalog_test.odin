#+test
package connector_catalog

import "core:strings"
import "core:testing"
import anydoc "../../anydoc"

DARWIN :: Environment_Facts{platform = .Darwin, granted = {.Read_Private_Directory}}

// Test storage; tests run on one thread. Plans borrow it.
@(private)
storage_for_plans: [64]string

// File arguments in order, then extra arguments. Allocated from the test temp arena.
mk :: proc(names: []string, extra: ..Arg) -> []Arg {
	out := make([dynamic]Arg, context.temp_allocator)
	for n in names {append(&out, Arg{field = .File, text = n})}
	append(&out, ..extra)
	return out[:]
}

tags_of :: proc(id: string) -> (Request_Tag, Result_Tag) {
	if id == ID_DETECT {return .Detect_Request, .Classification}
	return .Convert_Request, .Markdown
}

go :: proc(id: string, args: []Arg, env := DARWIN) -> Resolution {
	req, res := tags_of(id)
	return resolve(id, VERSION, req, res, args, env, storage_for_plans[:])
}

@(test)
shipped_table_is_valid_and_ordered :: proc(t: ^testing.T) {
	testing.expect_value(t, validate(TABLE[:]), Table_Error.None)
	want := [?]string{ID_DETECT, ID_CONVERT}
	testing.expect_value(t, count(), len(want))
	for id, i in want {
		d, ok := at(i)
		testing.expect(t, ok)
		testing.expect_value(t, d.id, id)
		by_id, found := lookup(id, VERSION)
		testing.expect(t, found && by_id.verb == d.verb)
		_, miss := lookup(id, VERSION + 1)
		testing.expect(t, !miss)
		_, miss = lookup(strings.to_upper(id, context.temp_allocator), VERSION)
		testing.expect(t, !miss)
		_, miss = lookup(id[:len(id) - 1], VERSION)
		testing.expect(t, !miss)
	}
	_, ok := at(-1)
	testing.expect(t, !ok)
	_, ok = at(count())
	testing.expect(t, !ok)
	// Copies cannot change the table.
	d, _ := at(0)
	d.id = "x"
	again, _ := at(0)
	testing.expect_value(t, again.id, ID_DETECT)
}

@(test)
malformed_tables_are_refused :: proc(t: ^testing.T) {
	good: [2]Descriptor
	good[0], _ = at(0)
	good[1], _ = at(1)
	Case :: struct {
		name: string,
		edit: proc(d: ^[2]Descriptor),
		want: Table_Error,
	}
	cases := [?]Case {
		{"duplicate id", proc(d: ^[2]Descriptor) {d[1].id = d[0].id}, .Duplicate_Id},
		{"duplicate id at another version", proc(d: ^[2]Descriptor) {d[1].id = d[0].id; d[1].version = 2}, .Duplicate_Id},
		{"duplicate verb", proc(d: ^[2]Descriptor) {d[1].verb = d[0].verb}, .Duplicate_Verb},
		{"foreign prefix", proc(d: ^[2]Descriptor) {d[0].id = "noko.pdf.detect"}, .Bad_Id},
		{"zero version", proc(d: ^[2]Descriptor) {d[0].version = 0}, .Bad_Version},
		{"verb differs from id", proc(d: ^[2]Descriptor) {d[0].verb = "convert"}, .Bad_Verb},
		{"route swapped", proc(d: ^[2]Descriptor) {d[0].op = .Convert}, .Route_Mismatch},
		{"missing request tag", proc(d: ^[2]Descriptor) {d[0].request = .None}, .Bad_Tag},
		{"result tag of other route", proc(d: ^[2]Descriptor) {d[0].result = .Markdown}, .Bad_Tag},
		{"request tag of other route", proc(d: ^[2]Descriptor) {d[0].request = .Convert_Request}, .Bad_Tag},
		{"convert with detect tags", proc(d: ^[2]Descriptor) {d[1].request, d[1].result = .Detect_Request, .Classification}, .Bad_Tag},
		{"streaming delivery", proc(d: ^[2]Descriptor) {d[0].delivery = .Streaming}, .Bad_Delivery},
		{"no platform", proc(d: ^[2]Descriptor) {d[0].platforms = {}}, .Bad_Platform},
		{"no effect", proc(d: ^[2]Descriptor) {d[0].effect = {}}, .Bad_Effect},
		{"launch effect", proc(d: ^[2]Descriptor) {d[0].effect = {.Reads_Local, .Launches}}, .Bad_Effect},
		{"read effect without scope", proc(d: ^[2]Descriptor) {d[0].scopes = {}}, .Bad_Scope},
		{"scope without effect", proc(d: ^[2]Descriptor) {d[0].scopes = {.Read_Private_Directory, .Network}}, .Bad_Scope},
		{"write effect not shipped", proc(d: ^[2]Descriptor) {d[0].effect = {.Writes_Local}; d[0].scopes = {.Write_Private_Directory}}, .Not_Shipped},
		{"network effect not shipped", proc(d: ^[2]Descriptor) {d[0].effect = {.Reads_Local, .Network}; d[0].scopes = {.Read_Private_Directory, .Network}}, .Not_Shipped},
		{"zero default limit", proc(d: ^[2]Descriptor) {d[0].default_limits.input_bytes = 0}, .Bad_Limits},
		{"ceiling above anydoc", proc(d: ^[2]Descriptor) {d[0].ceiling_limits.documents += 1}, .Bad_Limits},
		{"default above ceiling", proc(d: ^[2]Descriptor) {d[0].ceiling_limits.documents = 5}, .Bad_Limits},
		{"empty usage", proc(d: ^[2]Descriptor) {d[1].syntax = ""}, .Bad_Usage},
	}
	for c in cases {
		bad_table := good
		c.edit(&bad_table)
		got := validate(bad_table[:])
		testing.expectf(t, got == c.want, "%s: got %v", c.name, got)
		// A malformed table never resolves, even for a request that is fine.
		r := resolve_table(bad_table[:], ID_CONVERT, VERSION, .Convert_Request, .Markdown, mk({"a.csv"}), DARWIN, storage_for_plans[:])
		testing.expectf(t, r.refusal == .Bad_Table, "%s resolved as %v", c.name, r.refusal)
	}
	testing.expect_value(t, validate(nil), Table_Error.Empty)
	testing.expect_value(t, validate(good[:1]), Table_Error.Missing_Route)
	same_tag := good
	same_tag[1].request = .Detect_Request
	testing.expect_value(t, validate(same_tag[:]), Table_Error.Bad_Tag)
}

@(test)
refusals_have_distinct_causes :: proc(t: ^testing.T) {
	a := mk({"a.csv"})
	s := storage_for_plans[:]
	r := resolve("noko.document.other", VERSION, .Convert_Request, .Markdown, a, DARWIN, s)
	testing.expect_value(t, r.refusal, Refusal.Unknown_Id)
	r = resolve(ID_CONVERT, 2, .Convert_Request, .Markdown, a, DARWIN, s)
	testing.expect_value(t, r.refusal, Refusal.Unsupported_Version)
	r = resolve(ID_CONVERT, 0, .Convert_Request, .Markdown, a, DARWIN, s)
	testing.expect_value(t, r.refusal, Refusal.Unsupported_Version)
	r = resolve(ID_CONVERT, VERSION, .Detect_Request, .Markdown, a, DARWIN, s)
	testing.expect_value(t, r.refusal, Refusal.Tag_Mismatch)
	r = resolve(ID_CONVERT, VERSION, .Convert_Request, .Classification, a, DARWIN, s)
	testing.expect_value(t, r.refusal, Refusal.Tag_Mismatch)
	r = resolve(ID_DETECT, VERSION, .None, .None, a, DARWIN, s)
	testing.expect_value(t, r.refusal, Refusal.Tag_Mismatch)
	for p in ([]Platform{.Linux, .Windows}) {
		r = resolve(ID_CONVERT, VERSION, .Convert_Request, .Markdown, a, {platform = p, granted = {.Read_Private_Directory}}, s)
		testing.expect_value(t, r.refusal, Refusal.Platform_Unavailable)
	}
	r = resolve(ID_CONVERT, VERSION, .Convert_Request, .Markdown, a, {platform = .Darwin}, s)
	testing.expect_value(t, r.refusal, Refusal.No_Grant)
	r = resolve(ID_CONVERT, VERSION, .Convert_Request, .Markdown, a, {platform = .Darwin, granted = {.Write_Private_Directory}}, s)
	testing.expect_value(t, r.refusal, Refusal.Scope_Mismatch)
	r = resolve(ID_CONVERT, VERSION, .Convert_Request, .Markdown, a, {platform = .Darwin, granted = {.Read_Private_Directory, .Network}}, s)
	testing.expect_value(t, r.refusal, Refusal.Scope_Mismatch)
	// A refusal carries no plan.
	testing.expect_value(t, r.plan.id, "")
	testing.expect_value(t, len(r.plan.batch.names), 0)
}

@(test)
field_refusals :: proc(t: ^testing.T) {
	r := go(ID_CONVERT, mk({"a.csv"}, Arg{field = .Unknown}))
	testing.expect_value(t, r.refusal, Refusal.Unknown_Field)
	r = go(ID_CONVERT, mk({"a.csv"}, Arg{field = Field(200)}))
	testing.expect_value(t, r.refusal, Refusal.Unknown_Field)
	for f in ([]Field{.Converter, .Url, .Provider, .Environment, .Shell}) {
		r = go(ID_CONVERT, mk({"a.csv"}, Arg{field = f, text = "x"}))
		testing.expectf(t, r.refusal == .Override, "%v", f)
	}
	for f in ([]Field{.Policy, .Max_Input_Kib, .Max_Output_Kib, .Output}) {
		r = go(ID_CONVERT, mk({"a.csv"}, Arg{field = f, number = 1}, Arg{field = f, number = 1}))
		testing.expectf(t, r.refusal == .Duplicate_Field, "%v", f)
	}
	r = go(ID_DETECT, mk({"a.csv"}, Arg{field = .Max_Output_Kib, number = 1}))
	testing.expect_value(t, r.refusal, Refusal.Wrong_Operation)
	r = go(ID_CONVERT, mk({"a.csv"}, Arg{field = .Policy, number = 2}))
	testing.expect_value(t, r.refusal, Refusal.Bad_Value)
	r = go(ID_CONVERT, mk({"a.csv"}, Arg{field = .Output, number = 1}))
	testing.expect_value(t, r.refusal, Refusal.Bad_Value)
	// The first problem in argument order is not masked by a later one.
	r = go(ID_CONVERT, mk({"a.csv"}, Arg{field = .Url}, Arg{field = .Unknown}))
	testing.expect_value(t, r.refusal, Refusal.Override)
}

@(test)
batch_length_and_names :: proc(t: ^testing.T) {
	r := go(ID_CONVERT, nil)
	testing.expect_value(t, r.refusal, Refusal.Batch_Length)
	r = go(ID_CONVERT, mk({}, Arg{field = .Policy, number = 1}))
	testing.expect_value(t, r.refusal, Refusal.Batch_Length)
	ten := []string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j"}
	r = go(ID_CONVERT, mk(ten))
	testing.expect_value(t, r.refusal, Refusal.None)
	testing.expect_value(t, len(r.plan.batch.names), 10)
	r = go(ID_CONVERT, mk({"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k"}))
	testing.expect_value(t, r.refusal, Refusal.Rejected)
	testing.expect_value(t, r.reject, anydoc.Reject.Bad_Count)
	// More names than caller storage is a whole-batch refusal with nothing copied.
	small: [2]string
	r = resolve(ID_CONVERT, VERSION, .Convert_Request, .Markdown, mk({"a", "b", "c"}), DARWIN, small[:])
	testing.expect_value(t, r.refusal, Refusal.Batch_Length)
	testing.expect_value(t, small[0], "")
	// An invalid final leaf invalidates the batch and keeps the Anydoc reason.
	Bad :: struct {
		name: string,
		want: anydoc.Reject,
	}
	bad := [?]Bad{{"a/b", .Bad_Name}, {"..", .Bad_Name}, {"", .Bad_Name}, {"a:b", .Bad_Name}, {"x\x01", .Bad_Name}, {"\xff", .Bad_Name}}
	for b in bad {
		r = go(ID_CONVERT, mk({"ok.csv", b.name}))
		testing.expectf(t, r.refusal == .Rejected && r.reject == b.want, "%q -> %v/%v", b.name, r.refusal, r.reject)
	}
	r = go(ID_CONVERT, mk({"a", "b", "a"}))
	testing.expect_value(t, r.reject, anydoc.Reject.Duplicate_Name)
}

@(test)
plan_identity_and_bounds :: proc(t: ^testing.T) {
	for id in ([]string{ID_DETECT, ID_CONVERT}) {
		r := go(id, mk({"one.csv", "two.rtf"}))
		testing.expect_value(t, r.refusal, Refusal.None)
		d, _ := lookup(id, VERSION)
		testing.expect_value(t, r.plan.id, d.id)
		testing.expect_value(t, r.plan.version, d.version)
		testing.expect_value(t, r.plan.request, d.request)
		testing.expect_value(t, r.plan.result, d.result)
		testing.expect_value(t, r.plan.scopes, d.scopes)
		testing.expect_value(t, r.plan.batch.operation, d.op)
		testing.expect_value(t, r.plan.batch.policy, anydoc.Policy.Stop)
		testing.expect_value(t, r.plan.batch.limits, anydoc.DEFAULT_LIMITS)
		testing.expect_value(t, r.plan.batch.overrides, anydoc.Overrides{})
		testing.expect_value(t, len(r.plan.batch.names), 2)
		testing.expect_value(t, r.plan.batch.names[0], "one.csv")
		testing.expect_value(t, r.plan.batch.names[1], "two.rtf")
	}
	r := go(ID_CONVERT, mk({"a.csv"}, Arg{field = .Policy, number = 1}, Arg{field = .Max_Input_Kib, number = 3}, Arg{field = .Max_Output_Kib, number = 5}))
	testing.expect_value(t, r.refusal, Refusal.None)
	testing.expect_value(t, r.plan.batch.policy, anydoc.Policy.Continue)
	testing.expect_value(t, r.plan.batch.limits.input_bytes, u64(3 * 1024))
	testing.expect_value(t, r.plan.batch.limits.markdown_bytes, u64(5 * 1024))
	testing.expect_value(t, r.plan.batch.limits.batch_output_bytes, anydoc.DEFAULT_LIMITS.batch_output_bytes)
}

// Shared vectors: each line is evaluated through the real resolver.
VECTORS :: #load("proofs/vectors.txt", string)

@(test)
boundary_vectors :: proc(t: ^testing.T) {
	seen := 0
	lines := VECTORS
	for line in strings.split_lines_iterator(&lines) {
		l := strings.trim_space(line)
		if len(l) == 0 || l[0] == '#' {continue}
		f := strings.fields(l, context.temp_allocator)
		if !testing.expectf(t, len(f) == 4 && f[0] == "kib", "bad vector %q", l) {continue}
		n, ok := parse_u64(f[2])
		testing.expectf(t, ok, "bad number in %q", l)
		field := Field.Max_Input_Kib if f[1] == "input" else Field.Max_Output_Kib
		r := go(ID_CONVERT, mk({"a.csv"}, Arg{field = field, number = n}))
		testing.expectf(t, (r.refusal == .None) == (f[3] == "true"), "vector %q -> %v", l, r.refusal)
		if r.refusal != .None {testing.expectf(t, r.refusal == .Bad_Value, "vector %q refused as %v", l, r.refusal)}
		seen += 1
	}
	testing.expect(t, seen >= 10)
}

parse_u64 :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 {return 0, false}
	for c in s {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}
