#+build darwin
package main

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import sc "../../../odin/searchcli"
import engine "../../../odin/searchindex/engine"
import wb "../../../odin/workboard"
import hako "../../../vendor/hako/search"

Probe :: struct {
	principal: u64,
	switch_before_release: bool,
	built: bool,
	ready, release: posix.FD,
	ok: bool,
}

authority :: proc(data: rawptr, state: ^wb.State, allocator: mem.Allocator) -> (sc.Authority, bool) {
	probe := (^Probe)(data)
	a, failure := sc.owner_authority(sc.Board_Binding{topic = "topic:ops"}, state, allocator)
	if failure != .None {return {}, false}
	a.principal, a.board.principal = probe.principal, probe.principal
	return a, true
}

observe :: proc(data: rawptr, phase: sc.Phase) {
	probe := (^Probe)(data)
	if phase == .Built {probe.built = true}
	if phase == .Before_Publish && probe.switch_before_release {probe.principal = 2}
}

barrier :: proc(ready, release: posix.FD) -> bool {
	signal: u8 = 'R'
	for {
		n := posix.write(ready, &signal, 1)
		if n == 1 {break}
		if n != -1 || posix.errno() != .EINTR {return false}
	}
	for {
		n := posix.read(release, &signal, 1)
		if n == 1 {return signal == 'G'}
		if n != -1 || posix.errno() != .EINTR {return false}
	}
}

hold_search :: proc(data: rawptr, phase: sc.Phase) {
	probe := (^Probe)(data)
	if phase == .Locked {probe.ok = barrier(probe.ready, probe.release)}
}

pin_matches :: proc(reader: ^engine.Reader, key: string) -> bool {
	_, exists := engine.reader_lookup(reader, key)
	if !exists || engine.reader_verify(reader) != .None {return false}
	for mode in engine.Mode {
		ix, failure := engine.reader_index(reader, mode)
		if failure != .None {return false}
		record, found, err := hako.get(ix, hako.Key{scope = engine.SCOPE, kind = .Document, id = key})
		defer hako.free_record(&record)
		if err != .None || !found {return false}
		want := "quartzneedle task"
		if mode == .Literal {
			encoded, ok := engine.encode_literal_limit(want, 64, context.temp_allocator)
			if !ok {return false}
			want = encoded
		}
		if record.title != want {return false}
	}
	return true
}

pin_generation :: proc(path, key: string, ready, release: posix.FD) -> bool {
	cpath, alloc_err := strings.clone_to_cstring(path, context.temp_allocator)
	if alloc_err != .None {return false}
	fd := posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	reader, failure := engine.open_reader(engine.Dir{fd = i32(fd), path = path})
	ok := false
	if failure == .None {
		info := engine.reader_info(reader)
		ok = info.generation == 1 && pin_matches(reader, key) && barrier(ready, release) &&
			engine.reader_info(reader) == info && pin_matches(reader, key)
		engine.reader_close(reader)
	}
	return posix.close(fd) == .OK && ok
}

run :: proc(args: []string) -> int {
	if len(args) < 2 {return 2}
	mode, tail := args[1], args[2:]
	probe := Probe{principal = 1}
	// lifetime: host callbacks are synchronous and borrow probe through only this call.
	host := sc.Host{data = &probe}
	switch mode {
	case "matching", "principal", "switch":
		host.authority = authority
		host.phase = observe
		if mode == "principal" {probe.principal = 2}
		probe.switch_before_release = mode == "switch"
		exit := sc.run_index(tail, 1, 2, context.allocator, &host)
		if mode == "principal" && probe.built {return 3}
		return exit
	case "crash":
		host.index_fail = proc(data: rawptr, phase: engine.Phase) -> bool {return phase == .After_Rename}
		return sc.run_index(tail, 1, 2, context.allocator, &host)
	case "locked", "pin":
		if len(tail) < 2 {return 2}
		ready, ok1 := strconv.parse_int(tail[0])
		release, ok2 := strconv.parse_int(tail[1])
		if !ok1 || !ok2 || ready < 3 || release < 3 || ready == release || ready > int(max(i32)) || release > int(max(i32)) {return 2}
		probe.ready, probe.release = posix.FD(ready), posix.FD(release)
		exit := 2
		if mode == "pin" {
			if len(tail) == 4 {
				exit = 0 if pin_generation(tail[2], tail[3], probe.ready, probe.release) else 3
			}
		} else {
			host.phase = hold_search
			exit = sc.run(tail[2:], 1, 2, context.allocator, &host)
			if !probe.ok {exit = 3}
		}
		ready_close := posix.close(probe.ready)
		release_close := posix.close(probe.release)
		return exit if ready_close == .OK && release_close == .OK else 3
	case:
		return 2
	}
}

main :: proc() {
	os.exit(run(os.args))
}
