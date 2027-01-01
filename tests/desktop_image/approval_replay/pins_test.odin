#+test

package main

import "core:fmt"
import "core:mem"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(test)
approval_inventory_pin_binds_reviewed_corpora :: proc(t: ^testing.T) {
	cases := [?]struct {
		corpus: Corpus,
		key, manifest: string,
		limits: Limits,
		first, last: Expected,
	}{
		{
			.Directed,
			"c9dd8852f9a9d46baa52077cd3c44b6be0129fe62bc1b2ce00a2fc94acb5e7ee",
			"4b49206449b074e959f790b90d9d97e0cc178448350934383d457053b4b4f921",
			{1184, 5, 151598, 316587, 708, 72872851, 162512},
			{"iap_control_ordinary_rivalissue_twin_0001_run.itf.json", 6},
			{"iap_rename_internal_internalobserve_unknownnew_1184_run.itf.json", 240},
		},
		{
			.Continuation,
			"33300cc8d6482f7ea0527797123c77dc848bd778670c5f7de75f228278b34de1",
			"d15df60585594f973604fa185b84fb39ec13776a300c7eb1119df4fc2818dc63",
			{60, 5, 7741, 136657, 305, 3571695, 7966},
			{"iap_continuation_restart_witness.itf.json", 25},
			{"iap_internal_retrymove_witness.itf.json", 240},
		},
		{
			.Seeded,
			"bd4e39fbc6f73cb58cc2efd707fc3d42813ba3745b5e50c6d4dc7ae1a9774196",
			"ed9bbf0543157828ed3eadb06f18ed2f9231a4f872113cd317f906820cca9139",
			{1000, 5, 89890, 459550, 1025, 459331356, 1025000},
			{"0.itf.json", 1025},
			{"999.itf.json", 1025},
		},
	}
	for fixture in cases {
		storage: [1185]Expected
		sentinel := Expected{"untouched", 17}
		storage[fixture.limits.count] = sentinel

		allocator := context.allocator
		temp_allocator := context.temp_allocator
		context.allocator = mem.nil_allocator()
		context.temp_allocator = mem.nil_allocator()
		pin, issue := inventory_pin(fixture.corpus, storage[:])
		context.allocator = allocator
		context.temp_allocator = temp_allocator
		if !testing.expect_value(t, issue, Issue{}) {
			continue
		}

		testing.expect_value(t, pin.corpus, fixture.corpus)
		testing.expect_value(t, pin.limits, fixture.limits)
		testing.expect(t, approval_inventory_digest_matches(pin.key, fixture.key))
		testing.expect(t, approval_inventory_digest_matches(pin.manifest, fixture.manifest))
		if !testing.expect_value(t, len(pin.order), fixture.limits.count) {
			continue
		}
		testing.expect(t, raw_data(pin.order) == raw_data(storage[:]))
		testing.expect_value(t, pin.order[0], fixture.first)
		testing.expect_value(t, pin.order[len(pin.order) - 1], fixture.last)
		testing.expect_value(t, storage[len(pin.order)], sentinel)
		testing.expect_value(t, check_manifest(nil, nil, &pin), Issue{.Pin, "Manifest", "manifest_bytes", -1, -1})

		switch pin.corpus {
		case .Directed:
			testing.expect_value(t, pin.order[11], Expected{"iap_control_ordinary_skipsequence_twin_0012_run.itf.json", 13})
		case .Seeded:
			for expected, index in pin.order {
				name_buffer: [32]u8
				name := fmt.bprintf(name_buffer[:], "%d.itf.json", index)
				testing.expect_value(t, expected, Expected{name, 1025})
			}
		case .Continuation, .Invalid:
		}
	}
}

@(private)
approval_inventory_digest_matches :: proc(digest: dd.Digest, expected: string) -> bool {
	hex := "0123456789abcdef"
	for byte, index in digest {
		if expected[2 * index] != hex[byte >> 4] || expected[2 * index + 1] != hex[byte & 0x0f] {
			return false
		}
	}
	return true
}

@(test)
approval_inventory_pin_rejects_invalid_corpus_and_short_storage :: proc(t: ^testing.T) {
	invalid := [?]Corpus{.Invalid, cast(Corpus)99}
	for corpus in invalid {
		pin, issue := inventory_pin(corpus, nil)
		testing.expect_value(t, issue, Issue{.Authority, "Inventory_Pin", "corpus", -1, -1})
		testing.expect_value(t, pin.corpus, Corpus.Invalid)
		testing.expect_value(t, pin.key, dd.Digest{})
		testing.expect_value(t, pin.manifest, dd.Digest{})
		testing.expect_value(t, pin.limits, Limits{})
		testing.expect(t, pin.order == nil)
	}

	storage: [1184]Expected
	cases := [?]struct {corpus: Corpus, count: int}{
		{.Directed, 1184}, {.Continuation, 60}, {.Seeded, 1000},
	}
	for fixture in cases {
		sentinel := Expected{"untouched", 17}
		storage[0] = sentinel
		pin, issue := inventory_pin(fixture.corpus, storage[:fixture.count - 1])
		testing.expect_value(t, issue, Issue{.Allocation, "Inventory_Pin", "order", -1, -1})
		testing.expect_value(t, pin.corpus, Corpus.Invalid)
		testing.expect_value(t, pin.key, dd.Digest{})
		testing.expect_value(t, pin.manifest, dd.Digest{})
		testing.expect_value(t, pin.limits, Limits{})
		testing.expect(t, pin.order == nil)
		testing.expect_value(t, storage[0], sentinel)
	}
}

@(test)
approval_inventory_order_authenticates_bytes_before_parsing :: proc(t: ^testing.T) {
	original := "a.itf.json\t1\nb.itf.json\t2\n"
	digest := dd.digest_bytes(transmute([]u8)original)
	sentinel := Expected{"untouched", 17}
	order := [2]Expected{sentinel, sentinel}
	testing.expect_value(t, bind_inventory_order(original[:len(original) - 1], len(original), digest, order[:]),
		Issue{.Pin, "Inventory_Order", "order_bytes", -1, -1})
	corruptions := [?]string{
		"b.itf.json\t2\na.itf.json\t1\n", // Swap while preserving aggregate bounds.
		"a.itf.json\t2\nb.itf.json\t1\n", // Change individual counts while preserving aggregate bounds.
		"a.itf.json\t1\na.itf.json\t2\n", // Duplicate a valid leaf.
		"A.itf.json\t1\nb.itf.json\t2\n", // Corrupt syntax without changing length.
	}
	for changed in corruptions {
		testing.expect_value(t, len(changed), len(original))
		testing.expect_value(t, bind_inventory_order(changed, len(original), digest, order[:]),
			Issue{.Pin, "Inventory_Order", "sha256", -1, -1})
	}
	testing.expect_value(t, order[0], sentinel)
	testing.expect_value(t, order[1], sentinel)
}

@(test)
approval_inventory_order_rejects_malformed_literals_and_clears_prefix :: proc(t: ^testing.T) {
	first :: "a.itf.json\t1\n"
	sentinel := Expected{"untouched", 17}
	cases := [?]struct {
		suffix: string,
		err: dd.Error,
		field: string,
		entry, written: int,
	}{
		{"", .Membership, "count", 1, 1},
		{"b.itf.json\t2\nextra.itf.json\t3\n", .Membership, "count", 2, 2},
		{"b.itf.json\t2", .Invalid, "line", 1, 1},
		{"b.itf.json 2\n", .Invalid, "line", 1, 1},
		{"\n", .Invalid, "line", 1, 1},
		{"../b.itf.json\t2\n", .Invalid, "name", 1, 1},
		{"B.itf.json\t2\n", .Invalid, "name", 1, 1},
		{"b.itf.json\t2\r\n", .Invalid, "rows", 1, 1},
		{"b.itf.json\t2\textra\n", .Invalid, "rows", 1, 1},
		{"b.itf.json\t02\n", .Invalid, "rows", 1, 1},
		{"b.itf.json\t0\n", .Invalid, "rows", 1, 1},
		{"b.itf.json\t18446744073709551616\n", .Bounds, "rows", 1, 1},
	}
	for fixture in cases {
		buffer: [128]u8
		data := fmt.bprintf(buffer[:], "%s%s", first, fixture.suffix)
		digest := dd.digest_bytes(transmute([]u8)data)
		order := [2]Expected{sentinel, sentinel}
		testing.expect_value(t, bind_inventory_order(data, len(data), digest, order[:]),
			Issue{fixture.err, "Inventory_Order", fixture.field, fixture.entry, -1})
		for item, index in order {
			expected := Expected{} if index < fixture.written else sentinel
			testing.expect_value(t, item, expected)
		}
	}
}
