package eventstore

import "base:runtime"
import "core:strings"

// Releases every owned string and the payload with the allocator that built
// them, then clears the snapshot. Safe on a zero snapshot and idempotent.
snapshot_destroy :: proc(s: ^Snapshot) {
	if s == nil {
		return
	}
	if s.allocator.procedure != nil {
		delete(s.instance, s.allocator)
		delete(s.source, s.allocator)
		delete(s.event, s.allocator)
		delete(s.token, s.allocator)
		delete(s.payload, s.allocator)
	}
	s^ = {}
}

// Copies the borrowed fields into one owned snapshot. All or nothing.
@(private)
snapshot_build :: proc(s: ^Snapshot, ident: Ident, token: string, payload: []u8, allocator: runtime.Allocator) -> Error {
	s^ = {}
	s.allocator = allocator
	err: Error
	ok: bool
	s.instance, ok = clone_string(ident.instance, allocator)
	if !ok {
		err = .Out_Of_Memory
	}
	if err == .None {
		s.source, ok = clone_string(ident.source, allocator)
		if !ok {
			err = .Out_Of_Memory
		}
	}
	if err == .None {
		s.event, ok = clone_string(ident.event, allocator)
		if !ok {
			err = .Out_Of_Memory
		}
	}
	if err == .None {
		s.token, ok = clone_string(token, allocator)
		if !ok {
			err = .Out_Of_Memory
		}
	}
	if err == .None {
		copied, aerr := make([]u8, len(payload), allocator)
		if aerr != nil {
			err = .Out_Of_Memory
		} else {
			copy(copied, payload)
			s.payload = copied
		}
	}
	if err != .None {
		snapshot_destroy(s)
	}
	return err
}

@(private)
clone_string :: proc(text: string, allocator: runtime.Allocator) -> (string, bool) {
	out, err := strings.clone(text, allocator)
	return out, err == nil
}
