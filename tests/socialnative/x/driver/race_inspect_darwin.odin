package main

import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import journal "../../../../odin/connectors/intentstore"
import soc "../../../../odin/connectors/soceffects"
import "../../../../odin/connectors/x"

_ :: hex
_ :: json
_ :: fmt
_ :: mem
_ :: os
_ :: strings
_ :: posix
_ :: soc
_ :: x

when journal.RACE_AUDIT {
	@(private)
	race_inspect :: proc(dir: posix.FD, args: []string, a: mem.Allocator) {
		nonce_buf: [64]u8
		nonce, nonce_err := os.lookup_env(nonce_buf[:], "NOKO_X_RACE_NONCE")
		partial_buf: [32]u8
		partial, partial_err := os.lookup_env(partial_buf[:], "NOKO_X_RACE_PARTIAL")
		if nonce_err != nil || (partial_err != nil && partial_err != .Env_Var_Not_Found) {
			fail("race inspection capability")
		}

		view, inspected := race_inspect_fixture(dir, args, nonce, partial)
		if !inspected {fail("race inspection rejected")}
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, a, a)
		defer mem.dynamic_arena_destroy(&arena)
		scratch := mem.dynamic_arena_allocator(&arena)
		out, alloc_err := strings.builder_make(scratch)
		if alloc_err != nil {fail(fmt.tprintf("race inspection buffer allocation: %v", alloc_err))}
		if err := race_inspect_json(&view, &out, scratch); err != nil {
			fail(fmt.tprintf("race inspection JSON: %v", err))
		}
		if !journal.write_all(posix.STDOUT_FILENO, transmute([]u8)strings.to_string(out)) ||
		   !journal.write_all(posix.STDOUT_FILENO, {'\n'}) {
			fail("race inspection output")
		}
	}

	@(private)
	race_inspect_fixture :: proc(dir: posix.FD, args: []string, nonce_text, partial_text: string) -> (soc.X_Race_Inspection, bool) {
		if len(args) != 2 || len(nonce_text) != 64 {return {}, false}
		approval, valid := x.workflow_approval(args[0], args[1])
		if !valid {return {}, false}
		nonce: soc.Digest
		for i in 0 ..< len(nonce) {
			high, low := strings.index_byte("0123456789abcdef", nonce_text[2*i]),
				strings.index_byte("0123456789abcdef", nonce_text[2*i+1])
			if high < 0 || low < 0 {return {}, false}
			nonce[i] = u8(16*high + low)
		}
		partial: Maybe(soc.X_Race_Inspect_Leaf)
		switch partial_text {
		case "":
		case "Consumed": partial = soc.X_Race_Inspect_Leaf.Consumed
		case "Action": partial = soc.X_Race_Inspect_Leaf.Action
		case "Claim": partial = soc.X_Race_Inspect_Leaf.Claim
		case "Receipt": partial = soc.X_Race_Inspect_Leaf.Receipt
		case: return {}, false
		}
		return soc.x_race_inspect(dir, approval.id, approval.confirm, nonce, partial)
	}

	@(private = "file")
	Race_Inspect_Record_Fields :: struct {
		kind, family, operation, ordinal, phases: u32,
		issued, expires, issued_tick: i64,
		category: u32,
		acknowledged: u64,
		correlation, resource, action, prefix: string,
	}

	@(private = "file")
	Race_Inspect_Row :: struct {
		leaf: string,
		state: soc.X_Race_Inspect_State,
		// The JSON encoder unwraps optional values and omits absent ones.
		metadata: Maybe(soc.X_Race_Inspect_Metadata) `json:",omitempty"`,
		fingerprint: string `json:",omitempty"`,
		commitments: []string `json:",omitempty"`,
		parent_as_tag: string `json:",omitempty"`,
		fields: Maybe(Race_Inspect_Record_Fields) `json:",omitempty"`,
	}

	@(private = "file")
	race_inspect_hex :: proc(d: soc.Digest, a: mem.Allocator) -> (string, json.Marshal_Error) {
		d := d
		encoded, err := hex.encode(d[:], a)
		// Preserve a nil union on success. Converting the enum directly can
		// wrap its zero value as a tagged Allocator_Error.
		if err != nil {return "", err}
		return string(encoded), nil
	}

	@(private)
	race_inspect_json :: proc(view: ^soc.X_Race_Inspection, out: ^strings.Builder, a: mem.Allocator) -> json.Marshal_Error {
		S :: soc.X_Race_Inspect_State
		wire: struct {
			version: int,
			records: struct {Preview, Consumed, Action, Claim, Receipt, Resolution: S},
			bindings: struct {
				uid: u32,
				device, inode: u64,
				issued, expires, issued_tick: i64,
				clock, submission, resource, resolution, fault_consumed, intent, confirmation: string,
			},
			entries: struct {Preview, Consumed, Action, Claim, Receipt, Resolution, Clock, Submission, Resource: Race_Inspect_Row},
		}
		commitments: [soc.X_Race_Inspect_Leaf][11]string
		rows := [?]^Race_Inspect_Row{&wire.entries.Preview, &wire.entries.Consumed, &wire.entries.Action,
			&wire.entries.Claim, &wire.entries.Receipt, &wire.entries.Resolution,
			&wire.entries.Clock, &wire.entries.Submission, &wire.entries.Resource}
		for &entry, which in view.entries {
			row := rows[int(which)]
			row.leaf = race_inspect_hex(entry.leaf, a) or_return
			row.state = entry.state
			if entry.has_metadata {row.metadata = entry.metadata}
			if entry.state != .Verified {continue}
			row.fingerprint = race_inspect_hex(entry.fingerprint, a) or_return
			if which > .Resolution {continue}
			for commitment, i in entry.commitments {
				commitments[which][i] = race_inspect_hex(commitment, a) or_return
			}
			row.commitments = commitments[which][:]
			row.parent_as_tag = race_inspect_hex(entry.parent_as_tag, a) or_return
			f := entry.fields
			fields := Race_Inspect_Record_Fields{kind = f.kind, family = f.family, operation = f.operation, ordinal = f.ordinal,
				phases = f.phases, issued = f.issued, expires = f.expires, issued_tick = f.issued_tick,
				category = f.category, acknowledged = f.acknowledged}
			fields.correlation = race_inspect_hex(f.correlation, a) or_return
			fields.resource = race_inspect_hex(f.resource, a) or_return
			fields.action = race_inspect_hex(f.action, a) or_return
			fields.prefix = race_inspect_hex(f.prefix, a) or_return
			row.fields = fields
		}
		wire.version = 1
		e := &wire.entries
		wire.records = {e.Preview.state, e.Consumed.state, e.Action.state,
			e.Claim.state, e.Receipt.state, e.Resolution.state}
		wire.bindings = {uid = view.uid, device = view.device, inode = view.inode,
			issued = view.issued, expires = view.expires, issued_tick = view.issued_tick,
			clock = e.Clock.leaf, submission = e.Submission.leaf, resource = e.Resource.leaf,
			resolution = e.Resolution.leaf, fault_consumed = e.Consumed.leaf}
		wire.bindings.intent = race_inspect_hex(view.intent, a) or_return
		wire.bindings.confirmation = race_inspect_hex(view.confirmation, a) or_return
		return json.marshal_to_builder(out, wire, {use_enum_names = true})
	}
}
