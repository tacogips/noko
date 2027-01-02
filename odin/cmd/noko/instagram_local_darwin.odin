package main

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import ig "../../connectors/instagram"
import host "../../connectors/instagram/host"
import spec "../../connectors/instagram/spec"
import store "../../connectors/intentstore"
import sa "../../connectors/socialauth"
import soc "../../connectors/soceffects"
import transport "../../connectors/transport"
import rh "../../runhost"

@(private)
Instagram_Local :: struct {
 app, dir, input: posix.FD,
 home, root_name: string,
 credentials: auth.Store,
 auth_env: sa.Env,
 effects: soc.Context,
 key: soc.Digest,
 deadline: time.Tick,
 cancel: transport.Cancel,
 work: ^rh.Native_Dispatch,
 metadata_only, login_enabled: bool,
 importing: ^Instagram_Import,
 pins: Instagram_Pins,
 read_pin: proc(^Instagram_Local, Instagram_Pin, ^soc.Digest) -> bool,
 challenge_seen: bool,
 challenge: [4096]u8,
 allocator: mem.Allocator,
}

@(private)
instagram_local_open :: proc(work: ^rh.Native_Dispatch, binding: bool, env: ^host.Environment, a: mem.Allocator) -> bool {
 return instagram_local_open_mode(work, binding, env, a, false)
}

@(private)
instagram_local_open_auth :: proc(command: sa.Auth_Command, env: ^host.Environment, a: mem.Allocator) -> bool {
 return instagram_local_open_mode(nil, false, env, a, command.verb == .Login)
}

@(private)
instagram_local_open_mode :: proc(work: ^rh.Native_Dispatch, binding: bool, env: ^host.Environment,
                                  a: mem.Allocator, login: bool) -> bool {
 return instagram_local_open_at(os.get_env("HOME", a), work, binding, env, a, login, instagram_trust_read)
}

// Owns the home string. The standalone executable always uses the fixed trust reader.
@(private)
instagram_local_open_at :: proc(home: string, work: ^rh.Native_Dispatch, binding: bool, env: ^host.Environment,
                                a: mem.Allocator, login: bool,
                                read_pin: proc(^Instagram_Local, Instagram_Pin, ^soc.Digest) -> bool) -> bool {
 h, err := new(Instagram_Local, a)
 if err != nil {
  if home != "" {delete(home, a)}
  return false
 }
 h^ = {app = -1, dir = -1, input = -1, work = work, metadata_only = binding, allocator = a, home = home,
       login_enabled = login, read_pin = read_pin}
 env.user = h
 keep := false
 defer if !keep {_ = instagram_local_close(env)}
 fd, opened := approot.open(h.home, .App, false)
 if opened != .Ready {return false}
 h.app = posix.FD(fd)
 app_stat: posix.stat_t
 if posix.fstat(h.app, &app_stat) != .OK || !store.private_directory(h.app) {return false}
 if !binding && work == nil {
  if posix.mkdirat(h.app, "instagram", {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return false}
 }
 h.dir = posix.openat(h.app, "instagram", {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
 if !store.private_directory(h.dir) {return false}
 h.input = posix.openat(h.dir, "inputs", {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
 if h.input >= 0 && !store.private_directory(h.input) {return false}
 path_buffer: [approot.MAX_PATH]u8
 path, located := approot.locate(h.home, .App, path_buffer[:])
 if !located {return false}
 credentials, path_err := strings.concatenate({path, "/credentials"}, a)
 if path_err != nil {return false}
 defer delete(credentials, a)
 h.root_name, path_err = strings.concatenate({path, "/instagram/inputs"}, a)
 if path_err != nil {return false}
 owner_buffer: [96]u8
 owner, clone_err := strings.clone(fmt.bprintf(owner_buffer[:], "local:%d:%d:%d",
  app_stat.st_uid, app_stat.st_dev, app_stat.st_ino), a)
 if clone_err != nil {return false}
 h.auth_env.owner = owner
 opened_credentials: auth.Status
 h.credentials, opened_credentials = auth.open(credentials, login)
 if opened_credentials != .Ok || !ig.directory_current(h.app, posix.FD(h.credentials.dir), "credentials") {return false}
 h.deadline = time.tick_add(time.tick_now(), 120*time.Second) if work == nil else work.deadline
 h.auth_env = {store = &h.credentials, owner = owner, catalog = ig.catalog, scopes_allow = ig.scopes_allow,
  now = instagram_local_clock, provider = {ctx = h, verify = instagram_provider_verify}, gate = {ctx = h, live = instagram_local_live, active = instagram_local_active, deadline = h.deadline}}
 if !instagram_signing_key(h.dir, &h.key) {
  if binding || work != nil {return false}
  fresh: soc.Digest
  defer mem.zero_explicit(&fresh, size_of(fresh))
  crypto.rand_bytes(fresh[:])
  if fresh == {} {return false}
  _ = store.publish(h.dir, "signing-v1.key", fresh[:])
  if !instagram_signing_key(h.dir, &h.key) {return false}
 }
 if h.key == {} {return false}
 h.effects = {user = h, dir = h.dir, key = &h.key, cancel = &h.cancel, deadline = h.deadline,
  live = instagram_local_live, authorize = instagram_local_authorize, wall_seconds = instagram_local_clock}
 env^ = {auth_env = &h.auth_env, effects = &h.effects, root = h.input, root_name = h.root_name,
  user = h, read_file = instagram_local_payload, private_login = instagram_private_login,
  verify_lease = instagram_lease_verified, features = instagram_local_features,
  private_challenge = instagram_local_challenge, progress = instagram_local_progress}
 keep = true
 return true
}

@(private)
instagram_local_close :: proc(env: ^host.Environment) -> bool {
 if env.user == nil {return true}
 h := (^Instagram_Local)(env.user)
 closed := !h.credentials.open || posix.close(posix.FD(h.credentials.dir)) == .OK
 h.credentials = {dir = -1}
 if h.input >= 0 {closed = posix.close(h.input) == .OK && closed}
 if h.dir >= 0 {closed = posix.close(h.dir) == .OK && closed}
 if h.app >= 0 {closed = posix.close(h.app) == .OK && closed}
 mem.zero_explicit(&h.key, size_of(h.key))
 ig.wipe(h.challenge[:])
 if h.home != "" {delete(h.home, h.allocator)}
 if h.root_name != "" {delete(h.root_name, h.allocator)}
 if h.auth_env.owner != "" {delete(h.auth_env.owner, h.allocator)}
 free(h, h.allocator)
 env^ = {}
 return closed
}

@(private)
instagram_local_clock :: proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())}

@(private)
instagram_local_active :: proc(user: rawptr) -> bool {
 h := (^Instagram_Local)(user)
 return !transport.cancelled(&h.cancel) && time.tick_diff(time.tick_now(), h.deadline) > 0 &&
        (h.work == nil || h.work.active(h.work.live_ctx))
}

@(private)
instagram_local_live :: proc(user: rawptr) -> bool {
 h := (^Instagram_Local)(user)
 if !instagram_local_active(h) {return false}
 if h.work != nil && !h.metadata_only && !h.work.live(h.work.live_ctx) {return false}
 opened, status := approot.open(h.home, .App, false)
 if status != .Ready {return false}
 same := instagram_same_dir(h.app, posix.FD(opened))
 return posix.close(posix.FD(opened)) == .OK && same &&
        ig.directory_current(h.app, h.dir, "instagram") &&
        ig.directory_current(h.app, posix.FD(h.credentials.dir), "credentials")
}

@(private)
instagram_same_dir :: proc(a, b: posix.FD) -> bool {
 x, y: posix.stat_t
 return store.private_directory(a) && store.private_directory(b) &&
        posix.fstat(a, &x) == .OK && posix.fstat(b, &y) == .OK &&
        x.st_dev == y.st_dev && x.st_ino == y.st_ino
}

@(private)
instagram_local_authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
 h := (^Instagram_Local)(user)
 if !instagram_local_active(h) || request.access.family != .Instagram ||
    spec.get(spec.ID(request.access.operation)).id == .Invalid {return false}
 if h.metadata_only && request.http_authority != "" {return false}
 attached := posix.openat(h.app, "instagram", {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
 if attached < 0 {return false}
 same := instagram_same_dir(h.dir, attached)
 if posix.close(attached) != .OK || !same {return false}
 if request.file_path != "" {
  input := posix.openat(h.dir, "inputs", {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
  if input < 0 {return false}
  same_input := instagram_same_dir(h.input, input)
  if posix.close(input) != .OK || !same_input {return false}
 }
 sealed: soc.Digest
 defer mem.zero_explicit(&sealed, size_of(sealed))
 return instagram_signing_key(h.dir, &sealed) && instagram_digest_matches(sealed, h.key)
}

@(private)
instagram_local_payload :: proc(_: rawptr, root: posix.FD, ref: soc.File_Ref, out: []u8) -> bool {
 if !spec.relative_path(ref.path) || len(out) != int(ref.length) || !store.private_directory(root) {return false}
 dir := root
 path := ref.path
 for {
  first, marker, rest := strings.partition(path, "/")
  if len(first) > 255 {
   if dir != root {_ = posix.close(dir)}
   return false
  }
  name: [256]u8
  copy(name[:], first)
  flags: posix.O_Flags = {.NOFOLLOW, .NONBLOCK, .CLOEXEC}
  if marker != "" {flags += {.DIRECTORY}}
  next := posix.openat(dir, cstring(&name[0]), flags)
  closed := dir == root || posix.close(dir) == .OK
  if next < 0 {return false}
  if !closed {
   _ = posix.close(next)
   return false
  }
  if marker == "" {
   // Host verifies the full digest against the independently pinned snapshot.
   read := store.read_open(next, out)
   return posix.close(next) == .OK && read
  }
  if !store.private_directory(next) {
   _ = posix.close(next)
   return false
  }
  dir, path = next, rest
 }
}

@(private)
instagram_signing_key :: proc(dir: posix.FD, key: ^soc.Digest) -> bool {
 bytes, read := ig.read_private(dir, "signing-v1.key", key[:], true)
 return read && len(bytes) == len(key) && key^ != {}
}
