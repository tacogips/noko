package serviceclient

import "core:sys/darwin"
import "core:sys/posix"
import "core:time"

foreign import system "system:System"
foreign system {
	@(private, link_name = "proc_pidfdinfo")
	pid_socket_info :: proc "c" (pid, fd, flavor: i32, buffer: rawptr, length: i32) -> i32 ---
}

@(private)
Loopback :: struct {
	length, family: u8,
	port: u16be,
	address: [4]u8,
	padding: [8]u8,
}

@(private)
loopback :: proc(port: u16) -> Loopback {
	return {length = size_of(Loopback), family = 2, port = u16be(port), address = {127, 0, 0, 1}}
}

@(private)
process_pin :: proc(pid: i32) -> (Pin, bool) {
	if pid <= 0 {return {}, false}
	info: darwin.proc_bsdinfo
	size := darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &info, size_of(info))
	if size != size_of(info) || info.pbi_pid != u32(pid) ||
	   info.pbi_uid != posix.geteuid() || info.pbi_start_tvsec == 0 ||
	   info.pbi_start_tvusec >= 1_000_000 {return {}, false}
	return {pid = pid, uid = u32(info.pbi_uid), start_sec = info.pbi_start_tvsec, start_usec = info.pbi_start_tvusec}, true
}

@(private)
pin_live :: proc(pin: Pin) -> bool {
	current, ok := process_pin(pin.pid)
	return ok && current == pin
}

// The public Darwin sys/proc_info.h ABI for socket_fdinfo (TCP member).
@(private)
Socket_Info :: struct #align(8) {
	before_protocol: [180]u8,
	protocol, family: i32,
	before_kind: [68]u8,
	kind: i32,
	reserved: u32,
	foreign_port, local_port: u32,
	before_flags: [16]u8,
	ip_flags: u8,
	before_foreign_address: [19]u8,
	foreign_address: [4]u8,
	before_local_address: [12]u8,
	local_address: [4]u8,
	before_tcp_state: [16]u8,
	tcp_state: i32,
	rest: [444]u8,
}

#assert(size_of(Socket_Info) == 792)
#assert(offset_of(Socket_Info, kind) == 256)
#assert(offset_of(Socket_Info, foreign_port) == 264)
#assert(offset_of(Socket_Info, foreign_address) == 308)
#assert(offset_of(Socket_Info, local_address) == 324)
#assert(offset_of(Socket_Info, tcp_state) == 344)

@(private)
socket_address :: proc(fd: posix.FD, peer: bool) -> (Loopback, bool) {
	address: Loopback
	length := posix.socklen_t(size_of(address))
	get := posix.getpeername if peer else posix.getsockname
	ok := get(fd, (^posix.sockaddr)(&address), &length) == .OK &&
	      length == size_of(address) && address.family == 2 &&
	      address.address == [4]u8{127, 0, 0, 1} && address.port != 0
	return address, ok
}

@(private)
accepted_socket :: proc(pin: Pin, local, remote: Loopback) -> (match, inspectable: bool) {
	if !pin_live(pin) {return false, false}
	Entry :: struct { fd: i32, kind: u32 }
	entries: [1024]Entry
	count := darwin.proc_pidinfo(posix.pid_t(pin.pid), .LISTFDS, 0, &entries, size_of(entries))
	if count <= 0 || count >= size_of(entries) || count % size_of(Entry) != 0 {return false, false}
	for row in entries[:count / size_of(Entry)] {
		if row.kind != 2 do continue // PROX_FDTYPE_SOCKET
		info: Socket_Info
		size := pid_socket_info(pin.pid, row.fd, 3, &info, size_of(info))
		if size != size_of(info) {return false, false}
		if info.protocol == 6 && info.family == 2 && info.kind == 2 && info.ip_flags == 1 &&
		   info.tcp_state == 4 && // TSI_S_ESTABLISHED
		   info.foreign_port == u32(transmute(u16)local.port) &&
		   info.local_port == u32(transmute(u16)remote.port) &&
		   info.foreign_address == local.address && info.local_address == remote.address {
			live := pin_live(pin)
			return live, live
		}
	}
	return false, pin_live(pin)
}

@(private)
owns_peer :: proc(fd: posix.FD, port: u16, pin: Pin, deadline: time.Tick, stop: proc() -> bool = nil, live: Live = {}) -> bool {
	local, local_ok := socket_address(fd, false)
	remote, remote_ok := socket_address(fd, true)
	if !local_ok || !remote_ok || remote.port != u16be(port) {return false}
	for time.tick_diff(time.tick_now(), deadline) > 0 && (stop == nil || !stop()) && !cancelled(live) {
		match, valid := accepted_socket(pin, local, remote)
		if match {return true}
		if !valid {return false}
		time.sleep(time.Millisecond)
	}
	return false
}
