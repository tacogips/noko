#+build darwin
package main

import host "../../../odin/noderun/host"
import fr "../../../odin/flowrun"
import pr "../../../odin/pluginrun"
import "core:c/libc"
import "core:fmt"
import "core:os"

ID :: 4242
HOST_DIR :: "/h-0000000000001092"

Fault :: struct {
	mode, root, from, to, from2, to2: string,
}

swap :: proc(f: ^Fault) {
	if f.from == "" || os.rename(f.from, f.to) != nil {os.exit(90)}
	if f.from2 != "" && os.rename(f.from2, f.to2) != nil {os.exit(91)}
}

prepared :: proc(ctx: rawptr, source, root: string, id: u64) {
	f := (^Fault)(ctx)
	f.root = root
	switch f.mode {
	case "prepared": swap(f)
	case "capture":
		bytes, err := os.read_entire_file(source, context.allocator)
		if err != nil {os.exit(88)}
		defer delete(bytes)
		if os.write_entire_file(f.to, bytes) != nil || libc.raise(libc.SIGINT) != 0 {os.exit(89)}
	case "collision":
		path := fmt.tprintf("%s/0000000000001092", root)
		if os.make_directory(path, {.Read_User, .Write_User, .Execute_User}) != nil {os.exit(92)}
	}
}

admitted :: proc(ctx: rawptr) {
	f := (^Fault)(ctx)
	switch f.mode {
	case "admitted": swap(f)
	case "cancel":
		if libc.raise(libc.SIGINT) != 0 {os.exit(93)}
	}
}

claimed :: proc(ctx: rawptr) {
	f := (^Fault)(ctx)
	if f.mode == "claimed" {swap(f)}
}

after_execute :: proc(ctx: rawptr) {
	f := (^Fault)(ctx)
	receipt_path := fmt.tprintf("%s%s/receipt", f.root, HOST_DIR)
	switch f.mode {
	case "lose": if os.remove(receipt_path) != nil {os.exit(94)}
	case "substitute": swap(f)
	}
}

write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return fr.native_write(stream, data)
}

main :: proc() {
	args := os.args
	if len(args) == 2 && args[1] == pr.GUARD_VERB {os.exit(pr.guard_main())}
	if len(args) < 7 {os.exit(99)}
	f := Fault{mode = args[1], from = args[2], to = args[3], from2 = args[4], to2 = args[5]}
	hooks := host.Hooks{
		ctx = &f, fixed_id = ID, prepared = prepared, admitted = admitted,
		claimed = claimed, after_execute = after_execute,
	}
	fr.native_ignore_sigpipe()
	os.exit(host.run(.Rrun, args[6:], {write = write}, hooks, context.allocator))
}
