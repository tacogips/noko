#+vet explicit-allocators

package main

import "core:fmt"
import "core:reflect"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

// Original Q identities from the independently reviewed q-pins/evidence.json.
// The consumer revision is supplied separately by the eventual entry point.
@(private = "file")
APPROVAL_Q_MODEL_SHA256 :: "ee03d7c4c1a7827beb266ac384b6be58180f797d04f1ac42ccea50bb317724f3"
@(private = "file")
APPROVAL_Q_MODEL_REVISION :: "70305988e3c4d45fa1c2d9d22dbab5410f2100b8"
@(private = "file")
APPROVAL_Q_RAVEN_REVISION :: "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"

@(private)
inventory_exit :: proc(result: Result) -> int {
	if result.cleanup != {} {
		return 3
	}
	if result.first == {} {
		return 0 if result.matched else 3
	}

	switch result.first.stage {
	case "Manifest_Pin", "Evidence_Pin", "Inventory_Pin", "Inventory_Order":
		return 3
	}
	#partial switch result.first.err {
	case .None, .Authority, .IO, .Allocation, .Unsupported, .Timeout, .Cancelled:
		return 3
	case .Invalid, .Bounds, .Version, .Metadata, .Icon, .Image, .Record, .Pin,
	     .Membership, .Identity, .Stale, .Busy, .Recovery_Required:
		return 2 // Includes the caller digest mismatch. Exit 1 is reserved.
	}
	return 3
}

@(private = "file")
INVENTORY_REPORT_FORMAT :: `{{"scope":"passive retained Q input inventory",` +
	`"accepted":false,"inventoryMatched":%v,"exit":%d,"corpus":%s,` +
	`"evidence":{{"manifestSha256":%s,"key":%s,"revision":%s,"pinStatus":"%s",` +
	`"modelSha256":"%s","modelRevision":"%s","ravenRevision":"%s"}},` +
	`"approved":{{"entries":%d,"rows":%d,"manifestBytes":%d,"traceBytes":%d,"maxTraceBytes":%d,"maxTraceRows":%d,"maxDepth":%d}},` +
	`"validated":{{"entries":%d,"rows":%d,"manifestBytes":%d,"traceBytes":%d}},` +
	`"first":{{"stage":"%s","index":%d,"indexScope":"%s","row":%d,"field":"%s","error":"%s"}},` +
	`"cleanup":{{"stage":"%s","index":%d,"indexScope":"%s","row":%d,"field":"%s","error":"%s"}},` +
	`"missing":{{"fieldFixtureInventory":true,"nativeComparisons":0,` +
	`"rows":"every row of every trace in the selected corpus needs comparison with independent native observations",` +
	`"fields":["audit and cursor (pc, lane, number, carry, scope)","edge (offer, sample, disposition, output, effect, next)",` +
	`"before and after images, demand, emission, deltas, residuals, defects and raw copies"],` +
	`"owners":["channel, wire and records","engine effects session and launcher finish/bridge",` +
	`"command, supervisor, authenticated peer, wait, private IO and recipient"]}}}}` + "\n"

// Writes a single LF-terminated JSON record to a borrowed descriptor. The
// eventual CLI owns SIGPIPE handling and must exit 3 if this returns false.
// A claimed match with unavailable report identity is written as exit 3 and
// also returns false so inventory_exit(result) cannot turn it into success.
@(private)
inventory_write_report :: proc(fd: posix.FD, pin: ^Pin, result: Result, revision: string) -> bool {
	corpus, manifest, key := "null", "null", "null"
	pin_status := "missing"
	approved: Limits
	manifest_hex, key_hex: [66]u8
	order: [APPROVAL_DIRECTED_COUNT]Expected
	if pin != nil {
		pin_status = "invalid"
		compiled, issue := inventory_pin(pin.corpus, order[:])
		if issue.err == .None && inventory_same_pin(pin, &compiled) {
			corpus = inventory_report_corpus(compiled.corpus)
			manifest = inventory_digest_token(&manifest_hex, compiled.manifest)
			key = inventory_digest_token(&key_hex, compiled.key)
			pin_status = "bound"
			approved = compiled.limits
		}
	}

	revision_token := "null"
	revision_json: [42]u8
	if inventory_commit_hex(revision) {
		revision_json[0], revision_json[41] = '"', '"'
		copy(revision_json[1:41], revision)
		revision_token = string(revision_json[:])
	}

	exit := inventory_exit(result)
	first := result.first
	unreportable_match := exit == 0 && (pin_status != "bound" || revision_token == "null")
	if unreportable_match {
		exit = 3
		if pin_status != "bound" {
			first = manifest_issue(.Authority, "Evidence_Pin", "pin")
		} else {
			first = manifest_issue(.Authority, "Consumer_Revision", "revision")
		}
	} else if result == (Result{}) {
		first = manifest_issue(.Invalid, "Result", "matched")
	}
	first_view, cleanup := inventory_report_issue(first), inventory_report_issue(result.cleanup)
	validated: Limits
	if exit == 0 {
		validated = approved
	}

	buffer: [4096]u8
	wire := fmt.bprintf(buffer[:], INVENTORY_REPORT_FORMAT,
		exit == 0, exit, corpus,
		manifest, key, revision_token, pin_status,
		APPROVAL_Q_MODEL_SHA256, APPROVAL_Q_MODEL_REVISION, APPROVAL_Q_RAVEN_REVISION,
		approved.count, approved.rows, approved.manifest_bytes, approved.bytes,
		approved.trace_bytes, approved.trace_rows, approved.depth,
		validated.count, validated.rows, validated.manifest_bytes, validated.bytes,
		first_view.stage, first_view.entry, first_view.scope, first_view.row, first_view.field, first_view.error,
		cleanup.stage, cleanup.entry, cleanup.scope, cleanup.row, cleanup.field, cleanup.error)
	if len(wire) == 0 || len(wire) >= len(buffer) || wire[len(wire)-1] != '\n' {
		return false
	}

	remaining := transmute([]u8)wire
	interruptions := 0
	for len(remaining) != 0 {
		written := posix.write(fd, raw_data(remaining), uint(len(remaining)))
		if written < 0 && posix.errno() == .EINTR && interruptions < 8 {
			interruptions += 1
			continue
		}
		if written <= 0 || written > len(remaining) {
			return false
		}
		remaining = remaining[int(written):]
	}
	return !unreportable_match
}

@(private = "file")
inventory_same_pin :: proc(pin, compiled: ^Pin) -> bool {
	if pin.corpus != compiled.corpus || pin.key != compiled.key || pin.manifest != compiled.manifest ||
	   pin.limits != compiled.limits || len(pin.order) != len(compiled.order) {
		return false
	}
	for expected, index in compiled.order {
		if pin.order[index] != expected {
			return false
		}
	}
	return true
}

@(private = "file")
inventory_report_corpus :: proc(corpus: Corpus) -> string {
	switch corpus {
	case .Directed: return `"directed"`
	case .Continuation: return `"continuation"`
	case .Seeded: return `"seeded"`
	case .Invalid: return "null"
	}
	return "null"
}

// The caller owns storage for the returned JSON token.
@(private = "file")
inventory_digest_token :: proc(storage: ^[66]u8, digest: dd.Digest) -> string {
	hex := "0123456789abcdef"
	storage[0], storage[65] = '"', '"'
	for byte, index in digest {
		storage[1 + 2*index] = hex[byte >> 4]
		storage[2 + 2*index] = hex[byte & 0xf]
	}
	return string(storage[:])
}

@(private = "file")
inventory_commit_hex :: proc(revision: string) -> bool {
	if len(revision) != 40 || revision == "0000000000000000000000000000000000000000" {
		return false
	}
	for byte in transmute([]u8)revision {
		if !(byte >= '0' && byte <= '9') && !(byte >= 'a' && byte <= 'f') {
			return false
		}
	}
	return true
}

@(private = "file")
Inventory_Report_Issue :: struct {
	stage, field, scope, error: string,
	entry, row: int,
}

// Only fixed labels from the request, manifest, retained readers and trace
// decoder reach the formatter. Match metadata subfields as exact literals.
@(private = "file")
inventory_report_issue :: proc(issue: Issue) -> Inventory_Report_Issue {
	if issue == {} {
		return {stage = "None", scope = "none", error = "None", entry = -1, row = -1}
	}
	stages := [?]string{
		"Arguments", "Caller_Pin", "Evidence_Pin", "Consumer_Revision", "Result",
		"Inventory_Pin", "Inventory_Order", "Manifest_Pin", "Manifest", "Manifest_Decode", "Manifest_Order",
		"Trace_Pin", "Trace_Frame", "Trace_Envelope", "Trace_Output", "Trace_Row", "Trace_Link",
		"Field_Fixture_Inventory", "Manifest_Parent", "Corpus_Parent", "Open_Manifest", "Read_Manifest",
		"After_Manifest_Read", "Manifest_Before_Corpus", "Manifest_After_Corpus", "Manifest_Final",
		"Corpus_Parent_Final", "Close_Manifest",
		"Manifest_Release", "Close_Corpus_Parent", "Close_Manifest_Parent",
		"Retained_Manifest", "Retained_Directory", "Retained_Inventory", "Retained_Open_Trace",
		"Retained_Read_Trace", "Retained_After_Read", "Retained_Validate_Trace",
		"Retained_After_Validation", "Retained_Final_Inventory", "Retained_Final_Directory",
		"Retained_Close_Trace", "Retained_Close_Directory",
	}
	fields := [?]string{
		"", "pin", "corpus", "revision", "matched", "key", "sha256", "count", "order", "order_bytes",
		"depth", "manifest_bytes", "trace_bytes", "trace_rows", "limits", "rows", "line", "name",
		"bytes", "entries", "states", "audit", "#meta", "vars",
		"#meta.timestamp", "#meta.format", "#meta.status", "#meta.source", "#meta.format-description",
		"#meta.description",
		"command", "manifest", "directory", "fd", "identity", "stamp", "held", "named", "stamps",
		"open", "fdopendir", "readdir", "stat", "inode", "closedir",
	}
	view := Inventory_Report_Issue{stage = "Unknown", field = "Unknown", scope = "none",
		entry = max(-1, issue.entry), row = max(-1, issue.row), error = "Unknown"}
	for stage in stages {
		if issue.stage == stage {
			view.stage = stage
			break
		}
	}
	for field in fields {
		if issue.field == field {
			view.field = field
			break
		}
	}
	if name, ok := reflect.enum_name_from_value(issue.err); ok {
		view.error = name
	}
	if view.entry >= 0 {
		switch view.stage {
		case "Arguments", "Caller_Pin", "Field_Fixture_Inventory": view.scope = "argument_after_program"
		case "Inventory_Order", "Manifest_Pin": view.scope = "inventory_order"
		case "Unknown": view.scope = "unknown"
		case: view.scope = "manifest_entry"
		}
	}
	return view
}
