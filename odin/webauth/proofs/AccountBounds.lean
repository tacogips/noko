import Std

/-!
Slice B of docs/migration/browser-account-session.md. These are byte counts,
clock comparisons and serialized ticket transitions. The caller supplies the
fresh clock sample, encoded lengths and publication facts. Lock acquisition,
clock sampling, encoding validity, allocation, storage, cryptography and
socket behavior are outside the model.

LocalWeb.append_fits_iff already handles UInt64 operands within their cap.
The natural model also rejects a cap above the machine maximum. AccountAuth
already proves ceremony removal and replay refusal. The expiry theorem here
uses the new commit/send sample and the ticket theorems cover publication.
-/

namespace AccountBounds

def checkedAppend (used cap requested maximum : Nat) : Option Nat :=
  if used ≤ cap ∧ cap ≤ maximum ∧ requested ≤ cap - used then
    some (used + requested)
  else none

theorem append_succeeds_iff (used cap requested maximum : Nat) :
    checkedAppend used cap requested maximum = some (used + requested) ↔
      used ≤ cap ∧ cap ≤ maximum ∧ requested ≤ cap - used := by
  by_cases fits : used ≤ cap ∧ cap ≤ maximum ∧ requested ≤ cap - used
  · simp [checkedAppend, fits]
  · simp [checkedAppend, fits]

theorem append_sum_fits_iff (used cap requested maximum : Nat) :
    checkedAppend used cap requested maximum = some (used + requested) ↔
      used + requested ≤ cap ∧ cap ≤ maximum := by
  rw [append_succeeds_iff]
  omega

def base64urlLength (bytes : Nat) : Nat := (4 * bytes + 2) / 3

/-- The streaming encoder emits complete sextets and one extra for leftover
bits. `sextets` and `remaining` are its counts before emitting the tail. -/
theorem base64url_stream_length (bytes sextets remaining : Nat)
    (accounted : 6 * sextets + remaining = 8 * bytes) (tail : remaining < 6) :
    sextets + (if remaining = 0 then 0 else 1) = base64urlLength bytes := by
  unfold base64urlLength
  by_cases empty : remaining = 0
  · rw [ite_eq_left empty, Nat.add_zero]
    omega
  · rw [ite_eq_right empty]
    omega

theorem base64url_capacity_iff (bytes digits : Nat) :
    base64urlLength bytes ≤ digits ↔ 8 * bytes ≤ 6 * digits := by
  unfold base64urlLength
  omega

/-- The numerator in `base64url_length` must fit before division. Cover the
largest credential ID as well as the smaller UUID and 32-byte fields. -/
theorem base64url_auth_bounds (bytes maximum : Nat)
    (inputBound : bytes ≤ 1023) (machineBound : 4094 ≤ maximum) :
    4 * bytes + 2 ≤ maximum ∧ base64urlLength bytes ≤ 1364 := by
  unfold base64urlLength
  omega

theorem base64url_auth_field_widths :
    base64urlLength 16 = 22 ∧ base64urlLength 32 = 43 ∧ base64urlLength 1023 = 1364 := by
  decide

def expiredAtCommit (freshUnderLock deadline : Int) : Bool :=
  decide (deadline ≤ freshUnderLock)

/-- Applies to the ceremony and invitation on enrollment, and to the
relevant deadline at publication. The caller supplies Unix nanoseconds
sampled under the applicable lock, using the explicit clock in tests. -/
theorem expiry_iff (freshUnderLock deadline : Int) :
    expiredAtCommit freshUnderLock deadline = true ↔ deadline ≤ freshUnderLock := by
  simp [expiredAtCommit]

theorem live_iff (freshUnderLock deadline : Int) :
    expiredAtCommit freshUnderLock deadline = false ↔ freshUnderLock < deadline := by
  by_cases expired : deadline ≤ freshUnderLock
  · have notLive : ¬ freshUnderLock < deadline := by omega
    simp [expiredAtCommit, expired, notLive]
  · have live : freshUnderLock < deadline := by omega
    simp [expiredAtCommit, expired, live]

def i64Min : Int := -9223372036854775808
def i64Max : Int := 9223372036854775807

def checkedDeadline (now ttl : Int) : Option Int :=
  if now ≤ i64Max - ttl then some (now + ttl) else none

/-- The input time is representable and the policy TTL is positive and
representable. The subtract-before-add guard itself is then signed-safe. -/
theorem ttl_succeeds_iff (now ttl : Int) (clockMin : i64Min ≤ now)
    (ttlPositive : 0 < ttl) (ttlMax : ttl ≤ i64Max) :
    (i64Min ≤ i64Max - ttl ∧ i64Max - ttl ≤ i64Max) ∧
    (checkedDeadline now ttl = some (now + ttl) ↔
      now < now + ttl ∧ i64Min ≤ now + ttl ∧ now + ttl ≤ i64Max) := by
  constructor
  · unfold i64Min i64Max at *
    omega
  · have guard : checkedDeadline now ttl = some (now + ttl) ↔ now ≤ i64Max - ttl := by
      by_cases fits : now ≤ i64Max - ttl
      · simp [checkedDeadline, fits]
      · simp [checkedDeadline, fits]
    rw [guard]
    omega

/-- `last` is the high-water mark, including after physical storage reuse.
Zero is the initial mark and is never issued. Instantiate maximum with u64 max. -/
def checkedIdentity (last maximum : Nat) : Option Nat :=
  if last < maximum then some (last + 1) else none

theorem identity_successor_iff (last maximum issued : Nat) :
    checkedIdentity last maximum = some issued ↔
      issued = last + 1 ∧ 0 < issued ∧ issued ≤ maximum := by
  by_cases room : last < maximum
  · simp only [checkedIdentity, ite_eq_left room, Option.some.injEq]
    omega
  · rw [checkedIdentity, ite_eq_right room]
    constructor
    · intro rejected
      cases rejected
    · intro ⟨next, _, within⟩
      omega

theorem issued_identity_is_new (earlier last maximum issued : Nat)
    (previouslyIssued : earlier ≤ last) (allocated : checkedIdentity last maximum = some issued) :
    earlier < issued := by
  have successor := (identity_successor_iff last maximum issued).mp allocated
  omega

-- ASCII literals below are counted in bytes. Variable JSON and header
-- operands are measured in encoded bytes (including escaping where used).
private def asciiBytes (literal : String) : Nat := literal.toList.length

def authBodyLimit : Nat := 128 * 1024

def cookieValueBytes (clear secure : Bool) : Nat :=
  asciiBytes "noko_session=" + (if clear then 0 else base64urlLength 32) +
    asciiBytes "; Path=/; HttpOnly; SameSite=Strict; Max-Age=" +
    (if clear then asciiBytes "0" else asciiBytes "28800") +
    (if secure then asciiBytes "; Secure" else 0)

theorem cookie_value_fits_scratch (clear secure : Bool) :
    cookieValueBytes clear secure ≤ 256 := by
  cases clear <;> cases secure <;> decide

private def fixedHeadBytes : Nat :=
  asciiBytes "HTTP/1.1 " + 3 + asciiBytes " " +
    asciiBytes "\r\nContent-Type: application/json\r\nContent-Length: " +
    asciiBytes "\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n" +
    asciiBytes "\r\n" -- final empty line

private def cookieLineBytes : Option Nat → Nat
  | none => 0
  | some value => asciiBytes "Set-Cookie: " + value + asciiBytes "\r\n"

private def nextLineBytes (hasNext : Bool) : Nat :=
  if hasNext then asciiBytes "X-Noko-Next: " + 64 + asciiBytes "\r\n" else 0

/-- `reason` is `status_text`'s byte count, `lengthDigits` is the byte count
of the decimal body length, and a present successor is exactly 64 bytes. -/
def authHeadBytes (reason lengthDigits : Nat) (noStore : Bool)
    (cookie : Option Nat) (hasNext : Bool) : Nat :=
  fixedHeadBytes + reason + lengthDigits +
    (if noStore then asciiBytes "Cache-Control: no-store\r\n" else 0) +
    cookieLineBytes cookie + nextLineBytes hasNext

/-- Model both checked appends into the allocated full-frame buffer. -/
def stageAuthFrame (maximum cap head body : Nat) : Option Nat :=
  match checkedAppend 0 cap head maximum with
  | some used => checkedAppend used cap body maximum
  | none => none

theorem auth_frame_fit_iff (maximum cap head body : Nat) :
    stageAuthFrame maximum cap head body = some (head + body) ↔
      head + body ≤ cap ∧ cap ≤ maximum := by
  by_cases room : head ≤ cap ∧ cap ≤ maximum
  · have headFits : checkedAppend 0 cap head maximum = some head := by
      simpa only [Nat.zero_add] using (append_sum_fits_iff 0 cap head maximum).mpr
        (by simpa only [Nat.zero_add] using room)
    rw [stageAuthFrame, headFits]
    exact append_sum_fits_iff head cap body maximum
  · have noHead : checkedAppend 0 cap head maximum = none := by
      have refused : ¬ (0 ≤ cap ∧ cap ≤ maximum ∧ head ≤ cap - 0) := by omega
      rw [checkedAppend, ite_eq_right refused]
    rw [stageAuthFrame, noHead]
    constructor
    · intro rejected
      cases rejected
    · intro fits
      exact (room (by omega)).elim

/-- `render_response` emits a three-digit status. Its reason phrase is at
most 32 bytes. `Content-Length` needs at most six decimal bytes for a body
within the auth client envelope. Cookie values here come from the auth
formatter and the successor is a single validated field. -/
theorem auth_head_fits_reserve (reason lengthDigits : Nat) (noStore hasNext : Bool)
    (cookie : Option (Bool × Bool)) (reasonBound : reason ≤ 32) (digitBound : lengthDigits ≤ 6) :
    authHeadBytes reason lengthDigits noStore
      (cookie.map (fun flags => cookieValueBytes flags.1 flags.2)) hasNext ≤ 512 := by
  have fixed : fixedHeadBytes ≤ 192 := by decide
  have cache : asciiBytes "Cache-Control: no-store\r\n" ≤ 25 := by decide
  have next : nextLineBytes hasNext ≤ 79 := by cases hasNext <;> decide
  have cookieBound : cookieLineBytes
      (cookie.map (fun flags => cookieValueBytes flags.1 flags.2)) ≤ 128 := by
    cases cookie with
    | none => decide
    | some flags =>
      rcases flags with ⟨clear, secure⟩
      cases clear <;> cases secure <;> decide
  cases noStore <;> simp [authHeadBytes] <;> omega

theorem auth_frame_fits_reserve (maximum body reason lengthDigits : Nat)
    (noStore hasNext : Bool) (cookie : Option (Bool × Bool))
    (bodyBound : body ≤ authBodyLimit) (reasonBound : reason ≤ 32)
    (digitBound : lengthDigits ≤ 6) (machineBound : authBodyLimit + 512 ≤ maximum) :
    let head := authHeadBytes reason lengthDigits noStore
      (cookie.map (fun flags => cookieValueBytes flags.1 flags.2)) hasNext
    stageAuthFrame maximum (body + 512) head body = some (head + body) := by
  dsimp only
  rw [auth_frame_fit_iff]
  have headBound := auth_head_fits_reserve reason lengthDigits noStore hasNext cookie
    reasonBound digitBound
  omega

-- Both registration exclusion arrays encode every admitted credential ID.
-- Each ID is already base64url, so JSON quoting adds two bytes per copy.
private def descriptorBytes : Nat :=
  asciiBytes "{\"id\":" + asciiBytes ",\"type\":\"public-key\"}"

private def exclusionEntries : List Nat → Nat
  | [] => 0
  | width :: rest => 2 * (width + 2) + descriptorBytes + exclusionEntries rest

private theorem exclusion_entries_bound (widths : List Nat)
    (bounded : ∀ width ∈ widths, width ≤ 1364) :
    exclusionEntries widths ≤ 2814 * widths.length := by
  have descriptor : descriptorBytes ≤ 80 := by decide
  induction widths with
  | nil => simp [exclusionEntries]
  | cons width rest ih =>
    have first := bounded width (by simp)
    have others := ih (fun n member => bounded n (by simp [member]))
    simp only [exclusionEntries, List.length_cons]
    omega

-- The empty arrays and quoted placeholders account for all fixed pieces of
-- register_options_route, including both algorithms, RP and user objects.
private def registrationFixedBytes : Nat :=
  asciiBytes "{\"ceremonyID\":\"\",\"excludeCredentials\":[],\"publicKey\":{\"attestation\":\"none\",\"authenticatorSelection\":{\"requireResidentKey\":true,\"residentKey\":\"required\",\"userVerification\":\"required\"},\"challenge\":\"\",\"excludeCredentials\":[]," +
  asciiBytes "\"pubKeyCredParams\":[{\"alg\":-7,\"type\":\"public-key\"},{\"alg\":-8,\"type\":\"public-key\"}],\"rp\":{\"id\":\"localhost\",\"name\":\"Noko\"},\"timeout\":,\"user\":{\"displayName\":\"\",\"id\":\"\",\"name\":\"\"}}}"

def registrationOptionsBytes (widths : List Nat) (escapedName timeoutDigits : Nat) : Nat :=
  registrationFixedBytes + base64urlLength 32 + base64urlLength 32 + base64urlLength 16 +
    timeoutDigits + 2 * escapedName + exclusionEntries widths + 2 * (widths.length - 1)

-- Reducing the lengths of the fixed JSON literals needs extra recursion depth.
set_option maxRecDepth 4096 in
private theorem registration_fixed_bound :
    registrationFixedBytes + base64urlLength 32 + base64urlLength 32 +
      base64urlLength 16 ≤ 1024 := by
  decide

/-- At most 32 credentials, at most 1364 bytes per encoded ID, and at most
200 escaped bytes per 100-byte control-free stored name. The timeout is a
positive signed-64 decimal. This envelope includes both exclusion lists. -/
theorem registration_options_fit (widths : List Nat) (escapedName timeoutDigits : Nat)
    (count : widths.length ≤ 32) (ids : ∀ width ∈ widths, width ≤ 1364)
    (nameBound : escapedName ≤ 200) (timeoutBound : timeoutDigits ≤ 19) :
    registrationOptionsBytes widths escapedName timeoutDigits ≤ authBodyLimit := by
  have fixed := registration_fixed_bound
  have entries := exclusion_entries_bound widths ids
  unfold registrationOptionsBytes authBodyLimit
  omega

structure Ticket where
  incarnation : Nat
  generation : Nat
  slot : Nat
  request : Nat
deriving DecidableEq

/-- The serialized owner supplies the current complete-frame fence, byte
count equality, and release outcome. Pending sends keep the staged ticket.
A completion consumes it in the same transition that authorizes activation. -/
def completeTicket (staged : Option Ticket) (attempt : Ticket)
    (currentFence matchedLength released : Bool) : Bool × Option Ticket :=
  if staged = some attempt ∧ currentFence = true ∧ matchedLength = true ∧ released = true then
    (true, none)
  else (false, staged)

theorem ticket_completion_iff (staged : Option Ticket) (attempt : Ticket)
    (currentFence matchedLength released : Bool) :
    (completeTicket staged attempt currentFence matchedLength released).1 = true ↔
      staged = some attempt ∧ currentFence = true ∧ matchedLength = true ∧ released = true := by
  by_cases ready : staged = some attempt ∧ currentFence = true ∧ matchedLength = true ∧ released = true
  · simp [completeTicket, ready]
  · simp [completeTicket, ready]

theorem completion_spends_ticket (staged : Option Ticket) (attempt : Ticket)
    (currentFence matchedLength released : Bool)
    (completed : (completeTicket staged attempt currentFence matchedLength released).1 = true) :
    (completeTicket staged attempt currentFence matchedLength released).2 = none := by
  have ready := (ticket_completion_iff staged attempt currentFence matchedLength released).mp completed
  simp [completeTicket, ready]

/-- A consumed/retired ticket cannot activate again with empty staging or
after a distinct ticket is staged. The owner must never re-stage a retired
identity. This is a serialized transition, with no CSRF admission in B. -/
theorem retired_ticket_excluded (retired : Ticket) (next : Option Ticket)
    (fresh : next ≠ some retired) (currentFence matchedLength released : Bool) :
    (completeTicket next retired currentFence matchedLength released).1 = false := by
  simp [completeTicket, fresh]

theorem ticket_single_use (staged : Option Ticket) (attempt : Ticket)
    (currentFence matchedLength released nextFence nextLength nextRelease : Bool)
    (completed : (completeTicket staged attempt currentFence matchedLength released).1 = true) :
    (completeTicket (completeTicket staged attempt currentFence matchedLength released).2
      attempt nextFence nextLength nextRelease).1 = false := by
  rw [completion_spends_ticket staged attempt currentFence matchedLength released completed]
  exact retired_ticket_excluded attempt none (by simp) nextFence nextLength nextRelease

end AccountBounds
