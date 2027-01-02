#+test

package main

import "core:mem"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private)
REQUEST_DIRECTED_SHA256 :: "4b49206449b074e959f790b90d9d97e0cc178448350934383d457053b4b4f921"
@(private)
REQUEST_CONTINUATION_SHA256 :: "d15df60585594f973604fa185b84fb39ec13776a300c7eb1119df4fc2818dc63"
@(private)
REQUEST_SEEDED_SHA256 :: "ed9bbf0543157828ed3eadb06f18ed2f9231a4f872113cd317f906820cca9139"

@(test)
approval_inventory_request_borrows_approved_order_and_exact_leaves :: proc(t: ^testing.T) {
	cases := [?]struct {
		corpus: Corpus,
		word, digest: string,
		count: int,
		first, last: Expected,
	}{
		{.Directed, "directed", REQUEST_DIRECTED_SHA256, 1184,
			{"iap_control_ordinary_rivalissue_twin_0001_run.itf.json", 6},
			{"iap_rename_internal_internalobserve_unknownnew_1184_run.itf.json", 240}},
		{.Continuation, "continuation", REQUEST_CONTINUATION_SHA256, 60,
			{"iap_continuation_restart_witness.itf.json", 25},
			{"iap_internal_retrymove_witness.itf.json", 240}},
		{.Seeded, "seeded", REQUEST_SEEDED_SHA256, 1000,
			{"0.itf.json", 1025}, {"999.itf.json", 1025}},
	}
	manifest_bytes: [255]u8
	for &byte in manifest_bytes do byte = '~'
	copy(manifest_bytes[:], "MANIFEST")
	directory_bytes := [?]u8{'D'}
	for fixture in cases {
		args := [5]string{
			"inventory", fixture.word, fixture.digest,
			string(manifest_bytes[:]), string(directory_bytes[:]),
		}
		storage: [1185]Expected
		sentinel := Expected{"untouched", 17}
		storage[fixture.count] = sentinel

		allocator := context.allocator
		temp_allocator := context.temp_allocator
		context.allocator = mem.nil_allocator()
		context.temp_allocator = mem.nil_allocator()
		request, pin, issue := inventory_request(args[:], storage[:fixture.count + 1])
		context.allocator = allocator
		context.temp_allocator = temp_allocator

		if !testing.expect_value(t, issue, Issue{}) {
			continue
		}
		testing.expect_value(t, request, Inventory_Request{fixture.corpus, args[3], args[4]})
		testing.expect(t, raw_data(request.manifest) == raw_data(args[3]))
		testing.expect(t, raw_data(request.directory) == raw_data(args[4]))
		testing.expect_value(t, pin.corpus, fixture.corpus)
		testing.expect(t, approval_inventory_digest_matches(pin.manifest, fixture.digest))
		if !testing.expect_value(t, len(pin.order), fixture.count) {
			continue
		}
		testing.expect(t, raw_data(pin.order) == raw_data(storage[:]))
		testing.expect_value(t, pin.order[0], fixture.first)
		testing.expect_value(t, pin.order[fixture.count - 1], fixture.last)
		testing.expect_value(t, storage[fixture.count], sentinel)
	}
}

@(private)
expect_inventory_request_refusal :: proc(t: ^testing.T, args: []string, order: []Expected, want: Issue) {
	request, pin, issue := inventory_request(args, order)
	testing.expect_value(t, issue, want)
	testing.expect_value(t, request, Inventory_Request{})
	testing.expect_value(t, pin.corpus, Corpus.Invalid)
	testing.expect_value(t, pin.manifest, dd.Digest{})
	testing.expect_value(t, pin.key, dd.Digest{})
	testing.expect_value(t, pin.limits, Limits{})
	testing.expect(t, pin.order == nil)
}

@(test)
approval_inventory_request_rejects_non_inventory_and_wrong_arity :: proc(t: ^testing.T) {
	expect_inventory_request_refusal(t, nil, nil, {.Invalid, "Arguments", "count", -1, -1})
	args := [?]string{"inventory", "directed", REQUEST_DIRECTED_SHA256, "manifest.tsv", "traces", "--pin"}
	for count in ([?]int{1, 2, 3, 4, 6}) {
		expect_inventory_request_refusal(t, args[:count], nil, {.Invalid, "Arguments", "count", -1, -1})
	}
	for word in ([?]string{"", "Inventory", "inventory ", "CANDIDATE", "replay\x00"}) {
		args[0] = word
		expect_inventory_request_refusal(t, args[:5], nil, {.Invalid, "Arguments", "command", 0, -1})
	}
	for word in ([?]string{"candidate", "replay"}) {
		args[0] = word
		for count in ([?]int{1, 5}) {
			expect_inventory_request_refusal(t, args[:count], nil,
				{.Unsupported, "Field_Fixture_Inventory", "command", 0, -1})
		}
	}
}

@(test)
approval_inventory_request_classifies_malformed_arguments_before_pin_lookup :: proc(t: ^testing.T) {
	args := [5]string{"inventory", "directed", REQUEST_DIRECTED_SHA256, "manifest.tsv", "traces"}
	storage := [?]Expected{{"untouched", 17}}
	sentinel := storage[0]
	for word in ([?]string{"", "Directed", "CONTINUATION", "seeded ", "directed\x00", "witness"}) {
		args[1] = word
		expect_inventory_request_refusal(t, args[:], storage[:], {.Invalid, "Arguments", "corpus", 1, -1})
		testing.expect_value(t, storage[0], sentinel)
	}
	args[1] = "directed"

	for digest in ([?]string{"", REQUEST_DIRECTED_SHA256[:63], REQUEST_DIRECTED_SHA256 + "0"}) {
		args[2] = digest
		expect_inventory_request_refusal(t, args[:], storage[:], {.Invalid, "Arguments", "sha256", 2, -1})
		testing.expect_value(t, storage[0], sentinel)
	}
	bad_digest: [64]u8
	copy(bad_digest[:], REQUEST_DIRECTED_SHA256)
	for byte in ([?]u8{'B', 'g', ' ', 0x00, 0xff}) {
		bad_digest[63] = byte
		args[2] = string(bad_digest[:])
		expect_inventory_request_refusal(t, args[:], storage[:], {.Invalid, "Arguments", "sha256", 2, -1})
		testing.expect_value(t, storage[0], sentinel)
	}
	args[2] = REQUEST_DIRECTED_SHA256

	oversized: [256]u8
	for &byte in oversized do byte = 'x'
	for field, offset in ([?]string{"manifest", "directory"}) {
		index := 3 + offset
		valid := args[index]
		for leaf in ([?]string{"", ".", "..", "/absolute", "../relative", "nested/file",
			"a b", "a\tb", "a\nb", "a\x00b", "a\x1fb", "a\x7fb", "é"}) {
			args[index] = leaf
			expect_inventory_request_refusal(t, args[:], storage[:], {.Invalid, "Arguments", field, index, -1})
			testing.expect_value(t, storage[0], sentinel)
		}
		args[index] = string(oversized[:])
		expect_inventory_request_refusal(t, args[:], storage[:], {.Bounds, "Arguments", field, index, -1})
		testing.expect_value(t, storage[0], sentinel)
		args[index] = valid
	}
}

@(test)
approval_inventory_request_refuses_wrong_digest_and_unavailable_order :: proc(t: ^testing.T) {
	args := [5]string{"inventory", "continuation", REQUEST_CONTINUATION_SHA256, "manifest.tsv", "traces"}
	storage: [61]Expected
	sentinel := Expected{"untouched", 17}
	for &expected in storage do expected = sentinel
	for count in ([?]int{0, 59}) {
		expect_inventory_request_refusal(t, args[:], storage[:count],
			{.Allocation, "Evidence_Pin", "order", -1, -1})
		for expected in storage do testing.expect_value(t, expected, sentinel)
	}

	args[2] = REQUEST_DIRECTED_SHA256
	expect_inventory_request_refusal(t, args[:], storage[:], {.Pin, "Caller_Pin", "sha256", 2, -1})
	for expected in storage[:60] do testing.expect_value(t, expected, Expected{})
	testing.expect_value(t, storage[60], sentinel)
}
