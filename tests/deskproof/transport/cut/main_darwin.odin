#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import approval "../../replay/approval"
import dd "../../../../odin/desktopdelivery"

@(private)
parse_fd :: proc(text: string) -> (posix.FD, bool) {
	if text == "" do return -1, false
	value: posix.FD
	for digit in transmute([]u8)text {
		if digit < '0' || digit > '9' do return -1, false
		next := posix.FD(digit - '0')
		if value > (max(posix.FD) - next) / 10 do return -1, false
		value = value * 10 + next
	}
	return value, true
}

@(private)
decode_hex :: proc(text: string, dest: []u8) -> bool {
	HEX :: "0123456789abcdef"
	for i in 0..<len(dest) {
		high := strings.index_byte(HEX, text[2*i])
		low := strings.index_byte(HEX, text[2*i+1])
		if high < 0 || low < 0 do return false
		dest[i] = u8(high*16 + low)
	}
	return true
}

@(private)
parse_pin :: proc(text: string) -> (dd.Bundle_Pin, bool) {
	pin: dd.Bundle_Pin
	split :: 2 * size_of(dd.ID)
	if len(text) != split + 1 + 2 * size_of(dd.Digest) || text[split] != ':' {
		return {}, false
	}
	if !decode_hex(text[:split], pin.generation[:]) ||
	   !decode_hex(text[split+1:], pin.digest[:]) ||
	   pin.generation == {} || pin.digest == {} {
		return {}, false
	}
	return pin, true
}

@(private)
run :: proc(args: []string) -> int {
	if len(args) != 4 {
		fmt.eprintln("cut field=argv expected RUN_FD B_PIN A_PIN C_PIN")
		return 2
	}
	fd, fd_ok := parse_fd(args[0])
	if !fd_ok {
		fmt.eprintln("cut field=RUN_FD expected nonnegative decimal descriptor")
		return 2
	}
	pins: [3]dd.Bundle_Pin
	names := [?]string{"B_PIN", "A_PIN", "C_PIN"}
	for &pin, i in pins {
		parsed, ok := parse_pin(args[i+1])
		if !ok {
			fmt.eprintf("cut field=%s expected nonzero 32-hex:64-hex pin\n", names[i])
			return 2
		}
		pin = parsed
	}
	// The launcher owns the inherited run descriptor and lease.
	if !approval.prepare_command_cut(fd, pins[0], pins[1], pins[2]) do return 1
	return 0
}

main :: proc() {
	os.exit(run(os.args[1:]))
}
