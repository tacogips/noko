package imagenative

import "core:mem"
import "core:sys/posix"

@(private)
READ_FILE_BYTE_LIMIT :: u64(16 * 1024 * 1024)

@(private)
read_file_progress :: proc(c: ^Read_Checks, units: u64, force := false) -> bool {
	return !engine_bad(read_check(c, units, force))
}

@(private)
read_file_interrupted :: proc(c: ^Read_Checks, count: ^int) -> bool {
	count^ += 1
	force := count^ == 16
	if !read_file_progress(c, 0, force) do return false
	if force do count^ = 0
	return true
}

// Test-wired passive adapters. lifetime: checks, the request and its pins,
// both descriptors and any ticket scratch borrow through the synchronous
// observation. The caller keeps the allocator alive for returned bytes.
// A stopped check uses Invalid as a placeholder, with the full outcome in
// the owner's latch. Cleanup retains its own Held_File_Failure detail.
@(private)
read_file :: proc(
	c: ^Read_Checks, parent, fd: posix.FD, request: Held_File_Request,
	allocator: mem.Allocator, failure: ^Held_File_Failure,
) -> (Held_File_Observation, Held_File_Error) {
	return held_file_observe(parent, fd, request, "", allocator, failure, false, true, c, held_file_system_pread)
}

@(private)
read_ticket_file :: proc(
	c: ^Read_Checks, parent, fd: posix.FD, request: Held_File_Request, name: string,
	allocator: mem.Allocator, failure: ^Held_File_Failure,
) -> (Held_File_Observation, Held_File_Error) {
	return held_file_observe(parent, fd, request, name, allocator, failure, true, true, c, held_file_system_pread)
}
