package soc_effects

import "core:crypto/hash"
import "core:crypto/hmac"
import "core:mem"
import "core:sys/posix"
import store "../intentstore"

_ :: hash
_ :: hmac
_ :: mem
_ :: posix
_ :: store

when store.RACE_AUDIT {
	X_Race_Inspect_Leaf :: enum {Preview, Consumed, Action, Claim, Receipt, Resolution, Clock, Submission, Resource}
	X_Race_Inspect_State :: enum {Invalid, Missing, Partial, Verified}

	X_Race_Inspect_Metadata :: struct {
		device, inode: u64,
		mode, uid, links: u32,
		size: i64,
		extended_acl: bool,
	}

	X_Race_Inspect_Fields :: struct {
		kind, family, operation, ordinal, phases: u32,
		issued, expires, issued_tick: i64,
		category: u32,
		acknowledged: u64,
		correlation, resource, action, prefix: Digest,
	}

	X_Race_Inspect_Entry :: struct {
		leaf: Digest,
		state: X_Race_Inspect_State,
		has_metadata: bool,
		metadata: X_Race_Inspect_Metadata,
		fingerprint, parent_as_tag: Digest,
		commitments: [11]Digest,
		fields: X_Race_Inspect_Fields,
	}

	X_Race_Inspection :: struct {
		uid: u32,
		device, inode: u64,
		issued, expires, issued_tick: i64,
		intent, confirmation: Digest,
		entries: [X_Race_Inspect_Leaf]X_Race_Inspect_Entry,
	}

	// The pinned descriptor is borrowed. Return only fixture evidence, with no
	// writer rights, and never use record_read, which syncs the journal.
	x_race_inspect :: proc(dir: posix.FD, id: Intent_ID, confirmation, nonce: Digest,
	                      partial: Maybe(X_Race_Inspect_Leaf)) -> (X_Race_Inspection, bool) {
		if id == {} || confirmation == {} || nonce == {} ||
		   !store.private_directory(dir) {return {}, false}
		if target, present := partial.?; present && (target < .Consumed || target > .Receipt) {
			return {}, false
		}
		info: posix.stat_t
		if posix.fstat(dir, &info) != .OK {return {}, false}
		device := u64(u32(info.st_dev))
		nonce := nonce
		key: Digest
		defer mem.zero_explicit(&key, size_of(key))
		key_entry: X_Race_Inspect_Entry
		if !x_race_read(dir, "x-journal-key", device, key[:], false, &key_entry) ||
		   key_entry.state != .Verified || key == {} {return {}, false}

		records: [6]Record
		defer mem.zero_explicit(&records, size_of(records))
		names: [X_Race_Inspect_Leaf]Leaf
		names[.Preview] = record_leaf(id, .Preview)
		names[.Consumed] = record_leaf(id, .Consumed)
		names[.Claim] = record_leaf(id, .Claim, 1)
		names[.Receipt] = record_leaf(id, .Receipt, 1)
		names[.Resolution] = record_leaf(id, .Resolution, 1)
		names[.Submission] = record_leaf(id, .Submission_Lock)
		start := copy(names[.Clock][:], "x-time-")
		id := id
		hex_write(names[.Clock][start:], id[:])

		out := X_Race_Inspection{uid = u32(info.st_uid), device = device, inode = u64(info.st_ino)}
		for target in X_Race_Inspect_Leaf.Preview ..= .Resolution {
			kind := Kind(int(target) + 1)
			record := &records[int(target)]
			entry := &out.entries[target]
			if target == .Action {names[target] = action_leaf(&records[0])}
			name := cstring(&names[target][0])
			entry.leaf = x_race_leaf(&nonce, name)
			short_allowed := partial == target && out.entries[X_Race_Inspect_Leaf(int(target) - 1)].state == .Verified
			payload := (cast(^[size_of(Record)]u8)record)[:]
			if !x_race_read(dir, name, device, payload, short_allowed, entry) {return {}, false}
			if entry.state == .Verified {
				valid := x_race_record_valid(record, &key, kind, id) &&
					x_race_relation(&records, &out, target, confirmation)
				if valid {
					x_race_project(record, &nonce, entry, payload)
				} else {
					entry.state = .Invalid
				}
			}
			if target == .Preview && entry.state != .Verified {return {}, false}
			if partial == target && entry.state != .Partial {return {}, false}
		}
		preview := &records[0]
		names[.Resource] = resource_leaf(preview)
		out.issued, out.expires, out.issued_tick = i64(preview.issued), i64(preview.expires), i64(preview.issued_tick)
		out.intent = x_race_commit(&nonce, u8(store.Race_Domain.Intent), id[:])
		confirmation := confirmation
		out.confirmation = x_race_commit(&nonce, u8(store.Race_Domain.Tag), confirmation[:])
		clock: [2]i64le
		clock_bytes := (cast(^[size_of(clock)]u8)&clock)[:]
		for target in X_Race_Inspect_Leaf.Clock ..= .Resource {
			name := cstring(&names[target][0])
			entry := &out.entries[target]
			entry.leaf = x_race_leaf(&nonce, name)
			payload := clock_bytes if target == .Clock else nil
			if !x_race_read(dir, name, device, payload, false, entry) {return {}, false}
			if target == .Clock &&
			   (entry.state != .Verified || i64(clock[0]) != out.issued || i64(clock[1]) != out.expires) {
				return {}, false
			}
			if entry.state == .Verified {
				hash.hash_bytes_to_buffer(.SHA256, payload, entry.fingerprint[:])
			}
		}
		return out, true
	}

	@(private = "file")
	x_race_read :: proc(dir: posix.FD, name: cstring, device: u64, payload: []u8,
	                    short_allowed: bool, entry: ^X_Race_Inspect_Entry) -> bool {
		fd: posix.FD
		for {
			fd = posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if fd >= 0 || posix.errno() != .EINTR {break}
		}
		if fd < 0 {
			if posix.errno() == .ENOENT {entry.state = .Missing}
			return true
		}
		info: posix.stat_t
		if posix.fstat(fd, &info) == .OK && store.no_extended_acl(fd) {
			entry.has_metadata = true
			entry.metadata = {device = u64(u32(info.st_dev)), inode = u64(info.st_ino),
				mode = u32(transmute(posix._mode_t)info.st_mode), uid = u32(info.st_uid),
				links = u32(info.st_nlink), size = i64(info.st_size), extended_acl = false}
			m := entry.metadata
			if m.device == device && m.mode == 0o100600 && m.uid == u32(posix.geteuid()) && m.links == 1 {
				if m.size == i64(len(payload)) && store.read_open(fd, payload) {
					entry.state = .Verified
				} else if short_allowed && m.size >= 0 && m.size < i64(len(payload)) {
					entry.state = .Partial
				}
			}
		}
		return posix.close(fd) == .OK
	}

	@(private = "file")
	x_race_record_valid :: proc(record: ^Record, key: ^Digest, kind: Kind, id: Intent_ID) -> bool {
		// X create_post (operation 18) has a standalone one-phase v1 record.
		if record.magic != journal_magic(VERSION) || record.kind != kind ||
		   record.id != id || record.family != .X || record.operation != 18 ||
		   record.phases != 1 || record.previous != {} || record.launch != {} ||
		   record.owner == {} || record.rights == {} || record.generation == {} ||
		   record.resource == {} || record.action == {} || record.plan == {} ||
		   record.tag == {} || record.acknowledged != 0 ||
		   record.correlation_len > MAX_ID || !safe_id(correlation(record)) {
			return false
		}
		for byte in record.correlation[record.correlation_len:] {
			if byte != 0 {return false}
		}
		return equal_digest(record.tag, mac(record, key))
	}

	@(private = "file")
	x_race_relation :: proc(records: ^[6]Record, out: ^X_Race_Inspection,
	                        target: X_Race_Inspect_Leaf, confirmation: Digest) -> bool {
		record := &records[int(target)]
		preview := &records[0]
		consumed := &records[1]
		claim := &records[3]
		if target <= .Action &&
		   (record.ordinal != 0 || record.category != .Invalid || record.evidence != {} ||
		    record.wire != {} || record.correlation_len != 0) {return false}
		if target == .Preview {
			issued, expires := i64(record.issued), i64(record.expires)
			return record.parent == {} && equal_digest(record.tag, confirmation) &&
				i64(record.issued_tick) > 0 && issued > 0 && expires > issued &&
				expires - issued == APPROVAL_SECONDS
		}
		if !related(preview, record) {return false}
		#partial switch target {
		case .Consumed:
			return equal_digest(record.parent, preview.tag)
		case .Action:
			return out.entries[.Consumed].state == .Verified && equal_digest(record.parent, consumed.tag)
		case .Claim:
			return out.entries[.Action].state == .Verified && record.ordinal == 1 &&
				equal_digest(record.parent, consumed.tag) && record.wire != {} &&
				record.category == .Invalid && record.evidence == {} && record.correlation_len == 0
		case .Receipt:
			return out.entries[.Claim].state == .Verified && matches_child(claim, record, claim.tag) &&
				record.category == .Complete && record.evidence != {} && correlation(record) == "81"
		}
		// A resolution is unexpected in this exact ordinary successful post.
		return false
	}

	@(private = "file")
	x_race_leaf :: proc(nonce: ^Digest, name: cstring) -> Digest {
		return x_race_commit(nonce, u8(store.Race_Domain.Leaf), transmute([]u8)string(name))
	}

	@(private = "file")
	x_race_commit :: proc(nonce: ^Digest, domain: u8, data: []u8) -> Digest {
		prefix := [1]u8{domain}
		ctx: hmac.Context
		defer mem.zero_explicit(&ctx, size_of(ctx))
		hmac.init(&ctx, .SHA256, nonce[:])
		hmac.update(&ctx, prefix[:])
		hmac.update(&ctx, data)
		result: Digest
		hmac.final(&ctx, result[:])
		return result
	}

	@(private = "file")
	x_race_project :: proc(r: ^Record, nonce: ^Digest, entry: ^X_Race_Inspect_Entry, payload: []u8) {
		values := [?][]u8{r.id[:], r.plan[:], r.tag[:], r.parent[:], r.generation[:],
			r.wire[:], r.evidence[:], r.launch[:], r.owner[:], r.rights[:], r.previous[:]}
		for data, index in values {
			entry.commitments[index] = x_race_commit(nonce, u8(index + 2), data)
		}
		entry.parent_as_tag = x_race_commit(nonce, u8(store.Race_Domain.Tag), r.parent[:])
		hash.hash_bytes_to_buffer(.SHA256, payload, entry.fingerprint[:])
		entry.fields = {kind = u32(r.kind), family = u32(r.family), operation = u32(r.operation),
			ordinal = u32(r.ordinal), phases = u32(r.phases), issued = i64(r.issued),
			expires = i64(r.expires), issued_tick = i64(r.issued_tick), category = u32(r.category),
			acknowledged = u64(r.acknowledged),
			correlation = x_race_commit(nonce, u8(store.Race_Domain.Correlation), r.correlation[:r.correlation_len]),
			resource = x_race_commit(nonce, 15, r.resource[:]),
			action = x_race_commit(nonce, 16, r.action[:]),
			prefix = x_race_commit(nonce, 17, payload[:offset_of(Record, tag)])}
	}
}
