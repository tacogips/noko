package main

import "core:c"
import "core:mem"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import ig "../../connectors/instagram"
import spec "../../connectors/instagram/spec"
import sa "../../connectors/socialauth"
import secret "../../connectors/secret"
import soc "../../connectors/soceffects"

foreign import instagram_proc "system:proc"

@(default_calling_convention = "c")
foreign instagram_proc {
 @(private, link_name = "proc_pidfdinfo")
 instagram_pidfdinfo :: proc(pid, fd, flavor: c.int, buffer: rawptr, size: c.int) -> c.int ---
}

@(private)
INSTAGRAM_CHALLENGE_BYTES :: 131072

@(private)
instagram_local_challenge :: proc(user: rawptr, command: spec.Command, binding: ^sa.Binding) -> (string, secret.Secret, bool) {
 return instagram_challenge_from((^Instagram_Local)(user), 3, command, binding)
}

@(private)
instagram_challenge_from :: proc(h: ^Instagram_Local, fd: posix.FD, command: spec.Command,
                                 binding: ^sa.Binding) -> (string, secret.Secret, bool) {
 if h.work != nil || h.metadata_only || h.challenge_seen || command.mode != .Verify ||
    command.operation != .Challenge || command.challenge_mode != "subscribe" ||
    !binding.valid || binding.need.account != command.account || binding.need.profile != .Instagram_Webhook ||
    binding.need.right.id != sa.Operation(spec.ID.Challenge) {return "", nil, false}
 h.challenge_seen = true
 return instagram_challenge_pipe(h, fd, command, binding.need.target)
}

// On Darwin, PROC_PIDFDPIPEINFO succeeds only for a pipe file object. A
// named FIFO is a vnode and fails this check, including after unlink.
@(private)
instagram_challenge_pipe :: proc(h: ^Instagram_Local, fd: posix.FD, command: spec.Command,
                                 target: string) -> (string, secret.Secret, bool) {
 pipe_info: [128]u64
 if instagram_pidfdinfo(c.int(posix.getpid()), c.int(fd), 6, &pipe_info, size_of(pipe_info)) <= 0 {
  return "", nil, false
 }
 flags := posix.fcntl(fd, .GETFL)
 input: [INSTAGRAM_CHALLENGE_BYTES+1]u8
 defer ig.wipe(input[:])
 used, read := 0, false
 if flags >= 0 && (transmute(posix.O_Flags)flags & posix.O_ACCMODE) == {} &&
    posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) == 0 &&
    posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK)) == 0 {
  used, read = instagram_challenge_read(h, fd, input[:])
 }
 if posix.close(fd) != .OK || !read || !instagram_local_active(h) {return "", nil, false}
 return instagram_challenge_decode(h, input[:used], command, target)
}

@(private)
instagram_challenge_read :: proc(h: ^Instagram_Local, fd: posix.FD, buffer: []u8) -> (int, bool) {
 used := 0
 for instagram_local_active(h) && used < len(buffer) {
  fd_event := posix.pollfd{fd = fd, events = {.IN}}
  left := time.tick_diff(time.tick_now(), h.deadline)
  if left <= 0 {return 0, false}
  ready := posix.poll(&fd_event, 1, i32(min(50, left/time.Millisecond+1)))
  if ready < 0 && posix.errno() != .EINTR {return 0, false}
  if ready <= 0 {continue}
  if fd_event.revents & {.ERR, .NVAL} != {} {return 0, false}
  if fd_event.revents & {.IN, .HUP} == {} {continue}
  rest := buffer[used:]
  count := posix.read(fd, raw_data(rest), uint(len(rest)))
  if count < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
  if count == 0 {return used, used > 0 && used <= INSTAGRAM_CHALLENGE_BYTES}
  if count < 0 || count > len(rest) {return 0, false}
  used += int(count)
 }
 return 0, false
}

@(private)
instagram_challenge_decode :: proc(h: ^Instagram_Local, bytes: []u8, command: spec.Command,
                                   target: string) -> (string, secret.Secret, bool) {
 // One fixed backing allocation holds every decoded string and tokenization
 // allocation. Wipe the full allocation on malformed input as well as success.
 scratch, err := make([]u8, 512*1024, h.allocator)
 if err != nil {return "", nil, false}
 defer delete(scratch, h.allocator)
 defer ig.wipe(scratch)
 arena: mem.Arena
 mem.arena_init(&arena, scratch)
 root, decoded := soc.decode_json(string(bytes),
   {bytes = INSTAGRAM_CHALLENGE_BYTES, depth = 1, nodes = 7, members = 6, key_bytes = 128},
   mem.arena_allocator(&arena))
 if decoded != .Valid || root.kind != .Object || len(root.keys) != 6 {return "", nil, false}
 names := [6]string{"account", "login", "targetAccount", "mode", "challenge", "presentedToken"}
 values: [6]string
 for name, i in names {
  value, found := soc.json_member(root, name)
  if !found || value.kind != .String {return "", nil, false}
  values[i] = value.text
 }
 if values[0] != command.account || values[1] != ig.login_text(command.login) ||
    values[2] != target || values[3] != command.challenge_mode ||
    len(values[4]) == 0 || len(values[4]) > len(h.challenge) || !utf8.valid_string(values[4]) ||
    !secret.visible(values[5]) {return "", nil, false}
 presented, copied := secret.make_secret(values[5], h.allocator)
 if !copied {return "", nil, false}
 n := copy(h.challenge[:], values[4])
 return string(h.challenge[:n]), presented, true
}
