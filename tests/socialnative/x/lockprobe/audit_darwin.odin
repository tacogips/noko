package main

import "core:sys/posix"
import "core:sync"
import store "../../../../odin/connectors/intentstore"

_ :: posix
_ :: sync

when store.RACE_AUDIT {
	Mapping :: struct {
		area: ^store.Race_Area,
		counter: ^u64,
		started: bool,
	}

	map_audit :: proc(child: ^Child, device, inode: u64, mapping: ^Mapping) -> bool {
		event, ticket: posix.stat_t
		if !evidence_file(child.event, size_of(store.Race_Area), &event) ||
		   !evidence_file(child.ticket, size_of(u64), &ticket) ||
		   (event.st_dev == ticket.st_dev && event.st_ino == ticket.st_ino) {return false}
		if area := shared_map(child.event, size_of(store.Race_Area)); area != nil {
			mapping.area = cast(^store.Race_Area)area
		} else {return false}
		if counter := shared_map(child.ticket, size_of(u64)); counter != nil {
			mapping.counter = cast(^u64)counter
		} else {return false}
		area := mapping.area
		if area.header.reserved != {} || area.header.device != device || area.header.inode != inode ||
		   area.header.nonce != child.base.nonce || area.header.invocation != child.base.invocation ||
		   area.header.role != u32(child.base.role) ||
		   sync.atomic_load(mapping.counter) > 2 * u64(len(area.slots)) + 64 {return false}
		for &slot in area.slots {
			if slot != {} {return false}
		}
		mapping.started = store.race_start(area, mapping.counter)
		return mapping.started
	}

	evidence_file :: proc(fd: posix.FD, size: posix.off_t, info: ^posix.stat_t) -> bool {
		return descriptor(fd, {.RDWR}, 0o100000, info) &&
			u32(transmute(posix._mode_t)info.st_mode) == 0o100600 &&
			info.st_nlink == 1 && info.st_size == size
	}

	shared_map :: proc(fd: posix.FD, size: uint) -> rawptr {
		address := posix.mmap(nil, size, {.READ, .WRITE}, {.SHARED}, fd)
		return nil if address == rawptr(uintptr(max(uintptr))) else address
	}

	unmap_audit :: proc(mapping: ^Mapping) -> bool {
		ok := true
		if mapping.started && !store.race_stop() {ok = false}
		if mapping.counter != nil && posix.munmap(mapping.counter, size_of(u64)) != .OK {ok = false}
		if mapping.area != nil && posix.munmap(mapping.area, size_of(store.Race_Area)) != .OK {ok = false}
		mapping^ = {}
		return ok
	}
}
