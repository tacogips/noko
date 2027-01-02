// The scripts that change something. As in scripts.odin they are constants and
// user text reaches them only through `input`. Each looks up its target first,
// then calls will(), then changes it once (W1, W2).
package connector_apple

// input: occurrence and id, for the scripts that change an existing event.
@(private)
EVENTKIT_CHANGE :: EVENTKIT + `
const date = ms => $.NSDate.dateWithTimeIntervalSince1970(ms / 1000);
const second = e => Math.floor(e.startDate.timeIntervalSince1970);
const eventRow = e => ({id: text(e.eventIdentifier), title: text(e.title), start: iso(e.startDate.timeIntervalSince1970),
  end: iso(e.endDate.timeIntervalSince1970), all_day: flag(e.allDay, e.isAllDay)});
const reminderRow = r => {
  const parts = r.dueDateComponents;
  const due = nil(parts) ? null : $.NSCalendar.currentCalendar.dateFromComponents(parts);
  return {id: text(r.calendarItemIdentifier), title: text(r.title), completed: flag(r.completed, r.isCompleted),
    due: nil(due) ? null : iso(due.timeIntervalSince1970)};
};
const writable = item => { if (!flag(item.calendar.allowsContentModifications)) refuse('read_only'); };
`

// The seeded defect changes the first event of a series instead of asking.
when MUTANT == "first_occurrence" {
	@(private)
	ASK_OCCURRENCE :: ""
} else {
	@(private)
	ASK_OCCURRENCE :: "if (flag(e.hasRecurrenceRules) || flag(e.detached, e.isDetached)) refuse('recurring');"
}

// A repeating event has one identifier for all its days, and eventWithIdentifier
// answers with the first one.
@(private)
EVENT_PICK :: `
access(0);
const store = $.EKEventStore.alloc.init;
const pick = () => {
  if (input.occurrence === null) {
    const e = store.eventWithIdentifier($(input.id));
    if (nil(e)) refuse('not_found');
    ` + ASK_OCCURRENCE + `
    return e;
  }
  const at = Math.floor(input.occurrence / 1000);
  const near = list(store.eventsMatchingPredicate(store.predicateForEventsWithStartDateEndDateCalendars(
    date((at - 1) * 1000), date((at + 2) * 1000), null)));
  const hits = near.filter(e => text(e.eventIdentifier) === input.id && second(e) === at);
  if (hits.length !== 1) refuse('not_found');
  return hits[0];
};
const e = pick();
writable(e);
`

// input: title, start, end (milliseconds). Adding needs no right to read.
@(private)
CALENDAR_CREATE :: EVENTKIT_CHANGE + `
const state = Number($.EKEventStore.authorizationStatusForEntityType(0));
if (state !== 3 && state !== 4) refuse('permission', state);
const store = $.EKEventStore.alloc.init;
const calendar = store.defaultCalendarForNewEvents;
if (nil(calendar)) refuse('no_default');
if (state === 3 && !flag(calendar.allowsContentModifications)) refuse('read_only');
const e = $.EKEvent.eventWithEventStore(store);
e.calendar = calendar;
e.title = $(input.title);
e.startDate = date(input.start);
e.endDate = date(input.end);
will();
if (!store.saveEventSpanCommitError(e, 0, true, null)) refuse('native');
return eventRow(e);
`

// input: id, occurrence, title or null, start and end or both null.
@(private)
CALENDAR_UPDATE :: EVENTKIT_CHANGE + EVENT_PICK + `
if (input.title !== null) e.title = $(input.title);
if (input.start !== null) { e.startDate = date(input.start); e.endDate = date(input.end); }
will();
if (!store.saveEventSpanCommitError(e, 0, true, null)) refuse('native');
return eventRow(e);
`

@(private)
CALENDAR_DELETE :: EVENTKIT_CHANGE + EVENT_PICK + `
will();
if (!store.removeEventSpanCommitError(e, 0, true, null)) refuse('native');
return true;
`

// input: title, completed.
@(private)
REMINDERS_CREATE :: EVENTKIT_CHANGE + `
access(1);
const store = $.EKEventStore.alloc.init;
const calendar = store.defaultCalendarForNewReminders;
if (nil(calendar)) refuse('no_default');
if (!flag(calendar.allowsContentModifications)) refuse('read_only');
const r = $.EKReminder.reminderWithEventStore(store);
r.calendar = calendar;
r.title = $(input.title);
r.completed = input.completed === true;
will();
if (!store.saveReminderCommitError(r, true, null)) refuse('native');
return reminderRow(r);
`

@(private)
REMINDER_PICK :: `
access(1);
const store = $.EKEventStore.alloc.init;
const r = store.calendarItemWithIdentifier($(input.id));
if (nil(r)) refuse('not_found');
writable(r);
`

// input: id, title or null, completed or null.
@(private)
REMINDERS_UPDATE :: EVENTKIT_CHANGE + REMINDER_PICK + `
if (input.title !== null) r.title = $(input.title);
if (input.completed !== null) r.completed = input.completed;
will();
if (!store.saveReminderCommitError(r, true, null)) refuse('native');
return reminderRow(r);
`

@(private)
REMINDERS_DELETE :: EVENTKIT_CHANGE + REMINDER_PICK + `
will();
if (!store.removeReminderCommitError(r, true, null)) refuse('native');
return true;
`

// input: folder, name, body.
@(private)
NOTES_CREATE :: `
const app = Application('Notes');
const folder = app.folders.byId(input.folder);
folder.id();
const note = app.Note({name: input.name, body: input.body});
will();
folder.notes.push(note);
return {id: str(note.id()), name: str(note.name())};
`

when MUTANT == "attachments_dropped" {
	@(private)
	KEEP_ATTACHMENTS :: ""
} else {
	@(private)
	KEEP_ATTACHMENTS :: "if (note.attachments.length > 0) refuse('attachments');"
}

// input: id, body. Notes drops the attachments of a note whose body is set.
@(private)
NOTES_REPLACE :: `
const note = Application('Notes').notes.byId(input.id);
note.id();
` + KEEP_ATTACHMENTS + `
will();
note.body = input.body;
return {id: str(note.id()), name: str(note.name())};
`

// input: id, folder.
@(private)
NOTES_MOVE :: `
const app = Application('Notes');
const note = app.notes.byId(input.id), folder = app.folders.byId(input.folder);
note.id();
folder.id();
will();
app.move(note, {to: folder});
return true;
`

// input: id.
@(private)
NOTES_DELETE :: `
const app = Application('Notes');
const note = app.notes.byId(input.id);
note.id();
will();
app.delete(note);
return true;
`

// input: account, name.
@(private)
NOTES_CREATE_FOLDER :: `
const app = Application('Notes');
const account = app.accounts.byId(input.account);
account.id();
const folder = app.Folder({name: input.name});
will();
account.folders.push(folder);
return {id: str(folder.id()), name: str(folder.name())};
`

// input: id.
@(private)
NOTES_DELETE_FOLDER :: `
const app = Application('Notes');
const folder = app.folders.byId(input.id);
folder.id();
will();
app.delete(folder);
return true;
`

// input: account or null for a local mailbox, path, id (a number).
@(private)
MAIL_PICK :: `
const app = Application('Mail');
const open = (account, path) => {
  let box = account === null ? app : app.accounts.byId(account);
  for (const name of path) box = box.mailboxes.byName(name);
  if (!box.exists()) refuse('not_found');
  return box;
};
const message = open(input.account, input.path).messages.byId(input.id);
if (!message.exists()) refuse('not_found');
`

// input also: value.
@(private)
MAIL_SET_READ :: MAIL_PICK + `
will();
message.readStatus = input.value;
return true;
`

@(private)
MAIL_SET_FLAGGED :: MAIL_PICK + `
will();
message.flaggedStatus = input.value;
return true;
`

// input also: to_account, to_path.
@(private)
MAIL_MOVE :: MAIL_PICK + `
const target = open(input.to_account, input.to_path);
will();
app.move(message, {to: target});
return true;
`

@(private)
MAIL_DELETE :: MAIL_PICK + `
will();
app.delete(message);
return true;
`

// input: title, body.
@(private)
NOTIFICATIONS_POST :: `
const app = Application.currentApplication();
app.includeStandardAdditions = true;
will();
app.displayNotification(input.body, {withTitle: input.title});
return true;
`

// ALARMS_VISIBLE guards the start of a script and PREFLIGHT every reading of the
// rows before a change. The seeded defect removes both.
when MUTANT == "clock_tab_ignored" {
	@(private)
	ALARMS_VISIBLE :: ""
	@(private)
	PREFLIGHT :: "const preflight = read => read();"
} else {
	@(private)
	ALARMS_VISIBLE :: "if (!add.exists()) refuse('clock');"
	@(private)
	PREFLIGHT :: "const preflight = read => shown(read);"
}

// Clock has no scripting interface: System Events reads and presses its window.
// The names are those of the English window, as in the Rust version.
@(private)
CLOCK :: `
ObjC.import('ApplicationServices');
if (!$.AXIsProcessTrusted()) refuse('permission');
const clock = Application('System Events').applicationProcesses.byName('Clock');
if (!clock.exists() || clock.windows.length === 0) refuse('clock');
const win = clock.windows.at(0);
const add = win.buttons.byName('Add Alarm');
` + ALARMS_VISIBLE + `
const rows = () => win.groups.whose({description: 'Alarm'})();
// A label that cannot be read proves neither absence nor uniqueness.
const labelOf = row => {
  const label = row.staticTexts.at(0).value();
  if (typeof label !== 'string') refuse('native');
  return label;
};
// A missing or mixed checkbox (null, 2) says neither on nor off.
const enabled = row => {
  const state = row.checkboxes.at(0).value();
  if (state === true || state === 1) return true;
  if (state === false || state === 0) return false;
  refuse('native');
};
const alarm = row => ({label: labelOf(row), time: str(row.staticTexts.at(1).value()), enabled: enabled(row)});
const named = label => rows().filter(row => labelOf(row) === label);
// What read finds, with the Alarms view shown both before and after the reading:
// another view has no alarm groups and looks like an empty list. The two checks
// do not make the reading atomic, and a view that leaves and returns between them
// is not seen.
const shown = read => {
  if (!add.exists()) refuse('clock');
  const found = read();
  if (!add.exists()) refuse('clock');
  return found;
};
` + PREFLIGHT + `
const only = label => {
  const found = preflight(() => named(label));
  if (found.length === 0) refuse('not_found');
  if (found.length > 1) refuse('ambiguous');
  return found[0];
};
// The one row with this label, read once, or null.
const sole = label => {
  const found = named(label);
  if (found.length !== 1) return null;
  const seen = alarm(found[0]);
  return seen.label === label ? seen : null;
};
// What check finds. It runs once more after the last of the 50 delays.
const settled = check => {
  for (let i = 0; ; i++) {
    const found = check();
    if (found) return found;
    if (i === 50) refuse('native');
    delay(0.1);
  }
};
// What read finds in the rows after a change. Alarms may come back while another
// view's empty list is read, so both checks of shown are needed. They are not
// removed by the seeded defect.
const confirmed = read => settled(() => win.sheets.length > 0 ? null : shown(read));
// An editor that is already open is someone else's: it is left as it is.
const vacant = () => { if (win.sheets.length > 0) refuse('clock'); };
// old is the label the opened editor must show, or null for a new alarm.
const fill = old => {
  settled(() => win.sheets.length > 0);
  if (win.sheets.length !== 1) refuse('native');
  const sheet = win.sheets.at(0);
  const field = sheet.textFields.byName('Label');
  if (old !== null && str(field.value()) !== old) refuse('native');
  field.value = input.label;
  sheet.textFields.byName('Time').value = input.time;
  sheet.buttons.byName('Save').click();
  // A sheet that closes does not prove that the time was taken: an alarm with
  // the label is confirmed only when it also shows the requested time.
  return confirmed(() => {
    const seen = sole(input.label);
    return seen && seen.time === input.time ? seen : null;
  });
};
`

@(private)
ALARMS_LIST :: CLOCK + `
return preflight(() => rows().map(alarm));
`

// input: label, time.
@(private)
ALARMS_CREATE :: CLOCK + `
if (preflight(() => named(input.label)).length > 0) refuse('exists');
vacant();
will();
add.click();
return fill(null);
`

// input: old, label, time.
@(private)
ALARMS_UPDATE :: CLOCK + `
const row = only(input.old);
if (input.label !== input.old && preflight(() => named(input.label)).length > 0) refuse('exists');
vacant();
will();
row.buttons.byName('Edit').click();
return fill(input.old);
`

// input: label, value.
@(private)
ALARMS_TOGGLE :: CLOCK + `
const row = only(input.label);
const before = preflight(() => alarm(row));
if (before.label !== input.label) refuse('native');
if (before.enabled === input.value) return before;
will();
row.checkboxes.at(0).click();
return confirmed(() => {
  const seen = sole(input.label);
  return seen && seen.enabled === input.value ? seen : null;
});
`

// input: label.
@(private)
ALARMS_DELETE :: CLOCK + `
const row = only(input.label);
will();
row.buttons.byName('Delete').click();
return confirmed(() => named(input.label).length === 0);
`

// Opens the macOS prompt when noko may not control other apps. The answer comes
// later, in System Settings, so the state is the one before the user acts.
@(private)
REQUEST_ACCESSIBILITY :: `
ObjC.import('ApplicationServices'); ObjC.import('Foundation');
if ($.AXIsProcessTrusted()) return 3;
$.AXIsProcessTrustedWithOptions($.NSDictionary.dictionaryWithObjectForKey($(true), $('AXTrustedCheckOptionPrompt')));
return 1;
`
