// A fake Mac for the scripts of odin/connectors/apple, run in JavaScriptCore,
// which has no ObjC, $ or Application: a gap here is a JavaScript error and
// reaches no app. `world` is defined by the program before this text. Events the
// cases look for are printed to standard error. A change (used by
// tests/apple_write) is printed as "EVENT write KIND JSON" before it takes
// effect, and world.fail = {kind, number} throws right after that line.
(function () {
  const note = text => printErr('EVENT ' + text);
  const nil = {isNil: () => true};
  // world.trap_units: the first unit looked at in a longer string is noted and
  // throws, so that a scan of a text already known to be too large is seen.
  if (world.trap_units !== undefined) {
    const unitAt = String.prototype.charCodeAt;
    String.prototype.charCodeAt = function (i) {
      if (this.length > world.trap_units) {
        note('scan ' + this.length);
        throw new Error('scan of an oversized string');
      }
      return unitAt.call(this, i);
    };
  }
  // world.trace_search: each search in a longer string is noted.
  if (world.trace_search !== undefined) {
    const search = String.prototype.indexOf;
    String.prototype.indexOf = function (...args) {
      if (this.length > world.trace_search) note('search ' + this.length);
      return search.apply(this, args);
    };
  }
  const seconds = value => ({timeIntervalSince1970: value});
  // Keys are sorted and the line is ASCII, so the cases can compare it whole.
  const write = (kind, data) => {
    const text = JSON.stringify(data, Object.keys(data).sort())
      .replace(/[\u007f-\uffff]/g, c => '\\u' + ('000' + c.charCodeAt(0).toString(16)).slice(-4));
    note('write ' + kind + ' ' + text);
    if (world.fail && world.fail.kind === kind) throw {errorNumber: world.fail.number};
  };

  // A Save that Clock has not applied yet is applied on a later delay.
  let pendingAlarm = null;
  globalThis.delay = () => {
    if (pendingAlarm && --pendingAlarm.ticks === 0) { pendingAlarm.apply(); pendingAlarm = null; }
  };
  // With world.count_bodies the Notes traffic is noted: each bulk call for ids or
  // bodies, the number and UTF-8 bytes of the bodies a bulk call acquired, each
  // name or body read from one note, and each body looked at in a bulk answer.
  let bulk = false;
  const traced = text => { if (world.count_bodies && !bulk) note(text); };
  const acquired = values => {
    const size = v => typeof v === 'string' ? unescape(encodeURIComponent(v)).length : 0;
    note('acquired ' + values.length + ' ' + values.reduce((sum, v) => sum + size(v), 0));
  };
  const counted = values => new Proxy(values, {
    get: (list, p) => {
      if (typeof p === 'string' && /^[0-9]+$/.test(p)) note('candidate ' + p);
      return list[p];
    },
  });
  globalThis.ObjC = {import: () => {}, unwrap: x => x, block: (result, args, f) => f};

  const state = Object.assign({'0': 3, '1': 3}, world.state);
  const calendars = (world.calendars || []).map((c, i) => ({
    index: i, type: c.type || 0, title: c.title, source: {title: c.source}, allowsContentModifications: !c.fixed,
  }));
  const eventOf = e => ({
    eventIdentifier: e.id, title: e.title, startDate: seconds(e.start), endDate: seconds(e.end), allDay: e.allDay,
    calendar: calendars[e.calendar], hasRecurrenceRules: Boolean(e.repeats), isDetached: Boolean(e.detached),
  });
  const reminderOf = r => ({
    calendarItemIdentifier: r.id, title: r.title, completed: r.completed,
    dueDateComponents: r.due === null ? nil : {seconds: r.due},
    completionDate: r.done === null ? nil : seconds(r.done),
    calendar: calendars[r.calendar],
  });
  // One object per item, so that a change is seen by a later read of it.
  const events = (world.events || []).map(eventOf);
  const defaultCalendar = type => world.no_default ? nil : calendars.find(c => c.type === type) || nil;
  const eventRecord = (e, span) => ({id: e.eventIdentifier || null, title: e.title,
    start: e.startDate.timeIntervalSince1970, end: e.endDate.timeIntervalSince1970, span: span});
  const inChosen = (chosen, item) => chosen === null || chosen.some(c => c.index === item.calendar);
  const request = (type, done) => {
    note('request ' + type);
    state[String(type)] = world.after;
    done(world.after === 3, nil);
  };
  const store = {
    get sources() { return (world.sources || []).map(title => ({title: title})); },
    calendarsForEntityType: type => calendars.filter(c => c.type === type),
    predicateForEventsWithStartDateEndDateCalendars: (start, end, chosen) => ({start, end, chosen}),
    eventsMatchingPredicate: p => {
      if (p.chosen !== null && p.chosen.length === 0) throw new Error('empty calendar list');
      return events.filter((e, i) => inChosen(p.chosen, world.events[i])
        && e.startDate.timeIntervalSince1970 < p.end.seconds && e.endDate.timeIntervalSince1970 > p.start.seconds);
    },
    eventWithIdentifier: id => events.find(e => e.eventIdentifier === id) || nil,
    get defaultCalendarForNewEvents() { return defaultCalendar(0); },
    get defaultCalendarForNewReminders() { return defaultCalendar(1); },
    saveEventSpanCommitError: (e, span) => {
      write('save_event', eventRecord(e, span));
      if (!e.eventIdentifier) e.eventIdentifier = 'new';
      return true;
    },
    removeEventSpanCommitError: (e, span) => {
      write('remove_event', eventRecord(e, span));
      return true;
    },
    calendarItemWithIdentifier: id => {
      const found = (world.reminders || []).find(r => r.id === id);
      return found ? reminderOf(found) : nil;
    },
    saveReminderCommitError: r => {
      write('save_reminder', {id: r.calendarItemIdentifier || null, title: r.title, completed: r.completed});
      if (!r.calendarItemIdentifier) r.calendarItemIdentifier = 'new';
      return true;
    },
    removeReminderCommitError: r => {
      write('remove_reminder', {id: r.calendarItemIdentifier});
      return true;
    },
    predicateForRemindersInCalendars: chosen => ({chosen}),
    fetchRemindersMatchingPredicateCompletion: (p, done) => {
      if (world.never) return;
      done((world.reminders || []).filter(r => inChosen(p.chosen, r)).map(reminderOf));
    },
    respondsToSelector: () => true,
    requestFullAccessToEventsWithCompletion: done => request(0, done),
    requestFullAccessToRemindersWithCompletion: done => request(1, done),
  };

  // Called, $ wraps a value for Objective-C; here the value stays as it is.
  globalThis.$ = Object.assign(x => x, {
    EKEventStore: {
      authorizationStatusForEntityType: type => state[String(type)],
      alloc: {get init() { note('store'); return store; }},
    },
    CNContactStore: {authorizationStatusForEntityType: () => 0},
    AVCaptureDevice: {authorizationStatusForMediaType: () => 0},
    AVMediaTypeAudio: 'soun',
    AXIsProcessTrusted: () => world.trusted === true,
    AXIsProcessTrustedWithOptions: () => { note('ask accessibility'); return false; },
    NSDictionary: {dictionaryWithObjectForKey: () => ({})},
    NSDate: {dateWithTimeIntervalSince1970: s => ({seconds: s, timeIntervalSince1970: s})},
    NSCalendar: {currentCalendar: {dateFromComponents: parts => seconds(parts.seconds)}},
    EKEvent: {eventWithEventStore: () => ({title: '', allDay: false, calendar: null})},
    EKReminder: {reminderWithEventStore: () => ({title: '', completed: false, dueDateComponents: nil, calendar: null})},
  });

  const absent = () => { throw {errorNumber: -1728}; };
  const missing = () => new Proxy({}, {
    get: (_, p) => p === 'exists' ? () => false : absent(),
  });
  // Called, a collection returns its elements; a property returns their values.
  // world.swap reorders the first two notes after id() has answered, as far as
  // the other bulk properties show it: 'moved' for all of them, 'once' for the
  // next one only. byId always finds the note itself.
  const collection = (items, push) => {
    let reordered = false;
    return new Proxy(() => items, {
      get: (_, p) => {
        if (p === 'push' && push) return push;
        if (p === 'length') return items.length;
        if (p === 'at') return i => items[i] || missing();
        if (p === 'byId') return id => items.find(x => x.id() === id) || missing();
        if (p === 'byName') return name => items.find(x => x.name() === name) || missing();
        return () => {
          const notes = items.length > 0 && items[0].kind === 'note';
          if (notes && (p === 'id' || p === 'body')) traced('bulk ' + p);
          let values;
          bulk = true;
          try { values = items.map(x => x[p]()); } finally { bulk = false; }
          if (notes && p === 'body' && world.count_bodies) acquired(values);
          const given = () => world.count_bodies && p === 'body' ? counted(values) : values;
          if (!world.swap || items.length < 2 || items[0].kind !== 'note') return given();
          if (p === 'id') reordered = true;
          else if (reordered) {
            [values[0], values[1]] = [values[1], values[0]];
            if (world.swap === 'once') reordered = false;
          }
          return given();
        };
      },
    });
  };

  // A large body is written as {head, unit, times, tail} and built once.
  const expanded = b => b !== null && typeof b === 'object' ? b.head + b.unit.repeat(b.times) + b.tail : b;
  // n.later: what a read of this one note answers, when it grew after the bulk call.
  const noteOf = n => (n.body = expanded(n.body), n.later = expanded(n.later), {
    kind: 'note', id: () => n.id, name: () => { traced('read name ' + n.id); return n.name; },
    get body() {
      return () => { traced('read body ' + n.id); return bulk || n.later === undefined ? n.body : n.later; };
    },
    set body(value) { write('set_body', {id: n.id, body: value}); n.body = value; },
    attachments: collection(n.attachments || []),
    modificationDate: () => n.modified === null ? null : new Date(n.modified),
  });
  // A note or folder that was made but not yet put anywhere has no identifier.
  const pending = properties => {
    const made = {properties: properties, saved: null};
    made.id = () => made.saved === null ? absent() : made.saved;
    made.name = () => properties.name;
    return made;
  };
  const notesApp = () => {
    const data = (world.notes || {accounts: []}).accounts;
    const folders = [], notes = [];
    const accounts = data.map(a => {
      const own = (a.folders || []).map(f => {
        const inside = (f.notes || []).map(noteOf);
        notes.push(...inside);
        return {kind: 'folder', id: () => f.id, name: () => f.name, notes: collection(inside, made => {
          write('create_note', {folder: f.id, name: made.properties.name, body: made.properties.body});
          made.saved = 'new';
        })};
      });
      folders.push(...own);
      return {id: () => a.id, name: () => a.name, folders: collection(own, made => {
        write('create_folder', {account: a.id, name: made.properties.name});
        made.saved = 'new';
      })};
    });
    const all = collection(notes);
    // A note that changes while the lists are read.
    const shortened = new Proxy(() => notes, {
      get: (_, p) => p === 'body' ? () => all.body().slice(1) : all[p],
    });
    return {
      accounts: collection(accounts), folders: collection(folders), notes: world.short ? shortened : all,
      Note: pending, Folder: pending,
      move: (item, options) => write('move_note', {id: item.id(), folder: options.to.id()}),
      delete: item => write('delete_' + item.kind, {id: item.id()}),
    };
  };

  const messageOf = (m, box) => ({
    box: box, exists: () => true, id: () => m.id, subject: () => m.subject,
    messageSize: () => m.size === undefined ? m.source.length : m.size,
    source: () => { note('source'); return m.source; },
    get readStatus() { return () => Boolean(m.read); },
    set readStatus(value) { write('set_read', {box: box, id: m.id, value: value}); m.read = value; },
    get flaggedStatus() { return () => Boolean(m.flagged); },
    set flaggedStatus(value) { write('set_flagged', {box: box, id: m.id, value: value}); m.flagged = value; },
  });
  const boxOf = (b, above) => {
    const path = above + '/' + b.name;
    return {
      path: path, exists: () => true, name: () => b.name,
      mailboxes: collection((b.mailboxes || []).map(x => boxOf(x, path))),
      messages: collection((b.messages || []).map(x => messageOf(x, path))),
    };
  };
  const mailApp = () => {
    const data = world.mail || {accounts: [], local: []};
    const accounts = data.accounts.map(a => ({
      id: () => a.id, name: () => a.name, accountType: () => a.type,
      mailboxes: collection((a.mailboxes || []).map(x => boxOf(x, a.id))),
    }));
    return {
      accounts: collection(accounts), mailboxes: collection((data.local || []).map(x => boxOf(x, 'local'))),
      move: (message, options) => write('move_message', {id: message.id(), from: message.box, to: options.to.path}),
      delete: message => write('delete_message', {box: message.box, id: message.id()}),
    };
  };

  // The window of Clock as System Events shows it: the Alarms tab has the
  // button Add Alarm and one group per alarm; adding and editing open a sheet.
  // Each press of Add or Edit and each typed field is noted.
  const systemEvents = () => {
    const clock = world.clock || {running: false};
    const alarms = clock.alarms || [];
    let sheet = null;
    // The alarm that a Save or a toggle changed, and the row lookups since then.
    let target = null, lookups = 0;
    // Set by a Delete that loses the Alarms view during the next query.
    // clock.switches: the tab goes away while the rows are first queried.
    let losing = clock.switches === true;
    const open = editing => {
      // clock.opens: the editor shows the label of another alarm.
      const typed = {Label: editing ? clock.opens || editing.label : '', Time: editing ? editing.time : ''};
      sheet = {
        textFields: {byName: name => ({
          get value() { return () => typed[name]; },
          set value(v) { note('field ' + name); typed[name] = v; },
        })},
        buttons: {byName: name => ({click: () => {
          if (name !== 'Save') return;
          write('save_alarm', {old: editing ? editing.label : null, label: typed.Label, time: typed.Time});
          if (clock.stuck) return;
          // clock.keeps_time: the sheet closes and the edited time is not taken.
          // clock.slow: the change shows only after that many delays.
          const apply = () => {
            if (editing) Object.assign(editing, {label: typed.Label, time: clock.keeps_time ? editing.time : typed.Time});
            else alarms.push({label: typed.Label, time: typed.Time, enabled: true});
            target = editing || alarms[alarms.length - 1];
          };
          sheet = null;
          if (clock.slow) pendingAlarm = {ticks: clock.slow, apply: apply};
          else apply();
        }})},
      };
    };
    // clock.editing: someone's editor is open before the script starts.
    if (clock.editing) open(null);
    const press = (button, editing) => { note('click ' + button); open(editing); };
    const rowOf = a => ({
      staticTexts: {at: i => ({value: () => i === 0 ? a.label : a.time})},
      checkboxes: {at: () => ({
        // a.checkbox: what the checkbox answers instead of 0 or 1.
        value: () => 'checkbox' in a ? a.checkbox : a.enabled ? 1 : 0,
        click: () => {
          write('toggle_alarm', {label: a.label, enabled: !a.enabled});
          a.enabled = !a.enabled;
          target = a;
          // clock.blurs: the checkbox answers this once it was clicked.
          if ('blurs' in clock) a.checkbox = clock.blurs;
        },
      })},
      buttons: {byName: name => ({click: () => {
        if (name === 'Edit') return press('edit', a);
        write('delete_alarm', {label: a.label});
        // clock.hides: Delete does nothing and the window shows another tab, at
        // once or, for 'during', while the rows are next queried.
        if (clock.hides === 'during') { losing = true; return; }
        // clock.mutes: Delete does nothing and the label can no longer be read.
        if (clock.mutes) { a.label = null; return; }
        if (clock.hides) { clock.tab = 'timers'; return; }
        alarms.splice(alarms.indexOf(a), 1);
      }})},
    });
    const shown = () => clock.tab === 'alarms';
    // clock.drift: the changed alarm differs from the second lookup after the change.
    const look = () => {
      if (target && clock.drift && ++lookups > 1) Object.assign(target, clock.drift);
      return alarms.map(rowOf);
    };
    // clock.hides 'returns': a query of the other tab answers its empty list and
    // Alarms is shown again before the script sees that answer.
    const query = () => {
      if (losing) { losing = false; clock.tab = 'timers'; }
      if (shown()) return look();
      if (clock.hides === 'returns') clock.tab = 'alarms';
      return [];
    };
    const win = {
      buttons: {byName: name => ({exists: () => name === 'Add Alarm' && shown(), click: () => {
        if (!shown()) absent();
        press('add', null);
      }})},
      groups: {whose: match => () => match.description === 'Alarm' ? query() : []},
      // clock.double: Add or Edit leaves two sheets.
      get sheets() { return {length: sheet ? (clock.double ? 2 : 1) : 0, at: () => sheet}; },
    };
    const windows = clock.window === false ? [] : [win];
    const process = {exists: () => clock.running === true, windows: {length: windows.length, at: i => windows[i]}};
    return {applicationProcesses: {byName: name => name === 'Clock' ? process : {exists: () => false}}};
  };

  globalThis.Application = name => {
    note('app ' + name);
    const error = (world.errors || {})[name];
    if (error) throw {errorNumber: error};
    if (name === 'Notes') return notesApp();
    if (name === 'Mail') return mailApp();
    if (name === 'System Events') return systemEvents();
    throw new Error('unknown app ' + name);
  };
  Application.currentApplication = () => ({
    displayNotification: (body, options) => write('notification', {body: body, title: options.withTitle}),
  });
})();
