use rustix::{
    fs::{AtFlags, FileType, OFlags, StatxFlags, fcntl_getfl, fstat, statx},
    net::{
        RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags, ReturnFlags, SocketType, recvmsg,
        sockopt::{socket_peercred, socket_type},
    },
};
use std::{
    io::{self, IoSliceMut},
    os::fd::{AsFd, OwnedFd},
};

const MAX_SLOTS: usize = 8;
const MAX_MESSAGE: usize = 4 + MAX_SLOTS * 2;

fn denied() -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, "invalid broker request")
}

/// Exact maximum rights of a registered slot.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Rights {
    ReadOnly,
    Writable,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Stamp {
    dev: u64,
    ino: u64,
    mount: u64,
    uid: u32,
    gid: u32,
    mode: u32,
}
pub(crate) fn stamp(fd: impl AsFd) -> io::Result<Stamp> {
    let fd = fd.as_fd();
    if !fcntl_getfl(fd)?.contains(OFlags::PATH) {
        return Err(denied());
    }
    let stat = fstat(fd)?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Directory || stat.st_nlink == 0 {
        return Err(denied());
    }
    let x = statx(fd, "", AtFlags::EMPTY_PATH, StatxFlags::MNT_ID)?;
    if !StatxFlags::from_bits_retain(x.stx_mask).contains(StatxFlags::MNT_ID) {
        return Err(denied());
    }
    Ok(Stamp {
        dev: stat.st_dev,
        ino: stat.st_ino,
        mount: x.stx_mnt_id,
        uid: stat.st_uid,
        gid: stat.st_gid,
        mode: stat.st_mode,
    })
}

/// Directory identity pinned by trusted administrative registration.
/// Registration alone does not qualify a filesystem or guest access.
pub struct DirectorySlot {
    id: u8,
    rights: Rights,
    fd: OwnedFd,
    stamp: Stamp,
}
impl DirectorySlot {
    /// Register an administrator-selected directory descriptor and its maximum rights.
    ///
    /// This is host authority: callers must never derive the descriptor or rights
    /// from an untrusted request. Admission still verifies the peer and the exact
    /// descriptor identity, and staging requires a privileged protected root.
    pub fn new(id: u8, rights: Rights, fd: OwnedFd) -> io::Result<Self> {
        let stamp = stamp(&fd)?;
        Ok(Self {
            id,
            rights,
            fd,
            stamp,
        })
    }
}

/// A validated transfer. It grants no authority to mutate mounts.
pub struct ReceivedRequest {
    pub(crate) entries: Vec<(u8, Rights, OwnedFd, Stamp)>,
    pub(crate) peer_uid: u32,
    pub(crate) peer_gid: u32,
    pub(crate) peer_pid: i32,
}
impl ReceivedRequest {
    pub fn len(&self) -> usize {
        self.entries.len()
    }
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// Receive one bounded version-1 packet over a connected Unix seqpacket socket.
/// The service UID is trusted configuration, never a request field.
pub fn receive(
    socket: impl AsFd,
    service_uid: u32,
    slots: &[DirectorySlot],
) -> io::Result<ReceivedRequest> {
    let socket = socket.as_fd();
    let peer = socket_peercred(socket)?;
    if service_uid == 0
        || socket_type(socket)? != SocketType::SEQPACKET
        || peer.uid.as_raw() != service_uid
    {
        return Err(denied());
    }
    let mut bytes = [0u8; MAX_MESSAGE];
    let mut ancillary_storage =
        [std::mem::MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(MAX_SLOTS))];
    let mut ancillary = RecvAncillaryBuffer::new(&mut ancillary_storage);
    let msg = recvmsg(
        socket,
        &mut [IoSliceMut::new(&mut bytes)],
        &mut ancillary,
        RecvFlags::CMSG_CLOEXEC | RecvFlags::DONTWAIT,
    )?;
    let mut fds = Vec::new();
    let mut unknown = false;
    for item in ancillary.drain() {
        match item {
            RecvAncillaryMessage::ScmRights(rights) => fds.extend(rights),
            _ => unknown = true,
        }
    }
    if unknown
        || msg
            .flags
            .intersects(ReturnFlags::TRUNC | ReturnFlags::CTRUNC)
        || msg.bytes < 4
        || bytes[0..3] != *b"NB\x01"
    {
        return Err(denied());
    }
    let count = usize::from(bytes[3]);
    if count == 0 || count > MAX_SLOTS || msg.bytes != 4 + count * 2 || fds.len() != count {
        return Err(denied());
    }
    let mut entries = Vec::with_capacity(count);
    for (i, fd) in fds.into_iter().enumerate() {
        let id = bytes[4 + 2 * i];
        let rights = match bytes[5 + 2 * i] {
            0 => Rights::ReadOnly,
            1 => Rights::Writable,
            _ => return Err(denied()),
        };
        if entries.iter().any(|(seen, _, _, _)| *seen == id) {
            return Err(denied());
        }
        let mut matching = slots.iter().filter(|slot| slot.id == id);
        let slot = matching.next().ok_or_else(denied)?;
        if matching.next().is_some()
            || (rights == Rights::Writable && slot.rights != Rights::Writable)
            || stamp(&slot.fd)? != slot.stamp
            || stamp(&fd)? != slot.stamp
        {
            return Err(denied());
        }
        entries.push((id, rights, fd, slot.stamp));
    }
    Ok(ReceivedRequest {
        entries,
        peer_uid: peer.uid.as_raw(),
        peer_gid: peer.gid.as_raw(),
        peer_pid: peer.pid.as_raw_pid(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustix::{
        fs::{CWD, Mode, openat},
        net::{
            AddressFamily, SendAncillaryBuffer, SendAncillaryMessage, SendFlags, SocketFlags,
            sendmsg, socketpair,
        },
    };
    use std::io::IoSlice;

    fn dir(path: &str) -> OwnedFd {
        openat(
            CWD,
            path,
            OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap()
    }
    fn exchange(
        packet: &[u8],
        fds: &[&OwnedFd],
        expected_uid: u32,
        slots: &[DirectorySlot],
    ) -> io::Result<ReceivedRequest> {
        let (sender, receiver) = socketpair(
            AddressFamily::UNIX,
            SocketType::SEQPACKET,
            SocketFlags::CLOEXEC,
            None,
        )
        .unwrap();
        let fds: Vec<_> = fds.iter().map(|fd| fd.as_fd()).collect();
        let mut storage = [std::mem::MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(16))];
        let mut ancillary = SendAncillaryBuffer::new(&mut storage);
        if !fds.is_empty() {
            assert!(ancillary.push(SendAncillaryMessage::ScmRights(&fds)));
        }
        sendmsg(
            &sender,
            &[IoSlice::new(packet)],
            &mut ancillary,
            SendFlags::empty(),
        )
        .unwrap();
        receive(&receiver, expected_uid, slots)
    }
    #[test]
    fn rejects_wrong_peer_and_descriptor_transfer() {
        let uid = rustix::process::getuid().as_raw();
        let registered = dir("/");
        let other = dir("/tmp");
        let slots = [DirectorySlot::new(7, Rights::ReadOnly, registered).unwrap()];
        let root = dir("/");
        assert!(exchange(b"NB\x01\x01\x07\x00", &[&root], uid.wrapping_add(1), &slots).is_err());
        if uid == 0 {
            return;
        }
        assert!(exchange(b"NB\x01\x01\x07\x00", &[&root], uid, &slots).is_ok());
        assert!(exchange(b"NB\x01\x01\x07\x00", &[&other], uid, &slots).is_err());
        assert!(exchange(b"NB\x01\x01\x07\x01", &[&root], uid, &slots).is_err());
        assert!(exchange(b"NB\x01\x01\x07\x00", &[], uid, &slots).is_err());
        assert!(exchange(b"NB\x01\x01\x07\x00", &[&root, &root], uid, &slots).is_err());
        assert!(exchange(b"NB\x01\x01\x07", &[&root], uid, &slots).is_err());
        assert!(
            exchange(
                b"NB\x01\x01\x07\x00",
                &[
                    &root, &root, &root, &root, &root, &root, &root, &root, &root
                ],
                uid,
                &slots
            )
            .is_err()
        );
    }
}
