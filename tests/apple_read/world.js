// A fake Mac for the scripts of odin/connectors/apple, run in JavaScriptCore,
// which has no ObjC, $ or Application: a gap here is a JavaScript error and
// reaches no app. `world` is defined by the program before this text. Events the
// cases look for are printed to standard error.
(function () {
  const note = text => printErr('EVENT ' + text);
  const nil = {isNil: () => true};
  const seconds = value => ({timeIntervalSince1970: value});

  globalThis.delay = () => {};
  globalThis.ObjC = {import: () => {}, unwrap: x => x, block: (result, args, f) => f};

  const state = Object.assign({'0': 3, '1': 3}, world.state);
  const calendars = (world.calendars || []).map((c, i) => ({
    index: i, type: c.type || 0, title: c.title, source: {title: c.source},
  }));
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
      return (world.events || [])
        .filter(e => inChosen(p.chosen, e) && e.start < p.end.seconds && e.end > p.start.seconds)
        .map(e => ({eventIdentifier: e.id, title: e.title, startDate: seconds(e.start),
          endDate: seconds(e.end), allDay: e.allDay}));
    },
    predicateForRemindersInCalendars: chosen => ({chosen}),
    fetchRemindersMatchingPredicateCompletion: (p, done) => {
      if (world.never) return;
      done((world.reminders || []).filter(r => inChosen(p.chosen, r)).map(r => ({
        calendarItemIdentifier: r.id, title: r.title, completed: r.completed,
        dueDateComponents: r.due === null ? nil : {seconds: r.due},
        completionDate: r.done === null ? nil : seconds(r.done),
      })));
    },
    respondsToSelector: () => true,
    requestFullAccessToEventsWithCompletion: done => request(0, done),
    requestFullAccessToRemindersWithCompletion: done => request(1, done),
  };

  globalThis.$ = {
    EKEventStore: {
      authorizationStatusForEntityType: type => state[String(type)],
      alloc: {get init() { note('store'); return store; }},
    },
    CNContactStore: {authorizationStatusForEntityType: () => 0},
    AVCaptureDevice: {authorizationStatusForMediaType: () => 0},
    AVMediaTypeAudio: 'soun',
    AXIsProcessTrusted: () => false,
    NSDate: {dateWithTimeIntervalSince1970: s => ({seconds: s})},
    NSCalendar: {currentCalendar: {dateFromComponents: parts => seconds(parts.seconds)}},
  };

  const absent = () => { throw {errorNumber: -1728}; };
  const missing = () => new Proxy({}, {
    get: (_, p) => p === 'exists' ? () => false : absent(),
  });
  // Called, a collection returns its elements; a property returns their values.
  const collection = items => new Proxy(() => items, {
    get: (_, p) => {
      if (p === 'length') return items.length;
      if (p === 'at') return i => items[i] || missing();
      if (p === 'byId') return id => items.find(x => x.id() === id) || missing();
      if (p === 'byName') return name => items.find(x => x.name() === name) || missing();
      return () => items.map(x => x[p]());
    },
  });

  const noteOf = n => ({
    id: () => n.id, name: () => n.name, body: () => n.body,
    modificationDate: () => n.modified === null ? null : new Date(n.modified),
  });
  const notesApp = () => {
    const data = (world.notes || {accounts: []}).accounts;
    const folders = [], notes = [];
    const accounts = data.map(a => {
      const own = (a.folders || []).map(f => {
        const inside = (f.notes || []).map(noteOf);
        notes.push(...inside);
        return {id: () => f.id, name: () => f.name, notes: collection(inside)};
      });
      folders.push(...own);
      return {id: () => a.id, name: () => a.name, folders: collection(own)};
    });
    const all = collection(notes);
    // A note that changes while the lists are read.
    const shortened = new Proxy(() => notes, {
      get: (_, p) => p === 'body' ? () => all.body().slice(1) : all[p],
    });
    return {accounts: collection(accounts), folders: collection(folders), notes: world.short ? shortened : all};
  };

  const messageOf = m => ({
    exists: () => true, id: () => m.id, subject: () => m.subject,
    messageSize: () => m.size === undefined ? m.source.length : m.size,
    source: () => { note('source'); return m.source; },
  });
  const boxOf = b => ({
    name: () => b.name,
    mailboxes: collection((b.mailboxes || []).map(boxOf)),
    messages: collection((b.messages || []).map(messageOf)),
  });
  const mailApp = () => {
    const data = world.mail || {accounts: [], local: []};
    const accounts = data.accounts.map(a => ({
      id: () => a.id, name: () => a.name, accountType: () => a.type,
      mailboxes: collection((a.mailboxes || []).map(boxOf)),
    }));
    return {accounts: collection(accounts), mailboxes: collection((data.local || []).map(boxOf))};
  };

  globalThis.Application = name => {
    note('app ' + name);
    const error = (world.errors || {})[name];
    if (error) throw {errorNumber: error};
    if (name === 'Notes') return notesApp();
    if (name === 'Mail') return mailApp();
    throw new Error('unknown app ' + name);
  };
})();
