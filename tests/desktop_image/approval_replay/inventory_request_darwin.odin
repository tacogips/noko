#+vet explicit-allocators

package main

import "core:encoding/hex"
import dd "../../../odin/desktopdelivery"

@(private)
Inventory_Request :: struct {
	corpus: Corpus,
	manifest, directory: string,
}

@(private)
inventory_leaf :: proc(leaf: string) -> dd.Error {
	if len(leaf) > MANIFEST_NAME_BYTES do return .Bounds
	if leaf == "" || leaf == "." || leaf == ".." do return .Invalid
	for byte in transmute([]u8)leaf {
		if byte <= 0x20 || byte >= 0x7f || byte == '/' do return .Invalid
	}
	return .None
}

// Args excludes the program name. On success the leaves borrow immutable
// argument bytes and Pin.order borrows the populated prefix of caller storage.
// Keep both alive and unchanged while using the results. A pin mismatch
// clears the prefix populated by this call.
@(private)
inventory_request :: proc(args: []string, order: []Expected) -> (Inventory_Request, Pin, Issue) {
	arguments :: "Arguments"
	if len(args) == 0 do return {}, {}, manifest_issue(.Invalid, arguments, "count")
	switch args[0] {
	case "candidate", "replay":
		return {}, {}, manifest_issue(.Unsupported, "Field_Fixture_Inventory", "command", 0)
	case "inventory":
	case:
		return {}, {}, manifest_issue(.Invalid, arguments, "command", 0)
	}
	if len(args) != 5 do return {}, {}, manifest_issue(.Invalid, arguments, "count")

	corpus: Corpus
	switch args[1] {
	case "directed": corpus = .Directed
	case "continuation": corpus = .Continuation
	case "seeded": corpus = .Seeded
	case: return {}, {}, manifest_issue(.Invalid, arguments, "corpus", 1)
	}

	digest: dd.Digest
	if len(args[2]) != 2 * len(digest) {
		return {}, {}, manifest_issue(.Invalid, arguments, "sha256", 2)
	}
	for digit in transmute([]u8)args[2] {
		if !(digit >= '0' && digit <= '9') && !(digit >= 'a' && digit <= 'f') {
			return {}, {}, manifest_issue(.Invalid, arguments, "sha256", 2)
		}
	}
	if _, ok := hex.decode_into_buffer(transmute([]u8)args[2], digest[:]); !ok {
		return {}, {}, manifest_issue(.Invalid, arguments, "sha256", 2)
	}
	for field, index in ([?]string{"manifest", "directory"}) {
		if err := inventory_leaf(args[3 + index]); err != .None {
			return {}, {}, manifest_issue(err, arguments, field, 3 + index)
		}
	}

	pin, issue := inventory_pin(corpus, order)
	if issue.err != .None {
		if issue.stage != "Manifest_Pin" do issue.stage = "Evidence_Pin"
		return {}, {}, issue
	}
	if digest != pin.manifest {
		for &expected in pin.order do expected = {}
		return {}, {}, manifest_issue(.Pin, "Caller_Pin", "sha256", 2)
	}
	return {corpus, args[3], args[4]}, pin, {}
}
