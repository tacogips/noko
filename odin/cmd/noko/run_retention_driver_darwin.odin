#+build darwin
package main

import gs "../../gcsweep"
import gsr "../../gcsweep/remove"
import "core:os"
import "core:sys/posix"

// Keep vet aware of the imports used only by non-shipping driver code.
@(private = "file")
gc_auto_driver_imports :: proc() {
	_ = gs.parse_bounded
	_ = os.exit
	_ = posix.poll
}

// The offline driver can cut existing removal boundaries and the new
// reservation boundaries. Neither the clock nor these cuts exist in a normal
// production binary.
when #config(GC_AUTOMATIC_DRIVER, false) && gsr.FAULTS {

	@(private)
	gc_auto_driver_fault :: proc(point: gsr.Fault_Point, _: string) -> bool {
		request, _ := gc_env("NOKO_TEST_GC_FAULT")
		#partial switch point {
		case .Automatic_Before_Write: return request != "write"
		case .Automatic_After_Close: return request != "close"
		case .Automatic_Before_Sync: if request == "stamp_sync" {os.exit(86)}
		case .Automatic_Before_Parent_Sync: if request == "parent_sync" {os.exit(86)}
		case .Before_Commit: if request == "before_commit" {os.exit(86)}
		case .After_Commit: if request == "after_commit" {os.exit(86)}
		case .Before_Marker: if request == "before_marker" {os.exit(86)}
		case .Before_Rmdir: if request == "before_rmdir" {os.exit(86)}
		}
		return true
	}
}

when #config(GC_AUTOMATIC_DRIVER, false) {

	@(private)
	gc_auto_driver_barrier :: proc(stage: string) -> bool {
		want, _ := gc_env("NOKO_TEST_GC_BARRIER")
		if want != stage {return true}
		read_text, _ := gc_env("NOKO_TEST_GC_RELEASE_FD")
		write_text, _ := gc_env("NOKO_TEST_GC_READY_FD")
		read_value, read_ok := gs.parse_bounded(read_text, 3, u64(max(i32)))
		write_value, write_ok := gs.parse_bounded(write_text, 3, u64(max(i32)))
		if !read_ok || !write_ok || read_value == write_value {return false}
		release, ready := posix.FD(read_value), posix.FD(write_value)
		byte: u8 = 'R'
		sent := posix.write(ready, &byte, 1) == 1
		sent = posix.close(ready) == .OK && sent
		waiter := posix.pollfd{fd = release, events = {.IN}}
		received := sent && posix.poll(&waiter, 1, 20_000) == 1 &&
		            posix.read(release, &byte, 1) == 1 && byte == 'R'
		return posix.close(release) == .OK && received
	}
}
