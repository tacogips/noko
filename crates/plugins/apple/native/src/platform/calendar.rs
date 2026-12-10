use super::PlatformCapabilities;
use crate::{CalendarEventDto, CalendarFilter, ReminderDto};
use noko_plugin_apple_core::AppleError;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

const SCRIPT: &str = r#"
ObjC.import('EventKit'); ObjC.import('Foundation');
const store = $.EKEventStore.alloc.init;
function text(x) { return x ? ObjC.unwrap(x) : ''; }
function array(x) { return ObjC.unwrap(x) || []; }
const formatter=$.NSISO8601DateFormatter.alloc.init;
function event(e) { return {id:text(e.eventIdentifier),title:text(e.title),start:text(formatter.stringFromDate(e.startDate)),end:text(formatter.stringFromDate(e.endDate))}; }
function reminder(r) { return {id:text(r.calendarItemIdentifier),title:text(r.title),completed:Boolean(r.completed)}; }
function inSource(c) { return text(c.source ? c.source.title : null)===input.filter.source; }
function date(s) { let f=$.NSISO8601DateFormatter.alloc.init; let d=f.dateFromString($(s)); if (!d) throw Error('invalid date'); return d; }
let out;
switch (input.op) {
case 'sources': out=array(store.sources).map(s=>text(s.title)); break;
case 'list': out=array(store.calendarsForEntityType(0)).map(c=>text(c.title)); break;
case 'events': {
 const cs=input.filter.source ? array(store.calendarsForEntityType(0)).filter(inSource) : null;
 if (cs && cs.length===0) { out=[]; break; }
 const pred=store.predicateForEventsWithStartDateEndDateCalendars(input.filter.start ? date(input.filter.start) : $.NSDate.dateWithTimeIntervalSinceNow(-31536000),input.filter.end ? date(input.filter.end) : $.NSDate.dateWithTimeIntervalSinceNow(31536000),cs);
 out=array(store.eventsMatchingPredicate(pred)).map(event); break;
}
case 'reminders': {
 const cs=input.filter.source ? array(store.calendarsForEntityType(1)).filter(inSource) : null;
 if (cs && cs.length===0) { out=[]; break; }
 const pred=store.predicateForRemindersInCalendars(cs); let done=false, result=null;
 const cb=ObjC.block('void',['id'],function(items){result=items; done=true;});
 store.fetchRemindersMatchingPredicateCompletion(pred,cb);
 for(let i=0;i<100 && !done;i++) delay(0.1); if(!done) throw Error('timeout');
 out=array(result).map(reminder); break;
}
case 'save': {
 let e=input.value.id ? store.eventWithIdentifier($(input.value.id)) : $.EKEvent.eventWithEventStore(store);
 if (!e) throw Error('event missing'); if(!input.value.id) e.calendar=store.defaultCalendarForNewEvents;
 e.title=$(input.value.title); e.startDate=date(input.value.start); e.endDate=date(input.value.end);
 if (!store.saveEventSpanCommitError(e,0,true,null)) throw Error('save failed'); out=event(e); break;
}
case 'remove': { let e=store.eventWithIdentifier($(input.id)); if(!e || !store.removeEventSpanCommitError(e,0,true,null)) throw Error('remove failed'); out=true; break; }
case 'saveReminder': {
 let r=input.value.id ? store.calendarItemWithIdentifier($(input.value.id)) : $.EKReminder.reminderWithEventStore(store);
 if(!r) throw Error('reminder missing'); if(!input.value.id) r.calendar=store.defaultCalendarForNewReminders;
 r.title=$(input.value.title); r.completed=input.value.completed;
 if(!store.saveReminderCommitError(r,true,null)) throw Error('save failed'); out=reminder(r); break;
}
case 'removeReminder': { let r=store.calendarItemWithIdentifier($(input.id)); if(!r || !store.removeReminderCommitError(r,true,null)) throw Error('remove failed'); out=true; break; }
default: throw Error('operation');
}
JSON.stringify(out);
"#;
impl PlatformCapabilities {
    fn calendar_call<T: DeserializeOwned>(&self, input: Value) -> Result<T, AppleError> {
        self.json_script(&input, SCRIPT)
    }
    pub(super) fn sources(&self) -> Result<Vec<String>, AppleError> {
        self.calendar_call(json!({"op":"sources"}))
    }
    pub(super) fn calendars(&self) -> Result<Vec<String>, AppleError> {
        self.calendar_call(json!({"op":"list"}))
    }
    pub(super) fn events(
        &self,
        filter: &CalendarFilter,
    ) -> Result<Vec<CalendarEventDto>, AppleError> {
        self.calendar_call(json!({"op":"events","filter":filter}))
    }
    pub(super) fn reminders(
        &self,
        filter: &CalendarFilter,
    ) -> Result<Vec<ReminderDto>, AppleError> {
        self.calendar_call(json!({"op":"reminders","filter":filter}))
    }
    pub(super) fn save_event(
        &self,
        value: &CalendarEventDto,
    ) -> Result<CalendarEventDto, AppleError> {
        self.calendar_call(json!({"op":"save","value":value}))
    }
    pub(super) fn remove_event(&self, id: &str) -> Result<(), AppleError> {
        if self.calendar_call::<bool>(json!({"op":"remove","id":id}))? {
            Ok(())
        } else {
            Err(AppleError::NativeFailure)
        }
    }
    pub(super) fn save_reminder(&self, value: &ReminderDto) -> Result<ReminderDto, AppleError> {
        self.calendar_call(json!({"op":"saveReminder","value":value}))
    }
    pub(super) fn remove_reminder(&self, id: &str) -> Result<(), AppleError> {
        if self.calendar_call::<bool>(json!({"op":"removeReminder","id":id}))? {
            Ok(())
        } else {
            Err(AppleError::NativeFailure)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::SCRIPT;

    /// Fixture `EKEventStore` and ObjC bridge stubs; no live EventKit is touched. Calendar
    /// titles deliberately differ from their source titles: the calendar titled "Work" belongs
    /// to source "iCloud", while source "Work" owns the calendar titled "Home".
    const PRELUDE: &str = r#"
const bridge = { import() {}, unwrap(x) { return x; }, block(_r, _a, f) { return f; } };
const sleeper = () => {};
const cal = (title, source) => ({ title, source });
const iCloud = { title: 'iCloud' }, work = { title: 'Work' };
const calendars = [cal('Work', iCloud), cal('Home', work), cal('Orphan', null)];
const store = {
  sources: [iCloud, work],
  calendarsForEntityType() { return calendars; },
  predicateForEventsWithStartDateEndDateCalendars(_s, _e, cs) { return { cs }; },
  eventsMatchingPredicate(p) {
    if (p.cs && p.cs.length === 0) throw Error('empty calendar array reached EventKit');
    return (p.cs || calendars).map(c => ({ eventIdentifier: c.title, title: c.title, startDate: 1, endDate: 2 }));
  },
  predicateForRemindersInCalendars(cs) { return { cs }; },
  fetchRemindersMatchingPredicateCompletion(p, cb) {
    if (p.cs && p.cs.length === 0) throw Error('empty calendar array reached EventKit');
    cb((p.cs || calendars).map(c => ({ calendarItemIdentifier: c.title, title: c.title, completed: false })));
  },
};
const dollar = function (s) { return s; };
dollar.EKEventStore = { alloc: { init: store } };
dollar.NSISO8601DateFormatter = { alloc: { init: { stringFromDate() { return ''; }, dateFromString() { return 1; } } } };
dollar.NSDate = { dateWithTimeIntervalSinceNow() { return 1; } };
"#;

    /// Runs the production `SCRIPT` under `osascript -l JavaScript` against the fixture store.
    fn run(input: &str) -> serde_json::Value {
        let body = SCRIPT.replace("JSON.stringify(out);", "return JSON.stringify(out);");
        let literal = serde_json::to_string(&body).expect("script literal");
        let program = format!(
            "{PRELUDE}\nconst input = {input};\nconst fn = new Function('ObjC','$','delay','input', {literal});\nfn(bridge, dollar, sleeper, input);\n"
        );
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("calendar-fixture.js");
        std::fs::write(&path, program).expect("write script");
        let out = std::process::Command::new("/usr/bin/osascript")
            .args(["-l", "JavaScript"])
            .arg(&path)
            .output()
            .expect("osascript");
        assert!(
            out.status.success(),
            "osascript failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        serde_json::from_slice(&out.stdout).expect("json output")
    }

    fn titles(v: &serde_json::Value) -> Vec<String> {
        v.as_array()
            .expect("array")
            .iter()
            .map(|e| e["title"].as_str().expect("title").to_owned())
            .collect()
    }

    /// A source name returned by the `sources` op (EKSource.title) must select calendars
    /// through `EKCalendar.source.title`, never through the calendar's own title.
    #[test]
    fn source_filter_matches_calendar_source_title() {
        let sources = run(r#"{"op":"sources"}"#);
        assert_eq!(sources, serde_json::json!(["iCloud", "Work"]));
        for op in ["events", "reminders"] {
            // Source "Work" owns only the calendar titled "Home".
            let r = run(&format!(r#"{{"op":"{op}","filter":{{"source":"Work"}}}}"#));
            assert_eq!(titles(&r), ["Home"], "{op} filtered by source Work");
            // Source "iCloud" owns only the calendar titled "Work".
            let r = run(&format!(
                r#"{{"op":"{op}","filter":{{"source":"iCloud"}}}}"#
            ));
            assert_eq!(titles(&r), ["Work"], "{op} filtered by source iCloud");
            // Unknown source: no calendars, and an empty array is never handed to EventKit.
            let r = run(&format!(r#"{{"op":"{op}","filter":{{"source":"nope"}}}}"#));
            assert!(titles(&r).is_empty(), "{op} filtered by unknown source");
            // No filter: every calendar, including one with a null source.
            let r = run(&format!(r#"{{"op":"{op}","filter":{{}}}}"#));
            assert_eq!(titles(&r), ["Work", "Home", "Orphan"], "{op} unfiltered");
        }
    }
}
