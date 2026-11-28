//! Transport observation events.
use crate::Stage;
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    AttemptStart,
    DnsStart,
    DnsDone(bool),
    ConnectStart,
    ConnectDone(bool),
    TlsStart,
    TlsDone,
    TlsFailed,
    ConnHandedOver(bool),
    WroteHeaders,
    WroteRequest(bool),
    GotFirstResponseByte,
}
impl Event {
    pub(crate) fn stage(self) -> Stage {
        match self {
            Self::AttemptStart => Stage::None,
            Self::DnsStart | Self::DnsDone(_) => Stage::Dns,
            Self::ConnectStart | Self::ConnectDone(_) => Stage::Connect,
            Self::TlsStart | Self::TlsDone | Self::TlsFailed => Stage::Tls,
            Self::ConnHandedOver(_) | Self::WroteHeaders => Stage::RequestWriting,
            Self::WroteRequest(_) => Stage::RequestWritten,
            Self::GotFirstResponseByte => Stage::Response,
        }
    }
}
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ErrInfo {
    pub is_context: bool,
    pub is_dns: bool,
}
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Attempt {
    pub stage: Stage,
    pub reused: bool,
}
