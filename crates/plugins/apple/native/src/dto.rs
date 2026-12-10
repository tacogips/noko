use serde::{Deserialize, Serialize};
/// Permission domain identifier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionDomain(pub String);
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionState {
    Granted,
    Denied,
    Undetermined,
    Unavailable,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionEntry {
    pub domain: PermissionDomain,
    pub state: PermissionState,
}
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct CalendarEventDto {
    pub id: String,
    pub title: String,
    pub start: String,
    pub end: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ReminderDto {
    pub id: String,
    pub title: String,
    pub completed: bool,
}
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct CalendarFilter {
    pub source: Option<String>,
    pub start: Option<String>,
    pub end: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ContactDto {
    pub id: String,
    pub name: String,
    pub phone_numbers: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AudioDeviceDto {
    pub id: String,
    pub name: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AxNodeDto {
    pub role: String,
    pub title: String,
    pub children: Vec<AxNodeDto>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PhoneActionKind {
    Place,
    Answer,
    Decline,
    End,
    Mute,
    Unmute,
    Hold,
    Resume,
}
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct PhoneActionResult {
    pub accepted: bool,
}
