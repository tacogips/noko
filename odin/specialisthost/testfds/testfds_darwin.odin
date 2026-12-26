#+build darwin
// Which descriptors this process has open, for the tests that require a call to
// leave none behind. Only tests import it. The kernel lists them all, so no
// number is too high to be seen. It asserts nothing itself and imports no
// core:testing, so it needs no #+test: the caller asserts what it returns.
package testfds

import "core:slice"
import "core:sys/darwin"
import "core:sys/posix"

Snapshot :: struct {
	// Sorted. Owned, in the allocator that take was given, until destroy.
	numbers: [dynamic]i32,
}

// struct proc_fdinfo of <sys/proc_info.h>.
@(private)
Fd_Info :: struct {
	number: i32,
	kind:   u32,
}

// The open descriptors now. ok is false when the list cannot be had whole, which
// the caller has to treat as a failure.
take :: proc(allocator := context.allocator) -> (Snapshot, bool) {
	numbers, ok := list(allocator)
	return {numbers}, ok
}

destroy :: proc(s: ^Snapshot) {
	delete(s.numbers)
	s^ = {}
}

equal :: proc(a, b: Snapshot) -> bool {
	return slice.equal(a.numbers[:], b.numbers[:])
}

// Whether exactly the descriptors of before are open. A list that cannot be had
// answers false.
same :: proc(before: Snapshot) -> bool {
	now, ok := take()
	if !ok {return false}
	defer destroy(&now)
	return equal(before, now)
}

// Two calls while the table keeps its size. A full buffer may have been cut
// short, so it is asked again with twice the room.
@(private)
list :: proc(allocator := context.allocator) -> ([dynamic]i32, bool) {
	self := posix.getpid()
	// A nil buffer answers the bytes that the whole table needs.
	need := darwin.proc_pidinfo(self, .LISTFDS, 0, nil, 0)
	if need <= 0 {return nil, false}
	room := int(need) / size_of(Fd_Info) + 1
	for _ in 0 ..< 8 {
		if room > int(max(i32)) / size_of(Fd_Info) {break}
		entries, unmade := make([]Fd_Info, room, allocator)
		if unmade != nil {break}
		defer delete(entries, allocator)
		size := room * size_of(Fd_Info)
		got := int(darwin.proc_pidinfo(self, .LISTFDS, 0, raw_data(entries), i32(size)))
		if got <= 0 || got > size || got % size_of(Fd_Info) != 0 {break}
		if got == size {
			room *= 2
			continue
		}
		numbers, unlisted := make([dynamic]i32, 0, got / size_of(Fd_Info), allocator)
		if unlisted != nil {break}
		for entry in entries[:got / size_of(Fd_Info)] {
			append(&numbers, entry.number) // reserved above
		}
		slice.sort(numbers[:])
		return numbers, true
	}
	return nil, false
}
