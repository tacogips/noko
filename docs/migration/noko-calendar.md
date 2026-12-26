# Noko Google Calendar

Design for slice `noko-calendar` (audit item N38), base commit `a7b0d28`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented, not built or run (build-free phase). Production code, unit tests, the Quint model, the replay, the loopback cases, the mutation controls and `verify:calendar` are written and type checked; none of the tests, the model or the mutants has run. `typecheck.py` fails, at the base too, until the operator has run `mise run build:http-tls` in this checkout (section 11, step 2); in a private copy with that package every changed package type checks. The gate is `mise run verify:calendar`. N38 stays open until it passed and a real account was used (section 12).

## 1. Outcome

`noko calendar` reads calendars, events and free time, and creates, changes and deletes events, with the account from `noko google auth`. A change is never sent twice when the first one may have reached Google, and the command says which of three things is true: changed, not changed, unknown.

### User journeys

1. **Read.** `noko google auth login --service calendar`, then `noko calendar events primary`. One line of JSON arrives, with Google's fields.
2. **No sign-in.** `There is no Google sign-in for "google-personal". Run: noko google auth login --account google-personal --service calendar:reader`.
3. **Change.** `noko calendar create primary '{"summary":"Lunch",...}'` on a reader account sends nothing and names the command for `calendar:writer`. After that sign-in the command prints the new event.
4. **Lost answer.** The connection breaks after the request left. The command ends with exit 7 and `The change may or may not have happened. Look at the calendar before you try again.`
5. **The API is off.** The user's own Cloud project has no Calendar API. The message holds `accessNotConfigured` and says to enable it.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| No Calendar connector exists. The guide says so | `docs/migration/noko-connector-guide.md`, last section; no `odin/connectors/calendar` |
| The scopes for `calendar:reader` and `calendar:writer` exist | `odin/connectors/google/services.odin:89-91`, `:140-141` |
| `google.lease` checks the scope before any request and refreshes once per account | `odin/connectors/google/google.odin:666-674` |
| `transport.perform` sends a POST once, returns 3xx, 4xx and 5xx as responses, and reports `Not_Sent`, `Answered` or `Unknown` | `odin/connectors/transport/transport.odin`, `run`, `fail` |
| `Not_Sent` means that no byte of the request left: `sent` is set for every failure after the TLS handshake | same file, `hf.phase > .Handshake` |
| A failure after a head keeps `Failure.status`, also when the body was cut or too large | same file, `failure.status = hf.status` |
| `noko calendar` is not a command word | `odin/cmd/noko/main.odin:669-676`, `service_serve.odin:25-33` |

The audit note for N38 ("no code", stored format none) is correct.

### What Rust did

| Topic | Rust | Here |
| --- | --- | --- |
| Words | `calendars`, `events C`, `event C ID`, `free-busy JSON`, `raw-api METHOD PATH ACCESS [JSON]`, `graphql [query] Q [JSON]`, `create C JSON`, `update C ID JSON`, `delete C ID` (`cli/src/lib.rs`) | Same, after `noko calendar` |
| Requests | `GET users/me/calendarList`, `GET calendars/C/events[/ID]`, `POST freeBusy`, `POST`, `PATCH`, `DELETE` under `https://www.googleapis.com/calendar/v3/` | Same |
| Output | Google's answer as one JSON line with sorted keys; an empty write answer prints `null` | Same |
| Request body | Sorted keys, compact | Same |
| Meet link | `create` replaces `conferenceData.createRequest.requestId` with a new UUID v4 when `createRequest` is an object | Same |
| Limits | Read answer 4 MiB, write answer 65,536 bytes, 3 retries, longest wait 60 s | Same |
| free-busy | Positive span of at most 366 days, 1 to 50 items with an id, `groupExpansionMax` 1 to 100, `calendarExpansionMax` 1 to 50, `timeZone` not empty | Same |
| graphql | 65,536 bytes, depth 16, one root field, no arguments, aliases, directives or fragments; the selection does not filter | Same |
| Redirects | Refused | Same: a 3xx is an ordinary refusal |

### Deliberate differences

1. **One program.** Rust has a reader and a writer binary. Here the operation decides: a `.Read` row needs `calendar:reader`, every other row needs `calendar:writer`, which is its own consent. `raw-api` sends a method other than GET only with ACCESS `write`; Rust's writer also took `auto` and `read`.
2. **No token, client or base address in the environment, and no `auth` words.** `noko google auth` owns the sign-in. A base address override would send the token elsewhere.
3. **401 renews the token once**, as the guide asks. Rust stopped.
4. **Waits.** Without `Retry-After` Rust repeats at once. Here 0.5, 1 and 2 s. A `Retry-After` that cannot be read stops, as in Rust.
5. **Clearer endings for a change.** Rust reports a refused certificate as unknown, although nothing was sent. Here `Not_Sent` is reported as not changed. A 2xx whose answer is cut, too large or not JSON is reported as changed with an unread answer; Rust called that unknown or invalid.
6. **Google's reason word is shown** if it matches `[A-Za-z]{1,64}`. Nothing else of an error body is.
7. **Duplicate JSON keys are refused** in arguments and answers. Rust kept the last one.
8. **A query in `raw-api` is narrow**: names of letters, digits and `_`, visible ASCII values, and no `access_token`, `oauth_token` or `key`. This keeps secrets out of the URL and stops names such as `$httpHeaders`, which could change the meaning of a GET.
9. **Exit codes** follow `noko google auth`; exit 7 is new (section 6).
10. **GET takes no body.** Methods are GET, POST, PUT, PATCH and DELETE.

## 3. Invariants

- **C1.** After a request that Google may have carried out, no further request for that change is sent.
- **C2.** "Not changed" is reported only with proof: nothing left, or a final status of 3xx or 4xx. 5xx and a missing answer are unknown. 2xx is changed.
- **C3.** At most 3 retries and 1 renewal, so at most 5 sends. Every send of a command has the same bytes, including `requestId`.
- **C4.** After a 2xx to a change, no local failure (memory, JSON, output) is reported as "not changed".
- **C5.** An operation whose registry row is not `.Read` asks for `calendar:writer` before anything is sent. A missing row refuses.
- **C6.** The token travels only in `Authorization` to `www.googleapis.com`. An answer that holds the token never prints it.
- **C7.** Arguments are checked in full before HOME, the store or the network is touched.
- **C8.** An id is always one path segment. `.`, `..` and empty are refused.
- **C9.** JSON numbers keep their spelling. No body or answer loses a member silently.

## 4. Packages and public API

```
odin/cmd/noko/calendar_darwin.odin   HOME, signals, store, two clients, output
        |
odin/connectors/calendar             arguments, requests, change protocol, JSON
   |          |            |
google     registry     transport    -> auth, secret
```

`calendar` does not import `approot`, `odin/cmd`, `gmail` or `web`, and names no vendor package. `transport.Request.method` and `headers` take implicit literals (`r.method = .GET`, `headers = {{"Accept", "application/json"}}`); a scratch type check confirmed this. No change to the base is needed.

### `odin/connectors/registry/family_calendar.odin`

Id `calendar`, title `Google Calendar`, `hosts` and `credential_hosts` `www.googleapis.com`, header `Authorization`, prefix `Bearer `. Rows:

| Id | Effect | Scope (after `https://www.googleapis.com/auth/`) |
| --- | --- | --- |
| `calendars` | Read | `calendar.calendarlist.readonly` |
| `events`, `event`, `raw_read` | Read | `calendar.events.readonly` |
| `free_busy` | Read | `calendar.freebusy` |
| `create`, `update`, `raw_write` | Write | `calendar.events` |
| `delete`, `raw_delete` | Delete | `calendar.events` |

### `odin/connectors/calendar`

```odin
package connector_calendar

MUTANT :: #config(CALENDAR_MUTANT, "") // empty in every shipped build

Status :: enum u8 {
	Ok, Usage, Invalid_Request, Write_Disabled, // before anything is sent
	Unsupported, Memory,
	Sign_In,          // Env.sign_in says why
	Refused,          // final 3xx or 4xx
	Rate_Limited, Network, Cancelled,
	Too_Large, Bad_Response, Unsafe_Response, // reads only
	Applied_Unread, Outcome_Unknown,          // changes only
}

// calendar.odin
Op :: enum u8 {Calendars, Events, Event, Free_Busy, Raw_Read, Create, Update, Delete, Raw_Write, Raw_Delete}
Method :: enum u8 {Get, Post, Put, Patch, Delete}
Plan :: struct {
	help:    bool,
	op:      Op,
	writer:  bool,   // raw-api GET with ACCESS write
	method:  Method,
	url:     string,
	body:    []u8,   // nil: none
	account: string, // borrowed from the arguments
}
// allocator must be an arena; Plan lives as long as it.
prepare :: proc(args: []string, allocator: mem.Allocator) -> (Plan, Status)

Env :: struct { // borrowed pointers only; one thread
	google_env: ^google.Env,
	client:  ^transport.Client,                       // opened with the hosts of family "calendar"
	pause:   proc(ctx: rawptr, ms: i64) -> bool,      // nil waits in 50 ms steps; false: cancelled
	ctx:     rawptr,
	sign_in: google.Status, // why the last lease failed
	http:    int,           // last HTTP status
	reason:  [64]u8,
	reason_n: int,
	code:    transport.Code,
}
// Appends one JSON line to out, or one error line to err. Returns the exit code.
run :: proc(env: ^Env, p: ^Plan, allocator: mem.Allocator, out: ^[dynamic]u8, err: ^strings.Builder) -> int
exit_of :: proc(st: Status) -> (int, string)
write_usage_error :: proc(err: ^strings.Builder, st: Status)
is_change :: proc(p: ^Plan) -> bool // op is not a read
USAGE :: `...`

// change.odin: the pure protocol, modelled in change.qnt
MAX_RETRIES :: 3
MAX_WAIT_SECONDS :: 60
Evidence_Kind :: enum u8 {Lost, Not_Sent, Answered} // the zero value is the unsafe case
Evidence :: struct {
	kind:         Evidence_Kind,
	transient:    bool, // Not_Sent: resolution or connect
	status:       int,
	readable:     bool, // 2xx: the whole answer arrived
	rate_limited: bool, // 403: every reason is a rate limit
	retry_after:  i64,  // seconds, -1 absent, max(i64) unreadable
}
Change :: struct {retries: int, renewed: bool}
Outcome :: enum u8 {Unknown, Applied, Applied_Unread, Refused, Rate_Limited, Not_Sent, Unauthorized}
Step_Kind :: enum u8 {Done, Wait, Renew}
Step :: struct {kind: Step_Kind, wait_ms: i64, outcome: Outcome}
change_next :: proc(c: ^Change, e: Evidence) -> Step
```

Private: `json.odin` (section 5), `query.odin` (`root_field`, a port of `core/src/graphql.rs`), `free_busy.odin` (`parse_time`, `free_busy_valid`).

`change_next`, in this order:

| Evidence | Step |
| --- | --- |
| `Lost` | Done, Unknown |
| `Not_Sent`, transient, `retries < 3` | `retries += 1`, Wait `500 << (retries - 1)` ms |
| `Not_Sent` otherwise | Done, Not_Sent |
| 200 to 299 | Done, Applied if readable, else Applied_Unread |
| 500 and above, or below 200 | Done, Unknown |
| 401, not renewed | `renewed = true`, Renew |
| 401 | Done, Unauthorized |
| 429 whose answer did not arrive whole (its delay is not known) | Done, Rate_Limited |
| 429, or 403 with `rate_limited`: `retry_after > 60` or `retries == 3` | Done, Rate_Limited |
| the same otherwise | `retries += 1`, Wait `retry_after * 1000`, or the step above when absent |
| any other status | Done, Refused |

The bound `retry_after <= 60` is tested before the multiplication.

## 5. Requests and answers

**URL.** `https://www.googleapis.com/calendar/v3/` plus segments, each percent-encoded byte by byte except `A-Z a-z 0-9 - . _ ~`. The whole URL has at most 8192 bytes. `raw-api` PATH: split at the first `?`, drop one leading `/`, refuse an empty path, `%`, `\`, `#` and segments that are empty, `.` or `..`; then encode each segment. The query is checked by rule 8 of section 2 and appended as given: split at `&`, no empty pair, the name ends at the first `=`; values are 0x21 to 0x7e without `#` and `\`.

**Headers.** `Accept: application/json`, and `Content-Type: application/json` when there is a body. `limits.attempts = 1`, `redirects = 0`, `error_body` 65,536, `body` 4 MiB for a read and 65,536 for a change.

**JSON.** `Value{kind, text, members: [dynamic]Member}` with `Member{key, value}`; an array leaves `key` empty. The parser is strict RFC 8259 over valid UTF-8, depth 128. Strings without an escape borrow from the input. A number is its source text. Members are sorted by key bytes when an object closes; two equal neighbours are a duplicate and refuse. Every `append` is checked: count and error. The error is `Syntax`, `Memory` or `Limit`. An answer of Google may hold 262,144 members and elements in all its containers together; one more is `Too_Large` for a read and `Applied_Unread` for a change, and no change is sent again. Container capacity doubles from one, so a tree takes at most `4 * size_of(Member)` bytes for each. Arguments are bounded by argv alone. The writer is compact, escapes `"`, `\` and bytes below 0x20 as serde_json does, and appends to a checked `[dynamic]u8`.

Three things were looked at before writing a parser. `core:encoding/json` narrows integers to 64 bits. `odin/taskcommand/json.odin` ignores failed appends, which can drop a member of a change. `odin/eventhistory/json.odin` is private. Section 13 names the duplication.

**Token in an answer.** `writer(token)` replaces each occurrence of the token in a decoded string value with `[REDACTED]`. An occurrence may have any byte written as `%XX`, as in Rust. A literal `%` of the token may stand for itself or be written `%25`, and both readings are followed (`redact.odin`): Knuth-Morris-Pratt up to the first `%`, then one bit per token prefix, at most `ceil(T / 64)` word steps per byte. The occurrence with the earliest start is replaced, up to the furthest end a reading from that start reaches, so no digit of a written `%25` is left behind. Finding those two bounds after a `%` costs at most `8 T + 1` positions of `ceil(T / 64)` word steps for each occurrence. The search tables are made once per line and overwritten after it; without them nothing is printed. Then the finished line is searched once more. A hit (a key, a number, a short token, a token that is part of the marker) clears `out` and gives `Unsafe_Response` for a read and `Applied_Unread` for a change.

**free-busy.** `parse_time` gives seconds and nanoseconds. It takes the date and time by fixed positions (`T`, `t` or a space), at most second 60, an optional fraction of one or more digits of which nine count, and `Z`, `z` or `+hh:mm` with hours to 23 and minutes to 59; nothing may follow. Days come from `datetime.components_to_ordinal`. `core:time` is not used for the whole text because it takes exactly two fraction digits and accepts a missing zone. The span compares pairs: `max > min`, and `max - min <= 366 * 86400` s with a nanosecond borrow. `groupExpansionMax` and `calendarExpansionMax` must be plain digits, at most 3, within the range. Unknown members pass through.

**graphql.** Root `calendarList` or `calendars`, `events` (`calendar`), `event` (`calendar`, `id`) and `freeBusy` (`input`, or the arguments themselves). It becomes the plan of the typed word. Any other root is `Invalid_Request`.

## 6. Command

```
noko calendar [--account NAME] calendars
noko calendar [--account NAME] events CALENDAR
noko calendar [--account NAME] event CALENDAR ID
noko calendar [--account NAME] free-busy JSON
noko calendar [--account NAME] graphql [query] QUERY [JSON]
noko calendar [--account NAME] raw-api METHOD PATH ACCESS [JSON]
noko calendar [--account NAME] create CALENDAR JSON
noko calendar [--account NAME] update CALENDAR ID JSON
noko calendar [--account NAME] delete CALENDAR ID
```

`--account` stands before the word, so an id or JSON is never read as an option. The default is `google.DEFAULT_ACCOUNT`. No argument, `--help`, `-h` and `help` print USAGE. USAGE also says: sign in with `noko google auth login --service calendar` or `calendar:writer`; one page is returned, and the next is `raw-api GET 'calendars/ID/events?pageToken=...' read`; ACCESS is `auto`, `read` or `write`.

The JSON of `create` and `update` must be an object; Rust passed anything on, and Google refuses the rest.

| Status | Exit | Code | Message |
| --- | --- | --- | --- |
| Usage | 2 | `USAGE` | `Bad arguments. Run: noko calendar --help` |
| Invalid_Request | 2 | `USAGE` | `The request is not valid. Nothing was sent.` |
| Write_Disabled | 2 | `WRITE_DISABLED` | `raw-api changes a calendar only with ACCESS write. Nothing was sent.` |
| Sign_In | `google.exit_of` | its code | `google.message` |
| Refused | 1, for 401 4 | `SERVICE`, `AUTH_REQUIRED` | `Google answered HTTP 404 (notFound).`, plus ` Nothing was changed.` for a change, plus ` Enable the Google Calendar API in your Google Cloud project.` for `accessNotConfigured`. A second 401 uses `google.message(.Sign_In_Again)` |
| Rate_Limited | 5 | `TEMPORARY` | `Google limits the number of requests. Try again later.` plus the change text |
| Network | 5 | `TEMPORARY` | `Google was not reached (<code_text>).` plus the change text |
| Cancelled | 130 | `CANCELLED` | `Cancelled.` plus the change text |
| Too_Large, Bad_Response | 1 | `RESPONSE` | `The answer is larger than noko accepts.` / `Google sent an answer that noko does not understand.` |
| Unsafe_Response | 1 | `RESPONSE` | `The answer could not be shown safely.` |
| Applied_Unread | 7 | `CHANGED` | `Google accepted the change, but its answer could not be shown. Do not repeat it.` |
| Outcome_Unknown | 7 | `OUTCOME_UNKNOWN` | `The change may or may not have happened. Look at the calendar before you try again.` |
| Memory, Unsupported | 1 | `STORE` | `Out of memory.` / `noko calendar is not supported on this system.` |

A 5xx to a read is `Network`-like: exit 5, `TEMPORARY`, `Google answered HTTP 503.`

## 7. Ownership and failure paths

- The host owns one growing `virtual.Arena`. Plan, parsed values and the request body live in it. `run` takes it as `allocator`.
- `Value` strings borrow from `Response.body`. `run` renders into `out` before `transport.response_destroy`. State this in a `// lifetime:` comment.
- One `auth.Lease` at a time. On Renew: remember `generation`, destroy the lease, then ask `google.lease(..., rejected = generation)`. Clear the variable at the move so that the `defer` cannot destroy it twice. `lease_destroy` is safe on an empty lease.
- The credential is borrowed from the lease during `perform` only.
- A failed renewal of a change ends as `Sign_In`: the 401 proves that nothing changed.
- Cancel: before a send or during a wait it is `Cancelled`. During a send the transport's evidence decides, so a cut change is `Outcome_Unknown`.
- The final `Not_Sent` becomes a status by its transport code: `.Cancelled` is `Cancelled`, `.Memory` is `Memory`, `.Unsupported` is `Unsupported`, `.Host_Refused` and `.Invalid_Request` are `Invalid_Request`, the rest is `Network`. All of them say that nothing was changed.
- `perform` with a code other than `.None`: `.Not_Sent` gives `Not_Sent`, `.Unknown` gives `Lost`, `.Answered` gives `Answered` with `Failure.status`, `readable = false`.
- Reads use a plain loop: at most two sends, the second only after a 401. No other retry, as in Rust.
- `out` is reserved before a change is sent (64 KiB), and cleared on every failure.
- The process has no threads. Signal handlers only call `transport.cancel`.

## 8. Quint and Lean

The change protocol has state (retries, renewal, what may have happened), and a wrong step duplicates a meeting. It gets a Quint model, `odin/connectors/calendar/change.qnt`, and a replay through `change_next`. Lean is not used: the arithmetic is one multiplication with a tested bound and one comparison of times, which hand-made vectors cover.

```quint
// The change protocol of odin/connectors/calendar/change.odin. `applied` is
// what Google did, which the program cannot see. replay/ runs the traces
// through change_next. The model says nothing about HTTP, tokens or time.
module change {
  type Action = { name: str, arg: str }

  var phase: str     // "sending", "waiting", "renewing" or "done"
  var retries: int
  var renewed: bool
  var sends: int
  var applied: int
  var outcome: str
  var lastAction: Action

  pure val answers = Set("unreached", "unsent", "ok", "ok_unread", "error_done", "error_not",
    "lost_done", "lost_not", "limited", "limited_long", "unauthorized", "refused")
  pure def applies(a: str): bool = Set("ok", "ok_unread", "error_done", "lost_done").contains(a)
  pure def repeats(a: str): bool = Set("unreached", "limited").contains(a)

  pure def ending(a: str): str =
    if (a == "ok") "applied"
    else if (a == "ok_unread") "applied_unread"
    else if (a == "unreached" or a == "unsent") "not_sent"
    else if (a == "limited" or a == "limited_long") "rate_limited"
    else if (a == "unauthorized") "unauthorized"
    else if (a == "refused") "refused"
    else "unknown"

  action init = all {
    phase' = "sending", retries' = 0, renewed' = false, sends' = 1, applied' = 0, outcome' = "",
    lastAction' = { name: "init", arg: "" },
  }

  action answer(a: str): bool = all {
    phase == "sending",
    applied' = applied + (if (applies(a)) 1 else 0),
    sends' = sends,
    lastAction' = { name: "answer", arg: a },
    if (repeats(a) and retries < 3) all {
      phase' = "waiting", retries' = retries + 1, renewed' = renewed, outcome' = "",
    } else if (a == "unauthorized" and not(renewed)) all {
      phase' = "renewing", retries' = retries, renewed' = true, outcome' = "",
    } else all {
      phase' = "done", retries' = retries, renewed' = renewed, outcome' = ending(a),
    },
  }

  action resend(from: str, name: str): bool = all {
    phase == from,
    phase' = "sending", sends' = sends + 1,
    retries' = retries, renewed' = renewed, applied' = applied, outcome' = "",
    lastAction' = { name: name, arg: "" },
  }
  action tick = resend("waiting", "tick")
  action renew = resend("renewing", "renew")

  action give_up(from: str, name: str, why: str): bool = all {
    phase == from,
    phase' = "done", outcome' = why,
    sends' = sends, retries' = retries, renewed' = renewed, applied' = applied,
    lastAction' = { name: name, arg: "" },
  }
  action cancel = give_up("waiting", "cancel", "cancelled")
  action renew_failed = give_up("renewing", "renew_failed", "signed_out")

  action rest = all {
    phase == "done",
    phase' = phase, outcome' = outcome, sends' = sends, retries' = retries, renewed' = renewed,
    applied' = applied, lastAction' = { name: "rest", arg: "" },
  }

  action step = {
    nondet a = answers.oneOf()
    any { answer(a), tick, renew, cancel, renew_failed, rest }
  }

  val once = applied <= 1
  val no_send_in_doubt = phase != "done" implies applied == 0
  val honest = and {
    Set("not_sent", "rate_limited", "unauthorized", "refused", "cancelled", "signed_out").contains(outcome) implies applied == 0,
    Set("applied", "applied_unread").contains(outcome) implies applied == 1,
  }
  val bounded = sends <= 5 and retries <= 3
  val safe = once and no_send_in_doubt and honest and bounded

  run applied_run = init.then(answer("ok")).then(all { assert(outcome == "applied"), assert(safe), rest })
  run retry_run = init.then(answer("unreached")).then(tick).then(answer("ok_unread"))
    .then(all { assert(sends == 2), assert(outcome == "applied_unread"), assert(safe), rest })
  run renew_run = init.then(answer("unauthorized")).then(renew).then(answer("unauthorized"))
    .then(all { assert(sends == 2), assert(outcome == "unauthorized"), assert(safe), rest })
  run lost_run = init.then(answer("lost_done"))
    .then(all { assert(sends == 1), assert(outcome == "unknown"), assert(safe), rest })
  run longest_run = init.then(answer("unauthorized")).then(renew).then(answer("limited")).then(tick)
    .then(answer("limited")).then(tick).then(answer("limited")).then(tick).then(answer("limited"))
    .then(all { assert(sends == 5), assert(outcome == "rate_limited"), assert(safe), rest })
  run cancel_run = init.then(answer("limited")).then(cancel)
    .then(all { assert(sends == 1), assert(outcome == "cancelled"), assert(safe), rest })
}
```

`replay/main.odin` keeps one `Change` and a phase. For `answer` it calls `change_next` with the evidence below and compares step kind, outcome, `retries` and `renewed` with the model state; for a Wait it also compares `wait_ms` with a hand-written table (500, 1000, 2000 by `retries`). `tick`, `renew`, `cancel`, `renew_failed` and `rest` only change its own phase, because the loop around `change_next` does them; the TLS cases check that loop.

| Model | Evidence |
| --- | --- |
| `unreached` / `unsent` | Not_Sent, transient / Not_Sent |
| `ok` / `ok_unread` | Answered 200, readable / Answered 200 |
| `error_done`, `error_not` | Answered 503 |
| `lost_done`, `lost_not` | Lost |
| `limited` | Answered 429, `retry_after` -1 |
| `limited_unread` | Answered 429, not `readable` |
| `limited_long` | Answered 403, `rate_limited`, `retry_after` 61 |
| `unauthorized` / `refused` | Answered 401 / Answered 404 |

Model control: replace the text `Set("unreached", "limited")` (it occurs once) with `Set("unreached", "limited", "lost_done")`. `quint run --invariant=safe` must report a violation, because `applied == 1` while the phase is `waiting`.

## 9. Tests

### Unit tests, `calendar_test.odin` (9 tests, file tag `#+test`)

Expected values come from RFC 3339, RFC 3986, RFC 8259 and the Rust tests, written as literals.

1. `plans`: each word gives the exact method, URL and op. `event team/one x?y` gives `https://www.googleapis.com/calendar/v3/calendars/team%2Fone/events/x%3Fy`; `en.usa#holiday@group.v.calendar.google.com` gives `en.usa%23holiday%40group.v.calendar.google.com`.
2. `refused_arguments`: unknown word, missing operand, extra operand, `--account` without a value, `--account A`, ids `""`, `.` and `..`, non-object event, a URL over 8192 bytes.
3. `raw_paths`: Write_Disabled for `POST` with `read` and `auto`, and for `get`; ACCESS `other` is Usage; `GET` with `write` sets `writer`; refused paths `/`, `a//b`, `a/../b`, `a%2fb`, `a#b`, `a\b`; refused queries `$httpHeaders=x`, `key=1`, `access_token=1`, `a=b c`, `a&&b`; accepted `x?privateExtendedProperty=a%3Db&maxResults=5`; a GET with a body is refused; `HEAD` with `write` is Invalid_Request.
4. `free_busy_rules`: the 13 invalid rows of `read/tests/capabilities.rs`; 2024-01-01 to 2025-01-01 is accepted (366 days, leap year) and one second or one nanosecond more is refused; `2026-01-01T09:00:00+09:00` equals `2026-01-01T00:00:00Z`, so that span is refused; `.000Z` is accepted; `2026-02-29T00:00:00Z`, a missing zone and trailing text are refused; 50 items pass and 51 fail; for `groupExpansionMax`, 1 and 100 pass, and 0, 101, `1.0` and `1e1` are refused.
5. `graphql_roots`: the accept and refuse lists of `core/src/graphql.rs`, depth 16 and 17, 65,536 and 65,537 bytes.
6. `json_canonical`: `{"z":[{"z":1,"a":2}],"a":3}` gives `{"a":3,"z":[{"a":2,"z":1}]}`; `18446744073709551616`, `1.0` and `1e400` keep their text; `\u0041`, a surrogate pair and `\/` decode; a lone surrogate, a duplicate key also when one is escaped, trailing text, `01`, invalid UTF-8 and depth 129 are refused.
7. `token_hidden`: token `abc/d` in `x abc/dabc/d y`, `abc%2Fd` and `\u0061bc/d` is replaced; as a key, as the number `12` for token `12`, and token `RED` are refused.
8. `change_table`: every row of section 4 as literals, for `retries` 0, 2 and 3 and both values of `renewed`, plus `retry_after` 0, 60, 61 and `max(i64)`.
9. `failed_allocations`: `prepare` for `create` with an allocator that fails at the n-th call, for each n until it succeeds. Every failure is Memory with an empty Plan, never a shorter body.

### TLS cases, `tests/calendar/check.py`

The structure is that of `tests/google_auth/check.py`: `Pki` and `Server` from `tests/connector_base`, servers on 127.0.0.1 for `www.googleapis.com` and `oauth2.googleapis.com`, secrets on the driver's standard input, a `canary-` scan of all output and files, at most two cases at once. `driver/main.odin` has `put` (store a grant) and `run`. Its `pause` appends the milliseconds to a file and returns at once.

| Case | Expectation |
| --- | --- |
| `wire` | create, update and delete on `team/one`, `event/two`: exact paths of `wire_tests.rs`, one `Authorization`, `Content-Type` only with a body, sorted bytes; `requestId` is a UUID v4 other than `discard-me`; update keeps the given `requestId`; a 204 prints `null` |
| `reads` | calendars, events, event, free-busy and three graphql roots: method, path, body, and the answer as one sorted line |
| `raw` | GET with a query, POST and DELETE with `write`; the path and query on the wire |
| `invalid_sends_nothing` | five invalid commands: exit 2, no connection to either server |
| `reader_never_writes` | an account with the reader scopes: create, update, delete and raw POST give exit 4 and name `calendar:writer`; no connection |
| `rate_limits` | 429, then 200: two equal bodies, pause 500. 403 with `userRateLimitExceeded`: same. `Retry-After: 2`: pause 2000. `61` and `soon`: one request, exit 5. A 429 cut off in its body: one request, exit 5, no pause, no refresh. Always 429: 4 requests, pauses 500, 1000, 2000. 403 with a mixed reason list: one request, exit 1 |
| `lost_answer` | close without an answer, and cancel while Google waits: one request, exit 7, `OUTCOME_UNKNOWN` |
| `server_error` | 500 and 503 to create: one request, exit 7 |
| `answer_unread` | 200 cut after 5 bytes, 65,537 bytes, and `not json`: one request, exit 7, `CHANGED`. 65,536 bytes print |
| `not_reached` | a port that is bound but does not listen, held until the command ended: 3 pauses, exit 5, `Nothing was changed.` A wrong certificate: no pause, exit 5, no request |
| `renewed_once` | 401 then 200: one POST to `/token`, two equal bodies, the second bearer is new. Always 401: two requests, exit 4 |
| `read_limits` | 4,194,304 bytes print, one more is exit 1. A 503 to a read: one request, exit 5 |
| `token_echo` | the token in a value prints `[REDACTED]`; in a key: exit 1 for a read, 7 for create |
| `refusals` | 404 `notFound`, 403 `accessNotConfigured` with its hint, 307 with a `Location` that is not visited. Other body text never appears |
| `noko_cli` | the shipped binary with a private HOME: help, usage and an invalid request leave HOME untouched; `calendars` without a store names the sign-in; `create` with a reader record gives exit 4. It never gets a record that would let it send |

### Mutation controls, `tests/calendar/mutants.py`

Each builds the driver with `-define:CALENDAR_MUTANT=<name>` and must fail exactly its case, with a clean run before and after.

| Mutant | Seeded defect | Fails |
| --- | --- | --- |
| `replay_unknown` | `change_next` treats `Lost` as transient `Not_Sent` | `lost_answer` |
| `reader_writes` | the needed access is always Reader | `reader_never_writes` |
| `token_shown` | no replacement and no final search | `token_echo` |
| `renew_forever` | `renewed` is not checked | `renewed_once` |

So that `renew_forever` ends, the fake Google of that case answers `/token` with 503 from the third request on.

## 10. The task `verify:calendar`

Add after `verify:web-fetch`, and add `"verify:calendar"` at the end of `[tasks.test]` `depends`.

```toml
[tasks."verify:calendar"]
description = "Verify noko calendar: package boundaries, Quint change protocol with production replay, unit tests, loopback TLS reads and changes, the real CLI without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
suite=tests/calendar
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/calendar --require odin/connectors/google --require odin/connectors/registry --require odin/connectors/transport --forbid odin/connectors/gmail --forbid odin/connectors/web --forbid odin/approot --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/connectors/registry --forbid odin/connectors/calendar --forbid odin/connectors/google --forbid odin/connectors/transport --forbid vendor --forbid odin/cmd
python -B "$deps" odin/cmd/noko --require odin/connectors/calendar
.raven/raven quint check odin/connectors/calendar/change.qnt
odin build odin/connectors/calendar/replay -vet -o:none -out:"$d/replay"
python -B "$suite/check.py" model "$d/replay" "$d/model"
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in calendar:9 registry:2; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build "$suite/driver" -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko -vet -vet-packages:main,connector_calendar -o:"$mode" -out:"$d/$mode/noko"
  python -B "$suite/check.py" run "$d/$mode/driver" "$d/$mode/noko" "$d/$mode/run"
done
python -B "$suite/mutants.py" "$d/mutants"
'''
```

## 11. Implementation instructions

Do not build, test or run anything in this phase. Allowed: `odin check` and `typecheck.py`.

1. Read `odin-safety/SKILL.md`, GUIDE sections 2, 3, 5 and 6, `google.odin`, `google_darwin.odin`, `tests/google_auth/{check,mutants}.py` and `driver/main.odin`.
2. Type checks of any package that imports `transport` fail in this checkout until `vendor/odin-http-client/.raven/tls` exists. The task `build:http-tls` generates it, and that is the operator's step. If it is still missing, check in a private copy under `$TMPDIR`: copy `odin/`, `tests/` and `vendor/odin-http-client/odin`, and put a copy of `$(odin root)/core/crypto/tls` at `vendor/odin-http-client/.raven/tls` of that copy. It is unpatched but has the same types. Never write into the real `vendor/`. Say in the notes which form was used.
3. Add `odin/connectors/registry/family_calendar.odin` from section 4.
4. Add `odin/connectors/calendar/json.odin`: `Value`, `Member`, `json_parse(data, allocator) -> (Value, Json_Error)`, `json_get`, `json_set_text` (keeps the order), `json_write(out, value, token) -> Write_Error` (`None`, `Memory`, `Unsafe`), `json_line` (one line, searched for the token, cleared on failure), `token_at(text, at, token) -> int` and `holds_token`.
5. Add `query.odin`, then `free_busy.odin`.
6. Add `change.odin` with `change_next` exactly as in the table, with the `replay_unknown` and `renew_forever` mutants inside `when MUTANT == ...`.
7. Add `calendar.odin`: types, `prepare`, URL building into a fixed 8192-byte buffer that is copied to the arena. `create` sets `requestId` with `uuid.generate_v4` under `context.random_generator = crypto.random_generator()`, once, in `prepare`.
8. Add `run.odin`: `needed_access` (looks up `registry.find("calendar")` and the row of the op; `reader_writes` mutant), `send`, `read_loop`, `change_loop`, `finish`, messages and exit codes. Build every error line with `google.write_error`. `Retry-After`: take `transport.header(&resp, "retry-after")`; absent is -1; else `transport.parse_retry_after(value, now)`, and -1 from it becomes `max(i64)`. The reasons come from `error.errors[*].reason`; `rate_limited` needs 1 to 16 entries that all are `rateLimitExceeded` or `userRateLimitExceeded`.
9. Add `odin/cmd/noko/calendar_darwin.odin`: `calendar_main(args) -> int`. Order: arena, `prepare`, usage or help, `flowrun.native_ignore_sigpipe`, store with `create = false` (as in `google_main`; an absent store leaves it empty and `google.lease` answers Not_Signed_In), SIGINT and SIGTERM, two clients (hosts of `google` and of `calendar`), `google.Env` without `open`, `calendar.run`. Write `out` in a loop. If that fails, a read reports `TEMPORARY`, `output failed` and returns 5. A change reports `CHANGED` with the text of `Applied_Unread` and returns 7, because Google has accepted it (C4).
10. In `main.odin` add one line after the `google` line: `if len(args) >= 2 && args[1] == "calendar" {os.exit(calendar_main(args[2:]))}`. In `service_serve.odin` add `"calendar"` between `"cache"` and `"call-step"`.
11. Add `change.qnt` from section 8 and `replay/main.odin`; take the ITF reading from `odin/connectors/google/replay/main.odin`.
12. Add `calendar_test.odin`, `tests/calendar/driver/main.odin`, `check.py` and `mutants.py` from section 9. `check.py model` follows `model` in the google suite: 6 witnesses, 20 seeds, 26 traces, the model control.
13. Add the task of section 10. Update the last section of `noko-connector-guide.md` and add one paragraph to `ODIN-PACKAGES.md`.
14. Check `odin check` of `calendar`, `calendar/replay`, `registry`, `tests/calendar/driver` and `odin/cmd/noko`, then `typecheck.py` and the safety checker with `--base a7b0d28`.
15. Write `notes/noko-calendar/implementation.md`: every test, the model, the replay and the mutants as NOT RUN, and what most needs attention in the build phase.

### Files

New: `odin/connectors/calendar/{calendar,run,change,json,query,free_busy,calendar_test}.odin`, `change.qnt`, `replay/main.odin`; `odin/connectors/registry/family_calendar.odin`; `odin/cmd/noko/calendar_darwin.odin`; `tests/calendar/{check,mutants}.py`, `driver/main.odin`. Changed by a few lines: `main.odin`, `service_serve.odin`, `mise.toml`, the guide, `ODIN-PACKAGES.md`. `SERVICE_RESERVED` holds 54 words now; the limit is 64 (`servicemanifest.MAX_LIST`), and other slices add words too. Check the count at the merge.

## 12. Unverified

Only a real account can show these:

- that Google accepts these scopes for each request, and `%40` in calendar ids;
- the form of real error bodies (`errors[].reason`), rate limits and `Retry-After`;
- that a 401 always means that a change was not made;
- that a repeated `requestId` after a rate limit makes one Meet link;
- that a 204 to a delete has no `Content-Length`. RFC 9110 forbids one, and the pinned client refuses such an answer as a framing error; the command would then report an unknown outcome, never a false one;
- the public certificate chain and DNS.

Linux and Windows have no connector transport.

## 13. Left open

- Filters and paging as options of `events`. One page is returned, as in Rust; `raw-api` reaches the rest.
- A client-made event id, which would make `create` safe to repeat after a lost answer.
- JSON from standard input. Event text in arguments is visible to other local users, as in Rust.
- The plugin manifest entries `google-calendar-reader` and `google-calendar-writer`, service accounts and named profiles.

### Gekko gaps

None. This slice has no user interface.

### Duplication for a later consolidation

- Strict JSON with sorted keys: `odin/taskcommand/json.odin`, `odin/eventhistory/json.odin` and `calendar/json.odin`.
- Date parsing: `connectors/web/date.odin`, `connectors/transport/policy.odin` and `calendar/free_busy.odin`.
- Opening the credential store and the Google client in the host: `google_darwin.odin`, `calendar_darwin.odin` and the hosts of the parallel Gmail and Docs slices.
