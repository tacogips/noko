#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:crypto/sha2"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_FIXTURE_SEAL_MAGIC :: "NOKO-STAGE-METADATA\x00\x01"
@(private = "file")
MEASURE_FIXTURE_SEAL_PAYLOAD :: 526

#assert(len(MEASURE_FIXTURE_SEAL_MAGIC) == 21)
#assert(len(MEASURE_FIXTURE_CAPTURE_ORDER) == 9)
#assert(85 + 9 * 49 == MEASURE_FIXTURE_SEAL_PAYLOAD)
#assert(MEASURE_FIXTURE_SEAL_PAYLOAD + len(dd.Digest{}) == 558)

// lifetime: the caller pins the original captures and owns a disjoint,
// zeroed output for the call. Publish once after validating every capture.
@(private)
measure_fixture_seal :: proc(
	workspace: dd.Root_ID, bundle: dd.Bundle_Pin, witnesses: ^[9]FWitness, out: ^[558]u8,
) -> dd.Error {
	if witnesses == nil || out == nil {
		return .Invalid
	}
	if measure_fixture_seal_alias(out, witnesses) || out^ != {} {
		return .Invalid
	}
	if err := measure_fixture_seal_validate(workspace, bundle, witnesses); err != .None {
		return err
	}

	pin := bundle
	wire: [558]u8
	at := copy(wire[:], MEASURE_FIXTURE_SEAL_MAGIC)
	at += measure_fixture_seal_write_id(wire[at:], workspace)
	at += copy(wire[at:], pin.generation[:])
	at += copy(wire[at:], pin.digest[:])
	for &witness in witnesses {
		at += measure_fixture_seal_write_id(wire[at:], witness.id)
		wire[at] = witness.meta.tag
		at += 1
		at += copy(wire[at:], witness.meta.digest[:])
	}
	sum := measure_fixture_seal_checksum(wire[:at])
	copy(wire[at:], sum[:])
	out^ = wire
	return .None
}

// lifetime: the caller retains the original captures and separate read-only
// seal bytes for the call. The verifier parses the bytes without encoding
// a replacement seal or retaining spans from the provided data.
@(private)
measure_fixture_check_seal :: proc(
	workspace: dd.Root_ID, bundle: dd.Bundle_Pin, witnesses: ^[9]FWitness, data: string,
) -> dd.Error {
	if witnesses == nil {
		return .Invalid
	}
	if len(data) != 558 {
		return .Bounds
	}
	if raw_data(data) == nil || measure_fixture_seal_alias(raw_data(data), witnesses) {
		return .Invalid
	}
	sum := measure_fixture_seal_checksum(transmute([]u8)data[:526])
	if data[526:] != string(sum[:]) {
		return .Pin
	}
	if data[:21] != MEASURE_FIXTURE_SEAL_MAGIC {
		return .Record
	}
	if err := measure_fixture_seal_validate(workspace, bundle, witnesses); err != .None {
		return err
	}

	wire_id := measure_fixture_seal_read_id(data[21:37])
	if wire_id != workspace {
		return .Identity
	}
	pin := bundle
	if data[37:53] != string(pin.generation[:]) || data[53:85] != string(pin.digest[:]) {
		return .Pin
	}
	for &witness, slot in witnesses {
		at := 85 + 49 * slot
		row := data[at:at+49]
		if measure_fixture_seal_read_id(row[:16]) != witness.id {
			return .Identity
		}
		if row[16] != witness.meta.tag || row[17:] != string(witness.meta.digest[:]) {
			return .Metadata
		}
	}
	return .None
}

@(private = "file")
measure_fixture_seal_alias :: proc(bytes: rawptr, witnesses: ^[9]FWitness) -> bool {
	a, b := uintptr(bytes), uintptr(witnesses)
	if a <= b {
		return b - a < 558
	}
	return a - b < size_of([9]FWitness)
}

@(private = "file")
measure_fixture_seal_validate :: proc(
	workspace: dd.Root_ID, bundle: dd.Bundle_Pin, witnesses: ^[9]FWitness,
) -> dd.Error {
	if workspace.device == 0 || workspace.device > u64(max(u32)) || workspace.inode == 0 {
		return .Identity
	}
	if bundle.generation == {} || bundle.digest == {} {
		return .Pin
	}
	for &witness, slot in witnesses {
		id := witness.id
		if id.device != workspace.device || id.inode == 0 || id == workspace {
			return .Identity
		}
		for earlier in 0..<slot {
			if witnesses[earlier].id == id {
				return .Identity
			}
		}
		if !measure_fixture_seal_stamp_valid(&witness.meta) {
			return .Metadata
		}
	}
	return .None
}

@(private = "file")
measure_fixture_seal_stamp_valid :: proc(meta: ^FMeta) -> bool {
	switch meta.tag {
	case 1:
		return meta.length == 0 && meta.digest == {} && meta.raw == {}
	case 2:
		if meta.length < 1 || meta.length > len(meta.raw) || meta.digest == {} {
			return false
		}
		// The fixed capture backing is zero outside the exact raw observation.
		for b in meta.raw[meta.length:] {
			if b != 0 {
				return false
			}
		}
		length := transmute([4]u8)u32le(meta.length)
		ctx: sha2.Context_256
		digest: dd.Digest
		sha2.init_256(&ctx)
		domain: string = "NOKO-PROVENANCE\x00"
		sha2.update(&ctx, transmute([]u8)domain)
		sha2.update(&ctx, length[:])
		sha2.update(&ctx, meta.raw[:meta.length])
		sha2.final(&ctx, digest[:])
		return digest == meta.digest
	}
	return false
}

@(private = "file")
measure_fixture_seal_write_id :: proc(dest: []u8, id: dd.Root_ID) -> int {
	device := transmute([8]u8)u64be(id.device)
	inode := transmute([8]u8)u64be(id.inode)
	copy(dest[:8], device[:])
	copy(dest[8:16], inode[:])
	return 16
}

@(private = "file")
measure_fixture_seal_read_id :: proc(data: string) -> dd.Root_ID {
	id: dd.Root_ID
	for i in 0..<8 {
		id.device = (id.device << 8) | u64(data[i])
		id.inode = (id.inode << 8) | u64(data[i+8])
	}
	return id
}

@(private = "file")
measure_fixture_seal_checksum :: proc(payload: []u8) -> (sum: dd.Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, payload)
	sha2.final(&ctx, sum[:])
	return
}
