// The JavaScript for Automation programs. They are constants: user text reaches
// them only as the JSON object `input` (input.odin). Each body returns its value
// or throws {noko: reason, number: n}. No body in this file writes to an app; those
// in change_scripts.odin call will() directly before they do.
package connector_apple

// Script text: "const input = {...};\n" + SCRIPT_HEAD + body + SCRIPT_TAIL.
// The result is ASCII, so the encoding of standard output does not matter.
@(private)
SCRIPT_HEAD :: `const ascii = text => text.replace(/[\u007f-\uffff]/g, c => '\\u' + ('000' + c.charCodeAt(0).toString(16)).slice(-4));
const result = (function () {
  const refuse = (reason, number) => { throw {noko: reason, number: number || 0}; };
  let touched = false;
  const will = () => { touched = true; };
  const str = x => (x === null || x === undefined) ? '' : String(x);
  const page = (rows, make) => {
    if (input.offset > 0 && input.offset >= rows.length) refuse('changed');
    const end = input.offset + input.first;
    return {items: rows.slice(input.offset, end).map(make), more: rows.length > end};
  };
  const same = (...lists) => { if (lists.some(l => l.length !== lists[0].length)) refuse('changed'); };
  try {
    return {ok: true, value: (function () {
`

@(private)
SCRIPT_TAIL :: `
    })()};
  } catch (e) {
    if (e && e.noko) return {ok: false, untouched: !touched, reason: e.noko, number: e.number};
    const quoted = /\((-\d+)\)/.exec(String(e));
    return {ok: false, untouched: !touched, reason: 'event', number: Number(e && e.errorNumber) || (quoted ? Number(quoted[1]) : 0)};
  }
})();
ascii(JSON.stringify(result));
`

// EventKit. The status check comes first and never asks: without it EventKit
// answers a refused read with an empty list.
@(private)
EVENTKIT :: `
ObjC.import('EventKit'); ObjC.import('Foundation');
const nil = x => !x || (typeof x.isNil === 'function' && x.isNil());
const text = x => nil(x) ? '' : String(ObjC.unwrap(x));
const list = x => nil(x) ? [] : (ObjC.unwrap(x) || []);
const flag = (...values) => {
  for (const v of values) if (typeof v === 'boolean' || typeof v === 'number') return Boolean(v);
  refuse('native');
};
const iso = seconds => new Date(seconds * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
const access = type => {
  const state = Number($.EKEventStore.authorizationStatusForEntityType(type));
  if (state !== 3) refuse('permission', state);
};
const order = (a, b) => a < b ? -1 : a > b ? 1 : 0;
const chosen = (store, type) => input.source === null ? null
  : list(store.calendarsForEntityType(type)).filter(c => !nil(c.source) && text(c.source.title) === input.source);
`

@(private)
CALENDAR_SOURCES :: EVENTKIT + `
access(0);
const store = $.EKEventStore.alloc.init;
return list(store.sources).map(s => text(s.title));
`

@(private)
CALENDAR_LIST :: EVENTKIT + `
access(0);
const store = $.EKEventStore.alloc.init;
return list(store.calendarsForEntityType(0)).map(c => text(c.title));
`

// input: source, start, end (milliseconds), offset, first. EventKit does not
// sort, so the rows are ordered by start and identifier before the page is cut.
@(private)
CALENDAR_EVENTS :: EVENTKIT + `
access(0);
const store = $.EKEventStore.alloc.init;
const calendars = chosen(store, 0);
if (calendars && calendars.length === 0) return page([], x => x);
const date = ms => $.NSDate.dateWithTimeIntervalSince1970(ms / 1000);
const found = list(store.eventsMatchingPredicate(
  store.predicateForEventsWithStartDateEndDateCalendars(date(input.start), date(input.end), calendars)));
const rows = found.map(e => ({e: e, at: e.startDate.timeIntervalSince1970, id: text(e.eventIdentifier)}));
rows.sort((a, b) => a.at - b.at || order(a.id, b.id));
return page(rows, r => ({id: r.id, title: text(r.e.title), start: iso(r.at),
  end: iso(r.e.endDate.timeIntervalSince1970), all_day: flag(r.e.allDay, r.e.isAllDay)}));
`

// input: source, start, end (milliseconds or null), offset, first. With a bound,
// the due date decides, else the completion date; an undated reminder is left out.
@(private)
REMINDERS_LIST :: EVENTKIT + `
access(1);
const store = $.EKEventStore.alloc.init;
const calendars = chosen(store, 1);
if (calendars && calendars.length === 0) return page([], x => x);
let done = false, found = null;
const finished = ObjC.block('void', ['id'], function (items) { found = items; done = true; });
store.fetchRemindersMatchingPredicateCompletion(store.predicateForRemindersInCalendars(calendars), finished);
for (let i = 0; i < 100 && !done; i++) delay(0.1);
if (!done) refuse('timeout');
const rows = list(found).map(r => {
  const parts = r.dueDateComponents;
  const date = nil(parts) ? null : $.NSCalendar.currentCalendar.dateFromComponents(parts);
  const due = nil(date) ? null : date.timeIntervalSince1970;
  const at = due !== null || nil(r.completionDate) ? due : r.completionDate.timeIntervalSince1970;
  return {r: r, due: due, at: at, id: text(r.calendarItemIdentifier)};
}).filter(x => (input.start === null && input.end === null) || (x.at !== null
  && (input.start === null || x.at * 1000 >= input.start) && (input.end === null || x.at * 1000 < input.end)));
rows.sort((a, b) => (a.at === null ? 1 : 0) - (b.at === null ? 1 : 0) || (a.at || 0) - (b.at || 0) || order(a.id, b.id));
return page(rows, x => ({id: x.id, title: text(x.r.title), completed: flag(x.r.completed, x.r.isCompleted),
  due: x.due === null ? null : iso(x.due)}));
`

@(private)
NOTES_ACCOUNTS :: `
return Application('Notes').accounts().map(x => ({id: str(x.id()), name: str(x.name())}));
`

// input: account or null for all.
@(private)
NOTES_FOLDERS :: `
const app = Application('Notes');
const accounts = input.account === null ? app.accounts() : [app.accounts.byId(input.account)];
return accounts.flatMap(a => a.folders().map(x => ({id: str(x.id()), name: str(x.name())})));
`

// Two events are not one snapshot: the notes can be reordered between them. Only
// the identifiers are read together for what is returned, and every other value
// of a row is read from the note of that identifier. A note that left meanwhile
// is a change.
@(private)
NOTE_OF :: `
const own = read => {
  try { return read(); } catch (e) {
    if (e && e.errorNumber === -1728) refuse('changed');
    throw e;
  }
};
`

// input: folder, offset, first.
@(private)
NOTES_LIST :: NOTE_OF + `
const notes = Application('Notes').folders.byId(input.folder).notes;
return page(notes.id(), id => own(() => {
  const note = notes.byId(id), date = note.modificationDate();
  return {id: str(id), name: str(note.name()), modificationDate: date ? date.toISOString() : null};
}));
`

// input: id, limit.
@(private)
NOTES_GET :: `
const note = Application('Notes').notes.byId(input.id);
const body = str(note.body());
if (body.length > input.limit) refuse('too_large');
return {id: str(note.id()), name: str(note.name()), body: body};
`

// input: query, offset, first, limit, output. One event reads every body, so no note
// costs an event unless it is a hit of the page. The identifiers come first, in
// their own event: a note is at most one hit, so a positive offset that is not
// below their number is a change, and no body is read for it. The position of a body only proposes an
// identifier: the hit is read again from that note. Matching stops at the first
// hit behind the page, and only the identifiers of the page are kept. A snippet
// has at most 40 units on each side of the hit; an edge that would cut a UTF-16
// pair moves inward, which the match itself never does.
// A hit of the page whose body is over `limit` UTF-8 bytes, the limit of `notes
// get`, is too large. When the bulk answer already shows it, no note is read by
// identifier. A note that grew after the bulk event is judged on the value read
// from it: that read has already delivered the whole body, and only then is the
// page refused, before the body is matched, also when it lost the query. Skipped
// hits and the one behind the page are not judged.
// Every snippet holds the query, so a reply holds it at least once per picked
// hit. When that alone is over `output`, the parent's limit on the reply, no note
// is read by identifier. Then `size` is the shortest success the picked ids can
// still produce, as SCRIPT_TAIL writes it: empty names, and the query as each
// snippet. A hit adds what its snippet has beyond the query before its name is
// read, then its name before the next body, and `size` over `output` refuses the
// page at once. What is added is counted unit by unit, without an encoded copy.
// No size bounds either delivery (CONNECT-A1-016 part B).
@(private)
NOTES_SEARCH :: NOTE_OF + `
const notes = Application('Notes').notes;
const ids = notes.id();
if (input.offset > 0 && input.offset >= ids.length) refuse('changed');
const bodies = notes.body();
same(ids, bodies);
const found = body => typeof body === 'string' ? body.indexOf(input.query) : -1;
const paired = (body, i) => i > 0 && i < body.length
  && body.charCodeAt(i - 1) >= 0xd800 && body.charCodeAt(i - 1) <= 0xdbff
  && body.charCodeAt(i) >= 0xdc00 && body.charCodeAt(i) <= 0xdfff;
// Counts without an encoded copy. A UTF-16 unit is 1 to 3 bytes, a pair is 4, so
// more units than the limit are too large without being looked at.
const bounded = body => {
  if (body.length > input.limit) refuse('too_large');
  if (body.length * 3 <= input.limit) return;
  let bytes = 0;
  for (let i = 0; i < body.length && bytes <= input.limit; i++) {
    const unit = body.charCodeAt(i);
    if (paired(body, i + 1)) { bytes += 4; i++; }
    else bytes += unit < 0x80 ? 1 : unit < 0x800 ? 2 : 3;
  }
  if (bytes > input.limit) refuse('too_large');
};
const picked = [];
let hits = 0, more = false;
for (let i = 0; i < ids.length; i++) {
  const body = bodies[i];
  if (found(body) < 0 || hits++ < input.offset) continue;
  if (picked.length === input.first) { more = true; break; }
  bounded(body);
  picked.push(ids[i]);
}
if (input.offset > 0 && picked.length === 0) refuse('changed');
const quoted = ascii(JSON.stringify(input.query)).length;
if (picked.length * (quoted - 2) > input.output) refuse('too_large');
let size = 0;
const grow = count => { size += count; if (size > input.output) refuse('too_large'); };
// What JSON.stringify and then ascii() write for each UTF-16 unit inside quotes;
// each half of a pair and a lone surrogate are six.
const written = text => {
  for (let i = 0; i < text.length; i++) {
    const unit = text.charCodeAt(i);
    grow(unit === 34 || unit === 92 || unit === 8 || unit === 9 || unit === 10 || unit === 12 || unit === 13 ? 2
      : unit < 32 || unit >= 0x7f ? 6 : 1);
  }
};
grow(ascii(JSON.stringify({ok: true, value: {more: more, items: []}})).length + Math.max(0, picked.length - 1));
for (const id of picked) {
  grow('{"id":"","name":"","snippet":}'.length + quoted);
  written(str(id));
}
const snippet = (body, at) => {
  let from = Math.max(0, at - 40), to = Math.min(body.length, at + input.query.length + 40);
  if (paired(body, from)) from++;
  if (paired(body, to)) to--;
  return body.slice(from, to);
};
return {more: more, items: picked.map(id => own(() => {
  const note = notes.byId(id), body = note.body();
  if (typeof body !== 'string') refuse('changed');
  bounded(body);
  const at = found(body);
  if (at < 0) refuse('changed');
  const part = snippet(body, at);
  size -= quoted - 2;
  written(part);
  const name = str(note.name());
  written(name);
  return {id: str(id), name: name, snippet: part};
}))};
`

@(private)
MAIL_ACCOUNTS :: `
return Application('Mail').accounts().map(a => ({id: str(a.id()), name: str(a.name())}));
`

// input: account or null for all accounts and the local mailboxes. The
// identifier is what mailbox_parse reads back.
@(private)
MAIL_MAILBOXES :: `
const app = Application('Mail');
const segment = s => s === '.' || s === '..' ? s.replace(/\./g, '%2E') : encodeURIComponent(s);
const collect = (boxes, above, account, scheme) => boxes.flatMap(m => {
  const name = str(m.name()), path = above.concat([name]);
  const id = scheme + '://' + encodeURIComponent(account) + '/' + path.map(segment).join('/');
  return [{id: id, name: name, account: account}, ...collect(m.mailboxes(), path, account, scheme)];
});
const accounts = app.accounts().filter(a => input.account === null || str(a.id()) === input.account);
if (input.account !== null && accounts.length === 0) refuse('not_found');
const result = accounts.flatMap(a => {
  const kind = str(a.accountType()).toLowerCase();
  return collect(a.mailboxes(), [], str(a.id()), kind.includes('exchange') || kind.includes('ews') ? 'ews' : 'imap');
});
return input.account === null ? result.concat(collect(app.mailboxes(), [], '', 'local')) : result;
`

// input: account or null for a local mailbox, path, offset, first. The subject
// is read by identifier, so a message that arrives meanwhile cannot shift it.
@(private)
MAIL_MESSAGES :: `
const app = Application('Mail');
let box = input.account === null ? app : app.accounts.byId(input.account);
for (const name of input.path) box = box.mailboxes.byName(name);
const messages = box.messages, total = messages.length, end = input.offset + input.first;
if (input.offset > 0 && input.offset >= total) refuse('changed');
const items = [];
for (let i = input.offset; i < Math.min(total, end); i++) {
  const id = messages.at(i).id();
  items.push({id: str(id), subject: str(messages.byId(id).subject())});
}
return {items: items, more: total > end};
`

// input: id (a number), limit.
@(private)
MAIL_GET :: `
const app = Application('Mail');
const find = boxes => {
  for (const b of boxes) {
    const m = b.messages.byId(input.id);
    if (m.exists()) return m;
    const nested = find(b.mailboxes());
    if (nested) return nested;
  }
  return null;
};
let message = null;
for (const a of app.accounts()) { message = find(a.mailboxes()); if (message) break; }
if (!message) message = find(app.mailboxes());
if (!message) refuse('not_found');
if (Number(message.messageSize()) > input.limit) refuse('too_large');
return {id: str(message.id()), subject: str(message.subject()), source: str(message.source())};
`

// Reads the current states. None of these calls shows a dialog.
@(private)
PERMISSIONS_STATUS :: `
ObjC.import('EventKit'); ObjC.import('Contacts'); ObjC.import('AVFoundation'); ObjC.import('ApplicationServices');
return {calendar: Number($.EKEventStore.authorizationStatusForEntityType(0)),
  reminders: Number($.EKEventStore.authorizationStatusForEntityType(1)),
  contacts: Number($.CNContactStore.authorizationStatusForEntityType(0)),
  microphone: Number($.AVCaptureDevice.authorizationStatusForMediaType($.AVMediaTypeAudio)),
  accessibility: Boolean($.AXIsProcessTrusted())};
`

// input: type (0 calendar, 1 reminders). Shows the macOS dialog when the state
// is undetermined, and returns the state afterwards.
@(private)
REQUEST_EVENTKIT :: `
ObjC.import('EventKit');
const state = () => Number($.EKEventStore.authorizationStatusForEntityType(input.type));
if (state() === 3) return state();
const store = $.EKEventStore.alloc.init;
let done = false;
const finished = ObjC.block('void', ['bool', 'id'], function () { done = true; });
if (store.respondsToSelector('requestFullAccessToEventsWithCompletion:')) {
  if (input.type === 0) store.requestFullAccessToEventsWithCompletion(finished);
  else store.requestFullAccessToRemindersWithCompletion(finished);
} else {
  store.requestAccessToEntityTypeCompletion(input.type, finished);
}
for (let i = 0; i < 1200 && !done; i++) delay(0.1);
if (!done) refuse('timeout');
return state();
`

// input: app, 'Notes' or 'Mail'. The first event to an app makes macOS ask.
@(private)
REQUEST_AUTOMATION :: `
Application(input.app).accounts.length;
return 3;
`
