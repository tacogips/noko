//! JXA scripts for the Clock accessibility interface.
use crate::AlarmInput;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_osa::frame_write_script;
use serde::Serialize;

pub(crate) fn literal<T: Serialize + ?Sized>(value: &T) -> Result<String, AppleError> {
    serde_json::to_string(value)
        .map_err(|_| AppleError::coded(ErrorCode::InvalidArgument, "Invalid alarm input"))
}

// Resolve the label again inside the write script so a changed list cannot silently
// redirect the operation. Accessibility elements are addressed by their labels.
const SETUP: &str = r#"const sys = Application('System Events');
const app = sys.applicationProcesses.byName('Clock');
const win = app.windows[0];
const rows = () => win.groups.whose({description: 'Alarm'})();
const labelOf = row => String(row.staticTexts[0].value());
function select(label) {
  const matches = rows().filter(row => labelOf(row) === label);
  if (matches.length !== 1) throw Error('Alarm selector no longer identifies one alarm');
  return matches[0];
}
"#;

#[must_use]
pub fn alarms() -> String {
    format!(
        "{SETUP}JSON.stringify(rows().map(row => ({{label: labelOf(row), time: String(row.staticTexts[1].value()), enabled: Boolean(row.checkboxes[0].value())}})));\n"
    )
}

fn write(body: &str) -> String {
    frame_write_script(&format!("{SETUP}{body}"))
}

pub fn create(input: &AlarmInput) -> Result<String, AppleError> {
    let input = literal(input)?;
    Ok(write(&format!(
        r#"const input = {input};
appleGatewayWillWrite();
win.buttons.byName('Add Alarm').click();
const sheet = win.sheets[0];
sheet.textFields.byName('Label').value = input.label;
sheet.textFields.byName('Time').value = input.time;
sheet.buttons.byName('Save').click();
"#
    )))
}

pub fn toggle(label: &str, enabled: bool) -> Result<String, AppleError> {
    let label = literal(label)?;
    Ok(write(&format!(
        r#"const row = select({label});
const target = {enabled};
if (Boolean(row.checkboxes[0].value()) !== target) {{
  appleGatewayWillWrite();
  row.checkboxes[0].click();
}}
"#
    )))
}

pub fn update(label: &str, input: &AlarmInput) -> Result<String, AppleError> {
    let label = literal(label)?;
    let input = literal(input)?;
    Ok(write(&format!(
        r#"const row = select({label});
const input = {input};
appleGatewayWillWrite();
row.buttons.byName('Edit').click();
const sheet = win.sheets[0];
sheet.textFields.byName('Label').value = input.label;
sheet.textFields.byName('Time').value = input.time;
sheet.buttons.byName('Save').click();
"#
    )))
}

pub fn delete(label: &str) -> Result<String, AppleError> {
    let label = literal(label)?;
    Ok(write(&format!(
        r#"const row = select({label});
appleGatewayWillWrite();
row.buttons.byName('Delete').click();
"#
    )))
}
