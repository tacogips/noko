package main

// An independent consumer of odin/connectors/host and odin/connectors/catalog, as an
// external workflow or GraphQL host would be: public API only, expectations written here
// and never read from the packages. Exits 0 and prints one line on success. Any failure
// prints the reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import "core:strings"
import catalog "../../../odin/connectors/catalog"
import host "../../../odin/connectors/host"

failed := false

expect :: proc(cond: bool, what: string, args: ..any) {
	if !cond {
		failed = true
		fmt.eprintf("connector host consumer: ")
		fmt.eprintfln(what, ..args)
	}
}

Capture :: struct {
	out, err: strings.Builder,
}

sink_of :: proc(c: ^Capture) -> host.Sink {
	return host.Sink {
		ctx = c,
		write_out = proc(ctx: rawptr, data: []u8) -> bool {
			strings.write_bytes(&(^Capture)(ctx).out, data)
			return true
		},
		write_err = proc(ctx: rawptr, data: []u8) -> bool {
			strings.write_bytes(&(^Capture)(ctx).err, data)
			return true
		},
	}
}

main :: proc() {
	// Registrations: six closed rows, the PDF row a typed variant of its own.
	expect(catalog.REG_COUNT == 6, "registration count %d", catalog.REG_COUNT)
	table := catalog.registration_table()
	expect(catalog.registration_validate(table[:]) == .None, "table must validate")
	want_ids := [3]string{"noko.document.detect", "noko.document.convert", "noko.pdf.info"}
	for id, i in want_ids {
		for release in u32(1) ..= 2 {
			r, ok := catalog.registration_lookup(id, release)
			expect(ok && r.id == id && r.release == release, "missing %s %d", id, release)
			expect(r.effect == {.Reads_Local} && r.scopes == {.Read_Private_Directory}, "%s effect or scope", id)
			expect(r.input_ceiling == (500_000 if release == 1 else 1_000_000), "%s %d input ceiling %d", id, release, r.input_ceiling)
		}
		_, ok := catalog.registration_lookup(id, 3)
		expect(!ok, "%s release 3", id)
		_ = i
	}
	pdf, _ := catalog.registration_lookup("noko.pdf.info", 1)
	expect(pdf.request == .Info_Request && pdf.result == .Pdf_Info && pdf.handler == .Pdf_Info, "pdf variant")
	_, is_doc := catalog.lookup("noko.pdf.info", catalog.VERSION)
	expect(!is_doc, "PDF info must not be an Anydoc descriptor")
	expect(catalog.count() == 2, "document catalog count %d", catalog.count())

	// The pure lifecycle through the public decisions.
	pin: host.Digest
	pin[0] = 1
	store: host.Digest
	store[0] = 2
	target: host.Digest
	target[0] = 3
	slot := host.Slot{route = 2}
	slot, _ = host.apply(slot, host.Change_Request{kind = .Install, release = 1, new_pin = pin, linked_pin = pin})
	expect(slot.state == .Inactive && slot.generation == 1, "install")
	g := host.Grant{owner = 501, store = store, expiry = 200, target = target, input_cap = 10, output_cap = 10}
	slot, _ = host.apply(slot, host.Change_Request{kind = .Activate, expected_generation = 1, expected_pin = pin, grant = g, ceilings = {10, 10}, now = 100})
	expect(slot.state == .Active && slot.grant.generation == 2, "activate binds the resulting generation")
	req := host.Request{owner = 501, store = store, route = 2, release = 1, pin = pin, generation = 2, target = target, input_size = 5, input_cap = 10, output_cap = 10, now = 199}
	expect(host.admit(slot, {10, 10}, req) == .None, "positive admission")
	late := req
	late.now = 200
	expect(host.admit(slot, {10, 10}, late) == .Expired, "equal expiry is expired")
	copied := req
	copied.store[0] = 9
	expect(host.admit(slot, {10, 10}, copied) == .Wrong_Store, "copied grant across stores")
	slot, _ = host.apply(slot, host.Change_Request{kind = .Revoke, expected_generation = 2, expected_pin = pin})
	expect(host.admit(slot, {10, 10}, req) == .Not_Active, "revoked slot admits nothing")

	// The shipped front end: help and list need no store and no filesystem.
	c: Capture
	defer {
		strings.builder_destroy(&c.out)
		strings.builder_destroy(&c.err)
	}
	env := host.real_env(context.allocator)
	code := host.execute([]string{"list"}, sink_of(&c), env)
	list := strings.to_string(c.out)
	expect(code == 0 && strings.has_prefix(list, `{"schema":"noko.connector.list/1"`), "list: %d %s", code, list)
	for id in want_ids {expect(strings.contains(list, id), "list lacks %s", id)}
	expect(!strings.contains(list, "gmail") && !strings.contains(list, "provider"), "list must not advertise providers")
	strings.builder_reset(&c.out)
	code = host.execute([]string{"--help"}, sink_of(&c), env)
	expect(code == 0 && strings.contains(strings.to_string(c.out), "noko connector"), "help")
	strings.builder_reset(&c.out)
	for bad in ([][]string{{"bogus"}, {"list", "extra"}, {"create"}, {"invoke", "--store", "/x"}, {"activate", "--authorize-read"}}) {
		code = host.execute(bad, sink_of(&c), env)
		expect(code == 2 && strings.to_string(c.out) == "", "refusal %v exit %d", bad, code)
	}
	if failed {os.exit(1)}
	fmt.println("connector host consumer ok")
}
