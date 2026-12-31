package metamarketing

import "core:mem"
import "core:sys/posix"
import store "../intentstore"
import effects "../soceffects"
import spec "spec"

UPLOAD_CHUNK_BYTES :: 64 * 1024

Upload_Preview :: struct {
    file: effects.File_Ref,
    operands: Digest,
}

// A content commitment for the paused object and its exact checked file.
// The result has no transport authority or provider completion.
preview_upload :: proc(ctx: ^effects.Context, access: effects.Access, root: posix.FD,
                       id: spec.ID, input: spec.Write, path: string, max_bytes: u64,
                       a: mem.Allocator) -> (Upload_Preview, effects.Category) {
    row := spec.get(id)
    if access.family != .Meta_Marketing || access.operation != u16(id) || row.shape != .Create ||
       spec.validate(id, input) != .Valid || !paused(input.body, a) || !spec.relative_path(path) ||
       max_bytes == 0 || max_bytes > u64(max(i64)) {return {}, .Invalid}
    file, result := effects.file_preview(ctx, access, root, path, max_bytes, a)
    if result != .Complete {return {}, result}
    bytes := u64le(file.length)
    return {
        file = file,
        operands = seal("noko.meta.upload-preview.v1", row.name, input.target_account, row.edge,
                        input.body, file.path, string(file.digest[:]), string(file.identity[:]),
                        string((cast([^]u8)&bytes)[:8])),
    }, .Complete
}

// Contains one descriptor and borrows the preview's path. Open, consume and
// close in one authorized foreground operation. Do not copy an open reader.
Checked_Upload :: struct {
    fd, root: posix.FD,
    reference: effects.File_Ref,
    info: posix.stat_t,
    received: u64,
    opened: bool,
}

open_upload :: proc(ctx: ^effects.Context, access: effects.Access, root: posix.FD,
                    reference: effects.File_Ref, out: ^Checked_Upload, a: mem.Allocator) -> effects.Category {
    if out == nil || out.opened || reference.length == 0 || access.family != .Meta_Marketing {
        return .Invalid
    }
    current, state := effects.file_preview(ctx, access, root, reference.path, reference.length, a)
    if state != .Complete {return state}
    if current != reference {return .Denied}
    fd := open_relative(root, reference.path)
    if fd < 0 {return .Unsent}
    info: posix.stat_t
    if !store.private_input_stat(fd, &info) || u64(info.st_size) != reference.length ||
       checked_file_identity(&info) != reference.identity {
        return .Unsent if posix.close(fd) == .OK else .Unknown
    }
    opened := Checked_Upload{fd = fd, root = root, reference = reference, info = info, opened = true}
    if !upload_current(&opened) {return .Unsent if posix.close(fd) == .OK else .Unknown}
    out^ = opened
    return .Complete
}

@(private)
upload_current :: proc(file: ^Checked_Upload) -> bool {
    if file == nil || !file.opened {return false}
    now: posix.stat_t
    if !store.private_input_stat(file.fd, &now) || now.st_dev != file.info.st_dev ||
       now.st_ino != file.info.st_ino || now.st_size != file.info.st_size ||
       now.st_mtim != file.info.st_mtim || now.st_ctim != file.info.st_ctim {return false}
    current, found := effects.file_identity(file.root, file.reference.path)
    return found && current == file.reference.identity
}

// On failure the output contains no usable bytes. A zero-length successful
// read denotes checked EOF. Every attempt observes the original identity.
upload_read :: proc(ctx: ^effects.Context, access: effects.Access, file: ^Checked_Upload,
                    output: []u8) -> (int, bool) {
    if ctx == nil || ctx.live == nil || ctx.authorize == nil || file == nil ||
       !file.opened || len(output) == 0 || file.received > file.reference.length {return 0, false}
    request := effects.Authorization{point = .Read, access = access, file_path = file.reference.path}
    if !ctx.live(ctx.user) || !ctx.authorize(ctx.user, request) || !upload_current(file) {return 0, false}
    remaining := file.reference.length-file.received
    if remaining == 0 {return 0, true}
    width := min(int(min(remaining, UPLOAD_CHUNK_BYTES)), len(output))
    count: int
    for {
        if !ctx.live(ctx.user) {return 0, false}
        count = posix.read(file.fd, raw_data(output), uint(width))
        if count < 0 && posix.errno() == .EINTR {continue}
        break
    }
    if count <= 0 || count > width || !upload_current(file) ||
       !ctx.live(ctx.user) || !ctx.authorize(ctx.user, request) {
        mem.zero_explicit(raw_data(output), width)
        return 0, false
    }
    file.received += u64(count)
    return count, true
}

upload_close :: proc(file: ^Checked_Upload) -> bool {
    if file == nil || !file.opened {return true}
    closed := posix.close(file.fd) == .OK
    file^ = {}
    return closed
}

// Mirrors the shared file reference framing so an opened descriptor can be
// compared to its preview even if the path was replaced and restored.
@(private)
checked_file_identity :: proc(info: ^posix.stat_t) -> Digest {
    fields := [7]u64le{u64le(info.st_dev), u64le(info.st_ino), u64le(info.st_size),
                       u64le(info.st_mtim.tv_sec), u64le(info.st_mtim.tv_nsec),
                       u64le(info.st_ctim.tv_sec), u64le(info.st_ctim.tv_nsec)}
    text: [7]string
    for &field, i in fields {text[i] = string((cast(^[8]u8)&field)[:])}
    return seal("noko.social.file.v1", ..text[:])
}
