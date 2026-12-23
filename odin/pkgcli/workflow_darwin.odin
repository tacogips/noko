#+build darwin
// File and stream adapter of `workflow manifest validate`.
package pkgcli

import "core:fmt"
import "core:strings"
import "core:sys/posix"

// The reference bounds root manifests at 16 MiB. The bound also stops reads
// of endless files.
@(private)
WORKFLOW_MANIFEST_LIMIT :: 16 * 1024 * 1024

@(private)
os_failure :: proc() -> string {
	code := posix.errno()
	return fmt.aprintf("%s (os error %d)", posix.strerror(code), int(code))
}

// Reads exactly the requested file. Links are followed as in the reference.
@(private)
read_manifest_file :: proc(_: rawptr, path: string) -> (bytes: []u8, failure: string) {
	if strings.index_byte(path, 0) >= 0 {return nil, "file name contained an unexpected NUL byte"}
	name := strings.clone_to_cstring(path)
	fd := posix.open(name, {.CLOEXEC})
	if fd < 0 {return nil, os_failure()}
	defer posix.close(fd)
	data := make([dynamic]u8)
	chunk: [4096]u8
	for {
		n := posix.read(fd, raw_data(chunk[:]), uint(len(chunk)))
		if n < 0 {
			if posix.errno() == .EINTR {continue}
			return nil, os_failure()
		}
		if n == 0 {break}
		if len(data) + int(n) > WORKFLOW_MANIFEST_LIMIT {return nil, "manifest exceeds 16 MiB"}
		append(&data, ..chunk[:int(n)])
	}
	return data[:], ""
}

// The command over the local file system. Destroy result.streams once.
workflow_run :: proc(args: []string, cwd: string, allocator := context.allocator) -> Workflow_Result {
	return workflow_execute(args, cwd, Workflow_Reader{read = read_manifest_file}, allocator)
}

workflow_process_main :: proc(args: []string) -> int {
	buf: [posix.PATH_MAX]u8
	if posix.getcwd(raw_data(buf[:]), len(buf)) == nil {
		write_all(2, "cannot resolve the working directory\n")
		return 1
	}
	result := workflow_run(args, string(cstring(raw_data(buf[:]))))
	defer outcome_destroy(&result.streams)
	if !write_all(1, result.streams.out) {
		write_all(2, "writing the result failed\n")
		return 1
	}
	write_all(2, result.streams.err)
	return result.streams.code
}
