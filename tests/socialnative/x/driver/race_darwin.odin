package main

import "core:sys/posix"
import "core:sync"
import "core:time"
import transport "../../../../odin/connectors/transport"

import journal "../../../../odin/connectors/intentstore"

// These imports are used by the audit build.
_ :: posix
_ :: sync
_ :: time
_ :: transport

when journal.RACE_AUDIT {
	// The caller owns the inherited descriptors. The mappings outlive the
	// invocation and all transport callbacks. Call race_unmap after join.
	Race_Mapping :: struct {
		area: ^journal.Race_Area,
		ticket: ^u64,
		original: transport.Test_Setup,
	}

	race_map :: proc(mapping: ^Race_Mapping, event_fd, ticket_fd, dir: posix.FD) -> bool {
		if mapping == nil || mapping.area != nil || mapping.ticket != nil ||
		   event_fd < 3 || ticket_fd < 3 || dir < 3 ||
		   event_fd == ticket_fd || event_fd == dir || ticket_fd == dir {return false}
		event_info, ticket_info, directory_info: posix.stat_t
		if !race_mapping_stat(event_fd, size_of(journal.Race_Area), &event_info) ||
		   !race_mapping_stat(ticket_fd, size_of(u64), &ticket_info) ||
		   (event_info.st_dev == ticket_info.st_dev && event_info.st_ino == ticket_info.st_ino) ||
		   posix.fstat(dir, &directory_info) != .OK ||
		   u32(transmute(posix._mode_t)directory_info.st_mode) != 0o040700 ||
		   directory_info.st_uid != posix.geteuid() {return false}
		raw_area := posix.mmap(nil, size_of(journal.Race_Area), {.READ, .WRITE}, {.SHARED}, event_fd)
		if raw_area == rawptr(uintptr(max(uintptr))) || raw_area == nil {return false}
		area := cast(^journal.Race_Area)raw_area
		if area.header.reserved != {} || area.header.device != u64(u32(directory_info.st_dev)) || area.header.inode != u64(directory_info.st_ino) {
			_ = posix.munmap(area, size_of(journal.Race_Area))
			return false
		}
		for &slot in area.slots {
			if slot != {} {
				_ = posix.munmap(area, size_of(journal.Race_Area))
				return false
			}
		}
		raw_ticket := posix.mmap(nil, size_of(u64), {.READ, .WRITE}, {.SHARED}, ticket_fd)
		if raw_ticket == rawptr(uintptr(max(uintptr))) || raw_ticket == nil {
			_ = posix.munmap(area, size_of(journal.Race_Area))
			return false
		}
		ticket := cast(^u64)raw_ticket
		if sync.atomic_load(ticket) > 2 * u64(len(area.slots)) || !journal.race_start(area, ticket) {
			_ = posix.munmap(ticket, size_of(u64))
			_ = posix.munmap(area, size_of(journal.Race_Area))
			return false
		}
		mapping^ = {area = area, ticket = ticket}
		return true
	}

	race_mapping_stat :: proc(fd: posix.FD, size: i64, info: ^posix.stat_t) -> bool {
		flags, ok := race_fd_flags(fd)
		return ok && flags & posix.O_ACCMODE == {.RDWR} && .APPEND not_in flags &&
			posix.fstat(fd, info) == .OK && i64(info.st_size) == size &&
			u32(transmute(posix._mode_t)info.st_mode) == 0o100600 &&
			info.st_uid == posix.geteuid() && info.st_nlink == 1
	}

	race_unmap :: proc(mapping: ^Race_Mapping) -> bool {
		if mapping == nil || mapping.area == nil || mapping.ticket == nil {return false}
		sealed := journal.race_stop()
		unmapped_ticket := posix.munmap(mapping.ticket, size_of(u64)) == .OK
		unmapped_area := posix.munmap(mapping.area, size_of(journal.Race_Area)) == .OK
		mapping^ = {}
		return sealed && unmapped_ticket && unmapped_area
	}

	// lifetime: setup borrows mapping through execute and transport cleanup.
	// The original setup remains immutable for any transport callback.
	race_install_callbacks :: proc(mapping: ^Race_Mapping, setup: ^transport.Test_Setup) {
		mapping.original = setup^
		setup.ctx = mapping
		setup.dialed, setup.first_write_admitted = race_dialed, race_first_write
		if setup.resolve != nil {
			setup.resolve = proc(user: rawptr, host: string, out: []transport.Address) -> int {
				original := &((cast(^Race_Mapping)user).original)
				return original.resolve(original.ctx, host, out)
			}
		}
		if setup.sleep != nil {
			setup.sleep = proc(user: rawptr, duration: time.Duration) {
				original := &((cast(^Race_Mapping)user).original)
				original.sleep(original.ctx, duration)
			}
		}
		if setup.wall != nil {
			setup.wall = proc(user: rawptr) -> i64 {
				original := &((cast(^Race_Mapping)user).original)
				return original.wall(original.ctx)
			}
		}
	}

	race_dialed :: proc(user: rawptr, address: transport.Address, port: u16) {
		mapping := cast(^Race_Mapping)user
		if mapping == nil {return}
		journal.race_callback_point(mapping.area, mapping.ticket, .Dialed, {0 = i64(port)})
		if mapping.original.dialed != nil {mapping.original.dialed(mapping.original.ctx, address, port)}
	}

	race_first_write :: proc(user: rawptr) {
		mapping := cast(^Race_Mapping)user
		if mapping == nil {return}
		journal.race_callback_point(mapping.area, mapping.ticket, .First_Write)
		if mapping.original.first_write_admitted != nil {mapping.original.first_write_admitted(mapping.original.ctx)}
	}
}
