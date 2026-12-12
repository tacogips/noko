//! Bounded, typed control messages for an already authenticated attempt.
//!
//! This control plane never accepts workload commands. The host
//! supplies the launch parameters and descriptor bindings before accepting a
//! message; protocol bytes can never select an engine, image, or host path.
use super::{ContainerObservation, RetirementFailure, ScopedAttempt, StageBinding, Workload};
use rustix::net::{
    RecvAncillaryBuffer, RecvFlags, ReturnFlags, SendFlags, SocketType, recvmsg, send,
    sockopt::socket_type,
};
use serde::{Deserialize, Serialize};
use std::{
    io::{self, IoSliceMut},
    os::fd::OwnedFd,
};

const MAX_PACKET: usize = 256;
/// Largest output fragment carried by one single-datagram helper reply
/// (`ReadOutput` and `Progress`).
const OUTPUT_FRAGMENT_BYTES: usize = 256;
const MAX_COMMANDS: u8 = 16;

/// Operations on a single grant-owned attempt. Unknown fields are rejected.
#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "operation", rename_all = "snake_case", deny_unknown_fields)]
pub enum HelperCommand {
    Create,
    Start,
    Cancel,
    /// Cancel, remove the exact container, and retire its stages.
    CancelAndRetire,
    /// Poll for an exited workload and capture its bounded output.
    Observe,
    /// Read at most 256 bytes from a captured output stream before retirement.
    ReadOutput {
        stderr: bool,
        offset: usize,
    },
    Settle,
    Retire,
}

/// A deliberately small reply; engine diagnostics are never sent to a peer.
#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum HelperReply {
    Completed,
    Denied,
    Pending,
    Observed {
        exit_code: i32,
        stdout_len: usize,
        stderr_len: usize,
        truncated: bool,
    },
    Output {
        bytes: Vec<u8>,
    },
    Progress {
        stderr: bool,
        bytes: Vec<u8>,
    },
    /// Side effects may have occurred and custody remains charged.
    Uncertain,
}

/// Decode one complete bounded packet; callers must reject truncated packets
/// and unexpected ancillary data at the transport boundary.
pub fn decode_helper_command(packet: &[u8]) -> io::Result<HelperCommand> {
    if packet.is_empty() || packet.len() > MAX_PACKET {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid helper packet",
        ));
    }
    // Serde's internally tagged unit variants ignore extra fields even with
    // deny_unknown_fields. Validate the object shape before decoding the enum.
    #[derive(Deserialize)]
    struct Shape {
        operation: String,
        #[serde(flatten)]
        fields: std::collections::BTreeMap<String, serde_json::Value>,
    }
    let invalid = || io::Error::new(io::ErrorKind::InvalidData, "invalid helper packet");
    let shape: Shape = serde_json::from_slice(packet).map_err(|_| invalid())?;
    if (shape.operation == "read_output"
        && (shape.fields.len() != 2
            || !shape.fields.contains_key("stderr")
            || !shape.fields.contains_key("offset")))
        || (shape.operation != "read_output" && !shape.fields.is_empty())
    {
        return Err(invalid());
    }
    serde_json::from_slice(packet).map_err(|_| invalid())
}

/// Trusted launch parameters, fixed by the host independently of protocol data.
pub struct HelperLaunch<'a> {
    pub bindings: &'a [StageBinding<'a>],
    pub destinations: &'a [&'a str],
    pub image: &'a str,
    /// Immutable process configuration supplied by the host.
    pub workload: &'a Workload,
    pub stdout_limit: usize,
    pub stderr_limit: usize,
    pub output_limit: usize,
    pub uid: u32,
    pub gid: u32,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum State {
    Initial,
    Created,
    Running,
    Cancelled,
    Settled,
    Retired,
    Uncertain,
}

/// Per-connection lifecycle, bound to the grant and its authenticated principal.
/// Dropping it before retirement leaves the durable reservation charged.
pub struct HelperSession<'a> {
    attempt: Option<ScopedAttempt<'a>>,
    launch: HelperLaunch<'a>,
    state: State,
    settlement_attempts: u8,
    cancellation_attempts: u8,
    retirement_failure: Option<RetirementFailure>,
    observation: Option<ContainerObservation>,
}
impl<'a> HelperSession<'a> {
    pub fn new(attempt: ScopedAttempt<'a>, launch: HelperLaunch<'a>) -> Self {
        Self {
            attempt: Some(attempt),
            launch,
            state: State::Initial,
            settlement_attempts: 0,
            cancellation_attempts: 0,
            retirement_failure: None,
            observation: None,
        }
    }

    /// Execute a single control operation. Failure after a mutation is
    /// conservatively uncertain. Cancellation remains available after the
    /// settlement retry budget is exhausted. Cancellation before create closes
    /// the submission gate but retains the reservation: no absence proof exists.
    pub fn execute(&mut self, command: HelperCommand) -> HelperReply {
        let permitted = match command {
            HelperCommand::Create => self.state == State::Initial,
            HelperCommand::Start => self.state == State::Created,
            HelperCommand::Cancel | HelperCommand::CancelAndRetire => matches!(
                self.state,
                State::Initial | State::Created | State::Running | State::Uncertain
            ),
            HelperCommand::Observe => self.state == State::Running && self.observation.is_none(),
            HelperCommand::ReadOutput { .. } => {
                self.observation.is_some() && self.state != State::Retired
            }
            HelperCommand::Settle => matches!(
                self.state,
                State::Created | State::Running | State::Cancelled | State::Uncertain
            ),
            HelperCommand::Retire => self.state == State::Settled,
        };
        if !permitted {
            return HelperReply::Denied;
        }
        if matches!(command, HelperCommand::CancelAndRetire) {
            if self.execute(HelperCommand::Cancel) != HelperReply::Completed
                || self.execute(HelperCommand::Settle) != HelperReply::Completed
            {
                return HelperReply::Uncertain;
            }
            return self.execute(HelperCommand::Retire);
        }
        if let HelperCommand::ReadOutput { stderr, offset } = command {
            let Some(observation) = &self.observation else {
                return HelperReply::Denied;
            };
            let data = if stderr {
                &observation.stderr
            } else {
                &observation.stdout
            };
            if offset > data.len() {
                return HelperReply::Denied;
            }
            let end = offset.saturating_add(OUTPUT_FRAGMENT_BYTES).min(data.len());
            return HelperReply::Output {
                bytes: data[offset..end].to_vec(),
            };
        }
        let budget = match command {
            HelperCommand::Cancel => Some(&mut self.cancellation_attempts),
            HelperCommand::Settle => Some(&mut self.settlement_attempts),
            _ => None,
        };
        if let Some(count) = budget {
            if *count >= MAX_COMMANDS {
                return HelperReply::Denied;
            }
            *count += 1;
        }
        let Some(attempt) = self.attempt.as_ref() else {
            return HelperReply::Denied;
        };
        match command {
            HelperCommand::Create if self.state == State::Initial => {
                self.state = State::Uncertain;
                match attempt.create_stopped_with_workload(
                    self.launch.bindings,
                    self.launch.destinations,
                    self.launch.image,
                    self.launch.uid,
                    self.launch.gid,
                    self.launch.workload,
                ) {
                    Ok(_) => {
                        self.state = State::Created;
                        HelperReply::Completed
                    }
                    Err(_) => HelperReply::Uncertain,
                }
            }
            HelperCommand::Observe if self.state == State::Running => {
                match attempt.poll_output() {
                    Ok(super::OutputPoll::Progress { stderr, bytes }) => {
                        return HelperReply::Progress { stderr, bytes };
                    }
                    Ok(super::OutputPoll::Pending) => return HelperReply::Pending,
                    Ok(super::OutputPoll::Finished) => {}
                    Err(_) => {
                        self.state = State::Uncertain;
                        return HelperReply::Uncertain;
                    }
                }
                match attempt.observe(
                    self.launch.stdout_limit,
                    self.launch.stderr_limit,
                    self.launch.output_limit,
                ) {
                    Ok(observation) => {
                        let reply = HelperReply::Observed {
                            exit_code: observation.exit_code,
                            stdout_len: observation.stdout.len(),
                            stderr_len: observation.stderr.len(),
                            truncated: observation.truncated,
                        };
                        self.observation = Some(observation);
                        reply
                    }
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => HelperReply::Pending,
                    Err(_) => HelperReply::Uncertain,
                }
            }
            HelperCommand::Start if self.state == State::Created => {
                self.state = State::Uncertain;
                if attempt
                    .configure_output_chunked(
                        self.launch.stdout_limit,
                        self.launch.stderr_limit,
                        self.launch.output_limit,
                        OUTPUT_FRAGMENT_BYTES,
                    )
                    .is_err()
                {
                    return HelperReply::Uncertain;
                }
                match attempt.start() {
                    Ok(()) => {
                        self.state = State::Running;
                        HelperReply::Completed
                    }
                    Err(_) => HelperReply::Uncertain,
                }
            }
            HelperCommand::Cancel
                if matches!(
                    self.state,
                    State::Initial | State::Created | State::Running | State::Uncertain
                ) =>
            {
                let prior = self.state;
                match attempt.cancel() {
                    Ok(()) => {
                        self.state = if prior == State::Uncertain {
                            State::Uncertain
                        } else {
                            State::Cancelled
                        };
                        HelperReply::Completed
                    }
                    Err(_) => {
                        self.state = State::Uncertain;
                        HelperReply::Uncertain
                    }
                }
            }
            HelperCommand::Settle
                if matches!(
                    self.state,
                    State::Created | State::Running | State::Cancelled | State::Uncertain
                ) =>
            {
                self.state = State::Uncertain;
                match attempt.remove_and_settle() {
                    Ok(()) => {
                        self.state = State::Settled;
                        HelperReply::Completed
                    }
                    Err(_) => HelperReply::Uncertain,
                }
            }
            HelperCommand::Retire if self.state == State::Settled => {
                let Some(attempt) = self.attempt.take() else {
                    return HelperReply::Denied;
                };
                self.state = State::Uncertain;
                match attempt.retire() {
                    Ok(()) => {
                        self.state = State::Retired;
                        HelperReply::Completed
                    }
                    Err(failure) => {
                        self.retirement_failure = Some(failure);
                        HelperReply::Uncertain
                    }
                }
            }
            _ => HelperReply::Denied,
        }
    }

    /// Recover stage cleanup witnesses after a failed retirement.
    pub fn take_retirement_failure(&mut self) -> Option<RetirementFailure> {
        self.retirement_failure.take()
    }
}

// Output reads and polling cannot exhaust the reserved cleanup operations.
struct ChannelBudget {
    controls: u8,
    reads: u16,
}
impl ChannelBudget {
    fn take(&mut self, command: &HelperCommand) -> bool {
        if matches!(
            command,
            HelperCommand::ReadOutput { .. } | HelperCommand::Observe
        ) {
            return if self.reads == 0 {
                false
            } else {
                self.reads -= 1;
                true
            };
        }
        let cleanup = matches!(
            command,
            HelperCommand::Cancel
                | HelperCommand::CancelAndRetire
                | HelperCommand::Settle
                | HelperCommand::Retire
        );
        if self.controls == 0 || (!cleanup && self.controls <= 3) {
            return false;
        }
        self.controls -= 1;
        true
    }
}

/// One connected, bounded control channel for a pre-authorized attempt.
/// No listener, path selection, or authority is created by this type. A failed
/// receive or send closes the channel; dropping it never releases custody.
pub struct HelperChannel<'a> {
    socket: OwnedFd,
    session: HelperSession<'a>,
    budget: ChannelBudget,
    closed: bool,
}

/// A rejected channel returns both the socket and the unchanged session.
pub struct ChannelSetupFailure<'a> {
    pub error: io::Error,
    pub socket: OwnedFd,
    pub session: HelperSession<'a>,
}
impl std::fmt::Debug for ChannelSetupFailure<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ChannelSetupFailure")
            .field("error", &self.error)
            .finish_non_exhaustive()
    }
}

impl<'a> HelperChannel<'a> {
    /// Bind a connected seqpacket peer to the grant's exact principal.
    pub fn new(
        socket: OwnedFd,
        session: HelperSession<'a>,
    ) -> Result<Self, Box<ChannelSetupFailure<'a>>> {
        let validation = (|| {
            if socket_type(&socket)? != SocketType::SEQPACKET {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "invalid helper peer",
                ));
            }
            session
                .attempt
                .as_ref()
                .ok_or_else(|| {
                    io::Error::new(io::ErrorKind::PermissionDenied, "invalid helper peer")
                })?
                .verify_helper_peer(&socket)
        })();
        if let Err(error) = validation {
            return Err(Box::new(ChannelSetupFailure {
                error,
                socket,
                session,
            }));
        }
        Ok(Self {
            socket,
            session,
            budget: ChannelBudget {
                controls: 64,
                reads: u16::MAX,
            },
            closed: false,
        })
    }

    /// Process one available packet. WouldBlock means no packet was available;
    /// all other transport errors permanently close this channel.
    pub fn process_one(&mut self) -> io::Result<HelperReply> {
        if self.closed {
            self.closed = true;
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "helper channel closed",
            ));
        }
        let result = self.process_packet();
        if let Err(ref error) = result
            && error.kind() != io::ErrorKind::WouldBlock
        {
            self.closed = true;
        }
        result
    }

    fn process_packet(&mut self) -> io::Result<HelperReply> {
        self.session
            .attempt
            .as_ref()
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::PermissionDenied, "helper channel closed")
            })?
            .verify_helper_peer(&self.socket)?;
        let command = receive_command(&self.socket)?;
        let reply = if self.budget.take(&command) {
            self.session.execute(command)
        } else {
            HelperReply::Denied
        };
        let bytes = serde_json::to_vec(&reply).map_err(io::Error::other)?;
        if send(
            &self.socket,
            &bytes,
            SendFlags::DONTWAIT | SendFlags::NOSIGNAL,
        )
        .map_err(|_| io::Error::other("helper reply failed"))?
            != bytes.len()
        {
            return Err(io::Error::new(
                io::ErrorKind::WriteZero,
                "helper reply incomplete",
            ));
        }
        Ok(reply)
    }

    /// Recover cleanup witnesses if retirement failed.
    pub fn take_retirement_failure(&mut self) -> Option<RetirementFailure> {
        self.session.take_retirement_failure()
    }
}

fn receive_command(socket: &OwnedFd) -> io::Result<HelperCommand> {
    let mut packet = [0u8; MAX_PACKET];
    let mut storage = [std::mem::MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(8))];
    let mut ancillary = RecvAncillaryBuffer::new(&mut storage);
    let msg = recvmsg(
        socket,
        &mut [IoSliceMut::new(&mut packet)],
        &mut ancillary,
        RecvFlags::CMSG_CLOEXEC | RecvFlags::DONTWAIT,
    )?;
    let unexpected = ancillary.drain().count() != 0;
    if unexpected
        || msg
            .flags
            .intersects(ReturnFlags::TRUNC | ReturnFlags::CTRUNC)
        || msg.bytes == 0
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid helper packet",
        ));
    }
    decode_helper_command(&packet[..msg.bytes])
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn output_and_poll_budgets_preserve_cleanup() {
        let mut budget = ChannelBudget {
            controls: 64,
            reads: 512,
        };
        for _ in 0..256 {
            assert!(budget.take(&HelperCommand::ReadOutput {
                stderr: false,
                offset: 0
            }));
        }
        for _ in 0..256 {
            assert!(budget.take(&HelperCommand::Observe));
        }
        assert!(!budget.take(&HelperCommand::Observe));
        assert!(budget.take(&HelperCommand::Cancel));
        assert!(budget.take(&HelperCommand::Settle));
        assert!(budget.take(&HelperCommand::Retire));
        for _ in 0..61 {
            assert!(budget.take(&HelperCommand::Cancel));
        }
        assert!(!budget.take(&HelperCommand::Cancel));
        let reply = HelperReply::Output {
            bytes: vec![255; 256],
        };
        assert!(serde_json::to_vec(&reply).unwrap().len() < 2048);
    }
    #[test]
    fn progress_fragment_at_the_helper_bound_fits_one_datagram() {
        let reply = HelperReply::Progress {
            stderr: true,
            bytes: vec![255; OUTPUT_FRAGMENT_BYTES],
        };
        assert_eq!(OUTPUT_FRAGMENT_BYTES, 256);
        assert!(serde_json::to_vec(&reply).unwrap().len() < 2048);
    }
    #[test]
    fn seqpacket_frames_reject_truncation_and_descriptors() {
        use rustix::net::{
            AddressFamily, SendAncillaryBuffer, SendAncillaryMessage, SocketFlags, sendmsg,
            socketpair,
        };
        use std::{io::IoSlice, os::fd::AsFd};
        let (sender, receiver) = socketpair(
            AddressFamily::UNIX,
            SocketType::SEQPACKET,
            SocketFlags::CLOEXEC,
            None,
        )
        .unwrap();
        send(&sender, &[b'x'; MAX_PACKET + 1], SendFlags::empty()).unwrap();
        assert!(receive_command(&receiver).is_err());
        let mut storage = [std::mem::MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(1))];
        let mut ancillary = SendAncillaryBuffer::new(&mut storage);
        let descriptors = [sender.as_fd()];
        assert!(ancillary.push(SendAncillaryMessage::ScmRights(&descriptors)));
        sendmsg(
            &sender,
            &[IoSlice::new(br#"{"operation":"cancel"}"#)],
            &mut ancillary,
            SendFlags::empty(),
        )
        .unwrap();
        assert!(receive_command(&receiver).is_err());
        send(&sender, br#"{"operation":"cancel"}"#, SendFlags::empty()).unwrap();
        assert_eq!(receive_command(&receiver).unwrap(), HelperCommand::Cancel);
    }
    #[test]
    fn bounded_strict_protocol() {
        assert_eq!(
            decode_helper_command(br#"{"operation":"cancel"}"#).unwrap(),
            HelperCommand::Cancel
        );
        for packet in [
            &b""[..],
            &b"{}"[..],
            &b"{\"operation\":\"start\",\"image\":\"x\"}"[..],
            &b"{\"operation\":\"other\"}"[..],
            &[b' '; MAX_PACKET + 1][..],
        ] {
            assert!(decode_helper_command(packet).is_err());
        }
    }
}
