#![cfg(not(target_os = "macos"))]

use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_native::{
    CalendarEventDto, CalendarFilter, NativeCapabilities, PhoneActionKind, ReminderDto,
};

#[test]
fn native_domains_are_unavailable_off_macos() {
    let native = <dyn NativeCapabilities>::default_platform();
    let filter = CalendarFilter::default();
    let event = CalendarEventDto::default();
    let reminder = ReminderDto::default();
    let results = [
        native.calendar_sources().map(|_| ()),
        native.calendar_list().map(|_| ()),
        native.calendar_events(&filter).map(|_| ()),
        native.calendar_reminders(&filter).map(|_| ()),
        native.calendar_save(&event).map(|_| ()),
        native.calendar_remove("id"),
        native.calendar_save_reminder(&reminder).map(|_| ()),
        native.calendar_remove_reminder("id"),
        native.contacts_search("Ada").map(|_| ()),
        native.ax_snapshot().map(|_| ()),
        native
            .phone_action(PhoneActionKind::Place, "123")
            .map(|_| ()),
        native.audio_devices().map(|_| ()),
    ];
    for result in results {
        assert_eq!(result, Err(AppleError::PlatformUnavailable));
    }
}
