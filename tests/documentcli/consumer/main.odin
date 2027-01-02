package main

// An independent consumer of odin/connectors/catalog, as an external workflow or GraphQL
// host would be: public API only, expectations written here and never read from the
// package. Exits 0 and prints one line on success; any failure prints the reason to
// stderr and exits 1.

import "core:fmt"
import "core:os"
import "core:strings"
import anydoc "../../../odin/anydoc"
import catalog "../../../odin/connectors/catalog"

failed := false

expect :: proc(cond: bool, what: string, args: ..any) {
	if !cond {
		failed = true
		fmt.eprintf("catalog consumer: ")
		fmt.eprintfln(what, ..args)
	}
}

Want :: struct {
	id, verb: string,
	op:       anydoc.Operation,
	request:  catalog.Request_Tag,
	result:   catalog.Result_Tag,
}

WANT :: [?]Want {
	{"noko.document.detect", "detect", .Detect, .Detect_Request, .Classification},
	{"noko.document.convert", "convert", .Convert, .Convert_Request, .Markdown},
}

run :: proc(want: Want, args: []catalog.Arg, env: catalog.Environment_Facts, storage: []string) -> catalog.Resolution {
	return catalog.resolve(want.id, 1, want.request, want.result, args, env, storage)
}

main :: proc() {
	wants := WANT
	expect(catalog.count() == len(wants), "count %d", catalog.count())
	read_env := catalog.Environment_Facts{platform = .Darwin, granted = {.Read_Private_Directory}}
	files := []catalog.Arg{{field = .File, text = "a.csv"}, {field = .File, text = "日本語.txt"}}
	for w, i in wants {
		d, ok := catalog.at(i)
		expect(ok && d.id == w.id && d.verb == w.verb && d.op == w.op, "at(%d) = %q", i, d.id)
		expect(d.version == 1 && d.request == w.request && d.result == w.result, "tags of %q", w.id)
		expect(d.delivery == .Synchronous, "delivery of %q", w.id)
		expect(d.effect == {.Reads_Local} && d.scopes == {.Read_Private_Directory}, "effect or scope of %q", w.id)
		expect(.Darwin in d.platforms && .Windows not_in d.platforms, "platform of %q", w.id)
		expect(d.default_limits.documents == 10 && d.ceiling_limits.documents == 50, "document limits of %q", w.id)
		expect(d.ceiling_limits.input_bytes == 256_000_000 && d.ceiling_limits.markdown_bytes == 8_000_000, "ceilings of %q", w.id)
		expect(d.default_limits.input_bytes <= d.ceiling_limits.input_bytes, "default above ceiling")
		expect(len(d.label) > 0 && len(d.syntax) > 0 && len(d.example) > 0 && len(d.effect_in) > 0 && len(d.authorization) > 0 && len(d.offline) > 0, "usage of %q", w.id)
		expect(strings.contains(d.syntax, "--authorize-read") && strings.contains(d.syntax, "--directory"), "syntax of %q", w.id)
		by_id, found := catalog.lookup(w.id, 1)
		expect(found && by_id.syntax == d.syntax, "lookup %q", w.id)
		_, hit := catalog.lookup(w.id, 2)
		expect(!hit, "version 2 of %q resolved", w.id)
		_, hit = catalog.lookup(strings.to_upper(w.id, context.temp_allocator), 1)
		expect(!hit, "upper %q matched", w.id)
		_, hit = catalog.lookup(w.id[:len(w.id) - 1], 1)
		expect(!hit, "prefix of %q matched", w.id)
		for j in 0 ..< i {
			expect(wants[j].id != w.id, "duplicate id %q", w.id)
		}
		// Returned values are copies.
		d.id = "changed"
		d.effect = {.Writes_Local}
		again, _ := catalog.at(i)
		expect(again.id == w.id && again.effect == {.Reads_Local}, "descriptor copy aliased the table")

		storage: [50]string
		r := run(w, files, read_env, storage[:])
		expect(r.refusal == .None, "resolve %q refused %v", w.id, r.refusal)
		expect(r.plan.id == w.id && r.plan.version == 1 && r.plan.request == w.request && r.plan.result == w.result, "plan identity of %q", w.id)
		expect(r.plan.batch.operation == w.op && len(r.plan.batch.names) == 2 && r.plan.batch.names[1] == "日本語.txt", "plan request of %q", w.id)
		expect(r.plan.scopes == {.Read_Private_Directory}, "plan scopes of %q", w.id)
		expect(r.plan.batch.limits == anydoc.DEFAULT_LIMITS && r.plan.batch.overrides == {}, "plan limits of %q", w.id)

		// Refusals, each with its own cause, before any filesystem effect is possible.
		expect(catalog.resolve("noko.document.nope", 1, w.request, w.result, files, read_env, storage[:]).refusal == .Unknown_Id, "unknown id")
		expect(catalog.resolve(w.id, 0, w.request, w.result, files, read_env, storage[:]).refusal == .Unsupported_Version, "version 0")
		expect(catalog.resolve(w.id, 2, w.request, w.result, files, read_env, storage[:]).refusal == .Unsupported_Version, "version 2")
		expect(catalog.resolve(w.id, 1, .None, w.result, files, read_env, storage[:]).refusal == .Tag_Mismatch, "request tag")
		expect(catalog.resolve(w.id, 1, w.request, .None, files, read_env, storage[:]).refusal == .Tag_Mismatch, "result tag")
		expect(catalog.resolve(w.id, 1, w.request, w.result, files, {platform = .Windows, granted = {.Read_Private_Directory}}, storage[:]).refusal == .Platform_Unavailable, "platform")
		expect(catalog.resolve(w.id, 1, w.request, w.result, files, {platform = .Darwin}, storage[:]).refusal == .No_Grant, "absent grant")
		expect(catalog.resolve(w.id, 1, w.request, w.result, files, {platform = .Darwin, granted = {.Network}}, storage[:]).refusal == .Scope_Mismatch, "wrong scope")
		expect(catalog.resolve(w.id, 1, w.request, w.result, nil, read_env, storage[:]).refusal == .Batch_Length, "no files")
		two_policy := []catalog.Arg{files[0], {field = .Policy, number = 0}, {field = .Policy, number = 1}}
		expect(catalog.resolve(w.id, 1, w.request, w.result, two_policy, read_env, storage[:]).refusal == .Duplicate_Field, "duplicate singleton")
		unknown := []catalog.Arg{files[0], {field = .Unknown}}
		expect(catalog.resolve(w.id, 1, w.request, w.result, unknown, read_env, storage[:]).refusal == .Unknown_Field, "unknown field")
		for f in ([]catalog.Field{.Converter, .Url, .Provider, .Environment, .Shell}) {
			over := []catalog.Arg{files[0], {field = f, text = "x"}}
			expect(catalog.resolve(w.id, 1, w.request, w.result, over, read_env, storage[:]).refusal == .Override, "override %v", f)
		}
		dup := []catalog.Arg{{field = .File, text = "a"}, {field = .File, text = "a"}}
		dr := run(w, dup, read_env, storage[:])
		expect(dr.refusal == .Rejected && dr.reject == .Duplicate_Name, "duplicate name: %v/%v", dr.refusal, dr.reject)
		bad := []catalog.Arg{{field = .File, text = "../x"}}
		br := run(w, bad, read_env, storage[:])
		expect(br.refusal == .Rejected && br.reject == .Bad_Name, "bad leaf: %v/%v", br.refusal, br.reject)

		// Batch length around the Anydoc default of 10 and the caller storage.
		many: [dynamic]catalog.Arg
		many.allocator = context.temp_allocator
		leaf := [11]string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k"}
		for n in 0 ..< len(leaf) {
			append(&many, catalog.Arg{field = .File, text = leaf[n]})
		}
		ten := run(w, many[:10], read_env, storage[:])
		expect(ten.refusal == .None && len(ten.plan.batch.names) == 10, "ten files")
		eleven := run(w, many[:], read_env, storage[:])
		expect(eleven.refusal == .Rejected && eleven.reject == .Bad_Count, "eleven files: %v/%v", eleven.refusal, eleven.reject)
		small: [3]string
		short := run(w, many[:5], read_env, small[:])
		expect(short.refusal == .Batch_Length, "storage shorter than the batch")
	}

	// Output cap exists only on the convert route.
	storage: [50]string
	out_cap := []catalog.Arg{files[0], {field = .Max_Output_Kib, number = 5}}
	expect(run(wants[0], out_cap, read_env, storage[:]).refusal == .Wrong_Operation, "detect with an output cap")
	cr := run(wants[1], out_cap, read_env, storage[:])
	expect(cr.refusal == .None && cr.plan.batch.limits.markdown_bytes == 5 * 1024, "convert with an output cap")

	if failed {
		os.exit(1)
	}
	fmt.println("catalog consumer ok")
}
