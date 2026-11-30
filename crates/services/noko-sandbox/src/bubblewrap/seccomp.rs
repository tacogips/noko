use crate::SandboxIpcProfile;

const LOAD_WORD_ABSOLUTE: u16 = 0x20;
const JUMP_EQUAL: u16 = 0x15;
const JUMP_SET: u16 = 0x45;
const AND: u16 = 0x54;
const RETURN: u16 = 0x06;

pub(super) const KILL_PROCESS: u32 = 0x8000_0000;
pub(super) const DENY: u32 = 0x0005_0001; // SECCOMP_RET_ERRNO | EPERM
pub(super) const ALLOW: u32 = 0x7fff_0000;

const NUMBER: u32 = 0;
const ARCH: u32 = 4;
// Offsets of the low words of args[0] and args[1] in Linux seccomp_data.
const DOMAIN: u32 = 16;
const SOCKET_TYPE: u32 = 24;
const UNIX: u32 = 1;
const INET: u32 = 2;
const INET6: u32 = 10;
const STREAM: u32 = 1;
const SEQPACKET: u32 = 5;
const SOCKET_TYPE_WITHOUT_FLAGS: u32 = !(0x800 | 0x8_0000); // SOCK_NONBLOCK | SOCK_CLOEXEC

#[derive(Clone, Copy)]
pub(super) enum Architecture {
    X86_64,
    Aarch64,
}

impl Architecture {
    pub(super) const fn syscalls(self) -> (u32, u32, u32) {
        match self {
            Self::X86_64 => (0xc000_003e, 41, 53),
            Self::Aarch64 => (0xc000_00b7, 198, 199),
        }
    }
}

#[derive(Clone, Copy)]
pub(super) struct Instruction {
    code: u16,
    on_true: u8,
    on_false: u8,
    value: u32,
}

impl Instruction {
    const fn new(code: u16, on_true: u8, on_false: u8, value: u32) -> Self {
        Self {
            code,
            on_true,
            on_false,
            value,
        }
    }

    fn encode(self, bytes: &mut Vec<u8>) {
        bytes.extend(self.code.to_ne_bytes());
        bytes.extend([self.on_true, self.on_false]);
        bytes.extend(self.value.to_ne_bytes());
    }
}

const fn load(offset: u32) -> Instruction {
    Instruction::new(LOAD_WORD_ABSOLUTE, 0, 0, offset)
}

const fn equal(value: u32, on_true: u8, on_false: u8) -> Instruction {
    Instruction::new(JUMP_EQUAL, on_true, on_false, value)
}

const fn result(value: u32) -> Instruction {
    Instruction::new(RETURN, 0, 0, value)
}

fn syscall_block<const N: usize>(number: u32, block: [Instruction; N]) -> Vec<Instruction> {
    // The sizes of these literal blocks are known and checked at compile time.
    const { assert!(N <= u8::MAX as usize) };
    let mut instructions = Vec::with_capacity(N + 1);
    instructions.push(equal(number, 0, N as u8));
    instructions.extend(block);
    instructions
}

fn filter(arch: Architecture, ipc: SandboxIpcProfile, browser: bool) -> Vec<Instruction> {
    let (audit_arch, socket, socketpair) = arch.syscalls();
    let mut instructions = vec![
        load(ARCH),
        equal(audit_arch, 1, 0),
        result(KILL_PROCESS),
        load(NUMBER),
    ];
    if matches!(arch, Architecture::X86_64) {
        instructions.extend([Instruction::new(JUMP_SET, 0, 1, 0x4000_0000), result(DENY)]);
    }
    instructions.extend([
        equal(425, 2, 0), // io_uring_setup
        equal(426, 1, 0), // io_uring_enter
        equal(427, 0, 1), // io_uring_register
        result(DENY),
    ]);

    const STREAM_TEST: [Instruction; 3] = [
        load(SOCKET_TYPE),
        Instruction::new(AND, 0, 0, SOCKET_TYPE_WITHOUT_FLAGS),
        equal(STREAM, 1, 0), // skip the rejection on success
    ];
    let [load_type, mask_type, require_stream] = STREAM_TEST;
    let domain = load(DOMAIN);
    let deny = result(DENY);
    let allow = result(ALLOW);
    if ipc == SandboxIpcProfile::PluginIpc {
        instructions.extend(syscall_block(
            socket,
            [
                domain,
                equal(INET, 6, 0),
                equal(INET6, 5, 0),
                equal(UNIX, 0, 3),
                load_type,
                mask_type,
                require_stream,
                deny,
                allow,
            ],
        ));
    } else {
        instructions.extend(syscall_block(
            socket,
            [domain, equal(INET, 2, 0), equal(INET6, 1, 0), deny, allow],
        ));
    }
    if browser {
        instructions.extend(syscall_block(
            socketpair,
            [
                domain,
                equal(UNIX, 0, 4),
                load_type,
                mask_type,
                equal(STREAM, 2, 0),
                equal(SEQPACKET, 1, 0),
                deny,
                allow,
            ],
        ));
    } else {
        instructions.extend(syscall_block(
            socketpair,
            [
                domain,
                equal(UNIX, 0, 3),
                load_type,
                mask_type,
                require_stream,
                deny,
                allow,
            ],
        ));
    }
    instructions.push(allow);
    instructions
}

pub(super) fn encoded_filter(arch: Architecture, ipc: SandboxIpcProfile, browser: bool) -> Vec<u8> {
    let instructions = filter(arch, ipc, browser);
    let mut bytes = Vec::with_capacity(8 * instructions.len());
    for instruction in instructions {
        instruction.encode(&mut bytes);
    }
    bytes
}

#[cfg(target_os = "linux")]
pub(super) fn seccomp_file(
    ipc: SandboxIpcProfile,
    browser: bool,
) -> std::io::Result<std::os::fd::OwnedFd> {
    use std::io::{Seek, Write};

    use rustix::fs::{MemfdFlags, SealFlags, fcntl_add_seals, memfd_create};

    let arch = match std::env::consts::ARCH {
        "x86_64" if cfg!(target_endian = "little") => Architecture::X86_64,
        "aarch64" if cfg!(target_endian = "little") => Architecture::Aarch64,
        _ => return Err(std::io::ErrorKind::Unsupported.into()),
    };
    let fd = memfd_create(
        "noko-bwrap-seccomp",
        MemfdFlags::CLOEXEC | MemfdFlags::ALLOW_SEALING,
    )?;
    let mut file = std::fs::File::from(fd);
    file.write_all(&encoded_filter(arch, ipc, browser))?;
    file.rewind()?;
    fcntl_add_seals(
        &file,
        SealFlags::WRITE | SealFlags::GROW | SealFlags::SHRINK | SealFlags::SEAL,
    )?;
    Ok(file.into())
}
