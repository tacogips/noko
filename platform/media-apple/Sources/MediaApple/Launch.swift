import Containerization
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import CryptoKit
import Darwin
import Foundation
import Logging
import Virtualization

struct HeldStat: Equatable {
    let device: dev_t
    let inode: ino_t
    let uid: uid_t
    let gid: gid_t
    let mode: mode_t
    let links: nlink_t
    let size: off_t
    let changed, changedNanos, modified, modifiedNanos: Int

    init(_ st: stat) {
        device = st.st_dev
        inode = st.st_ino
        uid = st.st_uid
        gid = st.st_gid
        mode = st.st_mode
        links = st.st_nlink
        size = st.st_size
        changed = st.st_ctimespec.tv_sec
        changedNanos = st.st_ctimespec.tv_nsec
        modified = st.st_mtimespec.tv_sec
        modifiedNanos = st.st_mtimespec.tv_nsec
    }
}

func checkedStat(_ fd: Int32, mode: mode_t) throws -> HeldStat {
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_dev != 0, st.st_ino != 0,
        st.st_uid == geteuid(), st.st_mode == mode, st.st_size >= 0,
        (mode & S_IFMT == S_IFDIR || st.st_nlink == 1)
    else { throw ProtocolError.mismatch }
    if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
        _ = acl_free(UnsafeMutableRawPointer(acl))
        throw ProtocolError.mismatch
    }
    guard errno == ENOENT else { throw ProtocolError.io }
    return HeldStat(st)
}

func exactPath(_ fd: Int32) throws -> String {
    var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let found = bytes.withUnsafeMutableBufferPointer { fcntl(fd, F_GETPATH, $0.baseAddress!) }
    guard found == 0, bytes[0] == 47, let end = bytes.firstIndex(of: 0),
        let path = String(bytes: bytes[..<end].map { UInt8(bitPattern: $0) }, encoding: .utf8)
    else { throw ProtocolError.io }
    return path
}

func withDescriptor<T>(_ fd: Int32, _ body: (Int32) throws -> T) throws -> T {
    guard fd >= 0 else { throw ProtocolError.io }
    let result = Result { try body(fd) }
    guard close(fd) == 0 else { throw ProtocolError.io }
    return try result.get()
}

struct LocalCopies {
    let path: String
    let attempt: HeldStat
    let mount: HeldStat
    let files: [HeldStat]
    static let names = ["kernel", "init.ext4", "root.ext4", "input"]
    static let sizes: [Int64] = [512 << 20, 1 << 30, 8 << 30, 64 << 20]

    init(request: Invocation, deadline: ContinuousClock.Instant) throws {
        let attemptFD: Int32 = 3
        let lockFD: Int32 = 4
        let anchor = try exactPath(attemptFD)
        let nonce = request.nonce.map { String(format: "%02x", $0) }.joined()
        guard URL(filePath: anchor).lastPathComponent == nonce else { throw ProtocolError.mismatch }
        let held = try checkedStat(attemptFD, mode: S_IFDIR | 0o700)
        let lock = try checkedStat(lockFD, mode: S_IFREG | 0o600)
        guard try exactPath(lockFD) == anchor + "/manifest", lock.device == held.device,
            flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw ProtocolError.mismatch }
        let (inputStat, fileStats) = try withDescriptor(openat(attemptFD, "input", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) { input in
            let mountStat = try checkedStat(input, mode: S_IFDIR | 0o555)
            guard try exactPath(input) == anchor + "/input",
                try FileManager.default.contentsOfDirectory(atPath: anchor + "/input") == ["input"]
            else { throw ProtocolError.mismatch }
            let stats = try Self.names.enumerated().map { i, name in
                try withDescriptor(openat(i == 3 ? input : attemptFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)) { file in
                    let mode: mode_t = S_IFREG | (i == 3 ? 0o444 : 0o400)
                    let before = try checkedStat(file, mode: mode)
                    guard before.device == held.device, before.size > 0, before.size <= Self.sizes[i],
                        i != 3 || before.size == request.inputSize
                    else { throw ProtocolError.mismatch }
                    let expectedPath = anchor + (i == 3 ? "/input/" : "/") + name
                    guard try exactPath(file) == expectedPath else { throw ProtocolError.mismatch }
                    var hash = SHA256()
                    var remaining = before.size
                    var buf = [UInt8](repeating: 0, count: 64 * 1024)
                    while remaining > 0 {
                        try Control.check(deadline)
                        let want = Int(min(remaining, Int64(buf.count)))
                        let count = buf.withUnsafeMutableBytes { read(file, $0.baseAddress, want) }
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0, count <= want else { throw ProtocolError.io }
                        if i == 3 && request.operation.rawValue >= Operation.measure.rawValue {
                            let offset = Int(before.size - remaining)
                            guard buf.prefix(count).elementsEqual(Invocation.sentinel[offset..<(offset + count)])
                            else { throw ProtocolError.mismatch }
                        }
                        hash.update(data: Data(buf.prefix(count)))
                        remaining -= Int64(count)
                    }
                    var extra: UInt8 = 0
                    guard read(file, &extra, 1) == 0, Array(hash.finalize()) == request.hashes[i + 2],
                        try checkedStat(file, mode: mode) == before else { throw ProtocolError.mismatch }
                    return before
                }
            }
            return (mountStat, stats)
        }
        path = anchor
        attempt = held
        mount = inputStat
        files = fileStats
        try recheck()
    }

    func checkReservation(_ request: Invocation) throws {
        let manifest = try checkedStat(4, mode: S_IFREG | 0o600)
        guard try exactPath(4) == path + "/manifest", manifest.size == 133 else { throw ProtocolError.mismatch }
        var bytes = [UInt8](repeating: 0, count: 133)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeMutableBytes { pread(4, $0.baseAddress?.advanced(by: offset), 133 - offset, off_t(offset)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw ProtocolError.io }
            offset += n
        }
        var record = WireReader(bytes)
        guard try record.bytes(4) == Array("NMC1".utf8), try record.integer(1) == 2,
            try record.bytes(16) == request.nonce else { throw ProtocolError.mismatch }
        for expected in [attempt, manifest, files[0], files[1], files[2], mount, files[3]] {
            guard try record.integer(8) == UInt64(UInt32(bitPattern: expected.device)),
                try record.integer(8) == expected.inode else { throw ProtocolError.mismatch }
        }
        guard record.remaining.isEmpty else { throw ProtocolError.malformed }
    }

    func recheck() throws {
        guard try exactPath(3) == path, try checkedStat(3, mode: S_IFDIR | 0o700) == attempt
        else { throw ProtocolError.mismatch }
        try withDescriptor(openat(3, "input", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) { input in
            guard try checkedStat(input, mode: S_IFDIR | 0o555) == mount,
                try exactPath(input) == path + "/input" else { throw ProtocolError.mismatch }
            for (i, name) in Self.names.enumerated() {
                try withDescriptor(openat(i == 3 ? input : 3, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)) { file in
                    guard try checkedStat(file, mode: S_IFREG | (i == 3 ? 0o444 : 0o400)) == files[i],
                        try exactPath(file) == path + (i == 3 ? "/input/" : "/") + name
                    else { throw ProtocolError.mismatch }
                }
            }
        }
    }
}

final class PipeWriter: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private let descriptor: Int32
    private let deadline: ContinuousClock.Instant
    private var remaining: Int
    private var broken = false

    init(_ descriptor: Int32, cap: Int, deadline: ContinuousClock.Instant) {
        self.descriptor = descriptor
        self.deadline = deadline
        remaining = cap
    }

    func write(_ data: Data) throws {
        try lock.withLock {
            guard !broken, data.count <= remaining else {
                broken = true
                throw ProtocolError.overflow
            }
            do {
                try data.withUnsafeBytes {
                    try Control.write(descriptor, $0, deadline: deadline, watchingParent: true)
                }
                remaining -= data.count
            } catch {
                broken = true
                throw error
            }
        }
    }

    func close() throws {}
    var healthy: Bool { lock.withLock { !broken } }
}

struct NativeGuest: GuestProcess {
    let container: LinuxContainer
    let stdout, stderr: PipeWriter
    let settings: [UInt8]

    init(_ request: Invocation, copies: LocalCopies, deadline: ContinuousClock.Instant) throws {
        #if arch(arm64)
        guard VZVirtualMachine.isSupported else { throw ProtocolError.mismatch }
        #else
        throw ProtocolError.mismatch
        #endif
        let kernel = Kernel(path: URL(filePath: copies.path + "/kernel"), platform: .linuxArm)
        let readOnly = ["ro"]
        let inputOptions = ["ro", "nosuid", "nodev", "noexec"]
        let uid: UInt32 = 65534, gid: UInt32 = 65534
        let groups: [UInt32] = []
        let initfs = Mount.block(format: "ext4", source: copies.path + "/init.ext4",
                                destination: "/", options: readOnly, runtimeOptions: [])
        let rootfs = Mount.block(format: "ext4", source: copies.path + "/root.ext4",
                                destination: "/", options: readOnly, runtimeOptions: [])
        let mount = Mount.share(source: copies.path + "/input", destination: "/input/media",
                                options: inputOptions)
        let logger = Logger(label: "noko-media", factory: { _ in SwiftLogNoOpLogHandler() })
        let manager = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfs,
                                              rosetta: false, logger: logger)
        let cpus = Int(request.limits.cpus)
        let memory = request.limits.memoryBytes
        let pids = request.limits.pids
        let (vmMemory, wrapped) = memory.addingReportingOverflow(VMResources.guestMemoryOverhead)
        guard !wrapped else { throw ProtocolError.overflow }
        let vm = VMResources(cpus: cpus, memoryInBytes: vmMemory)
        let out = PipeWriter(STDOUT_FILENO, cap: request.stdoutCap, deadline: deadline)
        let err = PipeWriter(STDERR_FILENO, cap: request.stderrCap, deadline: deadline)
        var applied: [UInt8] = []
        container = try LinuxContainer(UUID().uuidString.lowercased(), rootfs: rootfs, vmm: manager, vm: vm, logger: logger) {
            $0.cpus = cpus
            $0.memoryInBytes = memory
            $0.virtualization = false
            $0.useInit = false
            $0.interfaces = []
            $0.sockets = []
            $0.dns = nil
            $0.hosts = nil
            $0.bootLog = nil
            let guestFilesystems = ["/dev", "/dev/pts", "/dev/shm", "/proc", "/sys", "/sys/fs/cgroup"]
            $0.mounts = $0.mounts.filter { guestFilesystems.contains($0.destination) } + [mount]
            $0.process.arguments = request.arguments
            $0.process.environmentVariables = []
            $0.process.terminal = false
            $0.process.workingDirectory = "/"
            $0.process.stdin = nil
            $0.process.stdout = out
            $0.process.stderr = err
            $0.process.user = .init(uid: uid, gid: gid, umask: nil, additionalGids: groups, username: "")
            $0.process.capabilities = LinuxCapabilities(capabilities: [])
            let limit = LinuxRLimit(kind: try LinuxRLimit.Kind("RLIMIT_NPROC"), hard: pids, soft: pids)
            $0.process.rlimits = [limit]
            let flags: [Bool] = [
                $0.interfaces.isEmpty && $0.sockets.isEmpty && $0.dns == nil,
                rootfs.options.contains("ro") && initfs.options.contains("ro"),
                inputOptions == ["ro", "nosuid", "nodev", "noexec"],
                uid == 65534 && gid == 65534, groups.isEmpty,
                $0.process.stdin == nil && !$0.process.terminal,
                !$0.virtualization && $0.process.environmentVariables.isEmpty,
            ]
            var bits: UInt8 = 0
            for (position, flag) in flags.enumerated() where flag { bits |= UInt8(1) << position }
            applied = wireBytes($0.memoryInBytes, width: 8) + wireBytes(UInt64($0.cpus), width: 2) +
                wireBytes(pids, width: 2) + [bits, UInt8(request.operation.rawValue)] +
                wireBytes(vmMemory, width: 8) + wireBytes(UInt64(cpus), width: 2) +
                wireBytes(VMResources.guestMemoryOverhead, width: 8) + wireBytes(pids, width: 2)
        }
        guard applied.count == 34 else { throw ProtocolError.mismatch }
        stdout = out
        stderr = err
        settings = applied
    }

    func create() async throws { try await container.create() }
    func start() async throws { try await container.start() }
    func wait() async throws -> UInt32 { UInt32(bitPattern: Int32(try await container.wait().exitCode)) }
    func kill() async throws { try await container.kill(.kill) }
    func stop() async throws { try await container.stop() }
}
