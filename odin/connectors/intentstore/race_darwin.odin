package intentstore

import "core:crypto/hmac"
import "core:sync"
import "core:mem"
import "core:sys/posix"

RACE_AUDIT :: #config(NOKO_X_RACE_AUDIT, false)

// These imports are used by the audit build.
_ :: hmac
_ :: sync
_ :: mem
_ :: posix

when RACE_AUDIT {
	#assert(ODIN_ARCH == .arm64 || ODIN_ARCH == .amd64)

	Race_Code :: enum u32 {
		Journal_Read = 1, Journal_Create, Private_Read, Create_Once, Private_Lock,
		Directory, Regular, Open, Stat, Metadata, ACL, ACL_Free, Flock, Chmod,
		Write, Read, Full_Sync, Close, Dir_Sync, Record_Check, Commitment,
		X_Admission, Account_Bind, X_Clock, Authorization, X_Authorization,
		Liveness, Freshness, Anchor, Predicate, Cut, Exchange, Show, Dialed,
		First_Write, Account_Revalidation, Record_Fields, Apply_Coordinates, Plan_Preparation, Effects_Apply,
		Effects_Status, Reopen, Journal_Ready, Create_Step, Account_Lease,
	}

	Race_Domain :: enum u8 {
		Leaf = 1, Intent, Plan, Tag, Parent, Generation, Wire, Evidence,
		Launch, Owner, Rights, Previous, Correlation, Preview,
	}

	Race_Header :: struct {
		magic: [8]u8,
		version, role: u32,
		nonce, invocation, binary: [32]u8,
		device, inode: u64,
		count, invalid, sealed: u64,
		reserved: [40]u8,
	}

	Race_Slot :: struct {
		published, ticket, operation, parent, descriptor: u64,
		code: Race_Code,
		stage: u32,
		result, error: i64,
		values: [6]i64,
		commitment: [32]u8,
		reserved: [16]u8,
	}

	Race_Area :: struct {
		header: Race_Header,
		slots: [2048]Race_Slot,
	}

	#assert(size_of(Race_Header) == 192)
	#assert(size_of(Race_Slot) == 160)
	#assert(size_of(Race_Area) == 327872)
	#assert(offset_of(Race_Header, count) == 128)
	#assert(offset_of(Race_Slot, values) == 64)
	#assert(offset_of(Race_Slot, commitment) == 112)

	Race_Scope :: struct {
		operation, parent, descriptor: u64,
		code: Race_Code,
		barrier_prior: Race_Barrier_Frame,
		barrier_frame: bool,
	}

	@(private)
	Race_Descriptor :: struct {fd: posix.FD, id: u64}

	// The harness starts before any invocation worker and stops after all
	// workers join. The mappings remain owned by the harness until stop.
	@(private, thread_local)
	race_area: ^Race_Area

	@(private, thread_local)
	race_ticket: ^u64

	@(private, thread_local)
	race_parent: u64

	@(private, thread_local)
	race_descriptors: [16]Race_Descriptor

	race_start :: proc(area: ^Race_Area, ticket: ^u64) -> bool {
		if area == nil || ticket == nil || race_area != nil || race_parent != 0 {return false}
		if area.header.magic != {'N','X','R','A','U','D','0','1'} || area.header.version != 1 ||
		   (area.header.role != 1 && area.header.role != 2) ||
		   area.header.nonce == {} || area.header.invocation == {} || area.header.binary == {} ||
		   area.header.inode == 0 || sync.atomic_load(&area.header.count) != 0 ||
		   sync.atomic_load(&area.header.invalid) != 0 || sync.atomic_load(&area.header.sealed) != 0 {
			return false
		}
		race_area, race_ticket = area, ticket
		return true
	}

	race_stop :: proc() -> bool {
		area := race_area
		if area == nil {return false}
		if race_parent != 0 {race_invalidate()}
		for descriptor in race_descriptors {
			if descriptor.id != 0 {race_invalidate()}
		}
		count := sync.atomic_load(&area.header.count)
		if count >= u64(len(area.slots)) {race_invalidate()}
		for i in 0 ..< min(count, u64(len(area.slots))) {
			if sync.atomic_load_explicit(&area.slots[i].published, .Acquire) != i + 1 {race_invalidate()}
		}
		valid := count != 0 && sync.atomic_load(&area.header.invalid) == 0
		sync.atomic_store_explicit(&area.header.sealed, 1, .Release)
		race_area, race_ticket = nil, nil
		race_parent, race_descriptors = 0, {}
		return valid
	}

	@(private)
	race_invalidate :: proc() {
		if area := race_area; area != nil {sync.atomic_store(&area.header.invalid, 1)}
	}

	@(private)
	race_emit :: proc(area: ^Race_Area, ticket: ^u64, code: Race_Code, stage: u32, operation, parent, descriptor: u64,
	                  result, error: i64, values: [6]i64, commitment: [32]u8) -> u64 {
		if area == nil || ticket == nil {return 0}
		index := sync.atomic_add(&area.header.count, 1)
		if index >= u64(len(area.slots)) {sync.atomic_store(&area.header.invalid, 1); return 0}
		order := sync.atomic_add(ticket, 1) + 1
		if order == 0 {sync.atomic_store(&area.header.invalid, 1)}
		slot := &area.slots[index]
		slot.ticket = order
		slot.operation = index + 1 if operation == 0 else operation
		slot.parent, slot.descriptor = parent, descriptor
		slot.code, slot.stage = code, stage
		slot.result, slot.error, slot.values, slot.commitment = result, error, values, commitment
		sync.atomic_store_explicit(&slot.published, index + 1, .Release)
		return index + 1
	}

	race_begin :: proc(code: Race_Code, values: [6]i64 = {}, descriptor: u64 = 0,
	                   commitment: [32]u8 = {}) -> Race_Scope {
		prior := race_parent
		id := race_emit(race_area, race_ticket, code, 1, 0, prior, descriptor, 0, 0, values, commitment)
		if id != 0 {race_parent = id}
		scope := Race_Scope{operation = id, parent = prior, descriptor = descriptor, code = code}
		race_barrier_begin(&scope, values[0])
		return scope
	}

	race_end :: proc(scope: Race_Scope, result: i64, values: [6]i64 = {}, error: i64 = 0,
	                 descriptor: u64 = 0) {
		if scope.operation != 0 {
			if race_parent != scope.operation {race_invalidate()}
			race_parent = scope.parent
			_ = race_emit(race_area, race_ticket, scope.code, 2, scope.operation, scope.parent,
				descriptor if descriptor != 0 else scope.descriptor, result, error, values, {})
		}
		race_barrier_end(scope, result)
	}

	race_point :: proc(code: Race_Code, result: i64 = 0, values: [6]i64 = {}, commitment: [32]u8 = {}) {
		_ = race_emit(race_area, race_ticket, code, 3, 0, race_parent, 0, result, 0, values, commitment)
	}

	// Callback users borrow these mappings until the invoking client joins.
	race_callback_point :: proc(area: ^Race_Area, ticket: ^u64, code: Race_Code, values: [6]i64 = {}) {
		_ = race_emit(area, ticket, code, 3, 0, race_parent if area == race_area else 0, 0, 0, 0, values, {})
	}

	race_commitment :: proc(domain: Race_Domain, bytes: []u8) -> [32]u8 {
		digest: [32]u8
		area := race_area
		if area == nil {return digest}
		saved_errno := posix.errno()
		prefix := [1]u8{u8(domain)}
		hash: hmac.Context
		hmac.init(&hash, .SHA256, area.header.nonce[:])
		hmac.update(&hash, prefix[:])
		hmac.update(&hash, bytes)
		hmac.final(&hash, digest[:])
		mem.zero_explicit(&hash, size_of(hash))
		posix.errno(saved_errno)
		return digest
	}

	race_leaf :: proc(leaf: cstring) -> [32]u8 {
		if race_area == nil {return {}}
		saved_errno := posix.errno()
		bytes := transmute([]u8)string(leaf)
		digest := race_commitment(.Leaf, bytes)
		posix.errno(saved_errno)
		return digest
	}

	race_value :: proc(domain: Race_Domain, bytes: []u8) {
		if race_area == nil {return}
		race_point(.Commitment, 0, {0 = i64(domain)}, race_commitment(domain, bytes))
	}

	@(private)
	race_track :: proc(fd: posix.FD, id: u64) {
		if id == 0 {return}
		for &entry in race_descriptors {
			if entry.id == 0 {entry = {fd, id}; return}
		}
		race_invalidate()
	}

	@(private)
	race_descriptor :: proc(fd: posix.FD) -> u64 {
		for entry in race_descriptors {
			if entry.id != 0 && entry.fd == fd {return entry.id}
		}
		return 0
	}

	@(private)
	race_forget :: proc(id: u64) {
		if id == 0 {return}
		for &entry in race_descriptors {
			if entry.id == id {entry = {}; return}
		}
		race_invalidate()
	}
}
