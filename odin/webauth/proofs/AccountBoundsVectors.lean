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

/-!
Concrete guards for tests/browser_account/inventory/vectors.json, grouped as in
theorems.json. Each row comment identifies its reviewed fixture.
Byte-count guards use the existing sizing model. Serialized bytes, decoder
validity, buffer contents, ownership and route behavior need native evidence.
-/

namespace AccountBounds

-- Append

-- append.zero
#guard checkedAppend 0 0 0 0 == (some 0)
-- append.exact
#guard checkedAppend 3 7 4 7 == (some 7)
-- append.oneOver
#guard checkedAppend 3 7 5 7 == none
-- append.usedOver
#guard checkedAppend 8 7 0 9 == none
-- append.capOver
#guard checkedAppend 0 8 0 7 == none
-- append.fullZero
#guard checkedAppend 7 7 0 7 == (some 7)
-- append.u64Exact
#guard checkedAppend 18446744073709551614 18446744073709551615 1 18446744073709551615 == (some 18446744073709551615)
-- append.u64Over
#guard checkedAppend 18446744073709551614 18446744073709551615 2 18446744073709551615 == none

-- Encoding length, stream counts and exact/short capacities

private def encodingLengthMatches (bytes numerator sextets remaining length : Nat)
    (shortCapacity : Option Nat) : Bool :=
  decide (4 * bytes + 2 = numerator ∧ numerator ≤ 4094 ∧
    6 * sextets + remaining = 8 * bytes ∧ remaining < 6 ∧
    sextets + (if remaining = 0 then 0 else 1) = length ∧
    length ≤ 1364 ∧ base64urlLength bytes = length ∧
    base64urlLength bytes ≤ length ∧ 8 * bytes ≤ 6 * length) &&
  (match shortCapacity with
   | none => length == 0
   | some capacity =>
     decide (¬ base64urlLength bytes ≤ capacity ∧ ¬ 8 * bytes ≤ 6 * capacity))

-- encoding.0000
#guard encodingLengthMatches 0 2 0 0 0 none
-- encoding.0001
#guard encodingLengthMatches 1 6 1 2 2 (some 1)
-- encoding.0002
#guard encodingLengthMatches 2 10 2 4 3 (some 2)
-- encoding.0003
#guard encodingLengthMatches 3 14 4 0 4 (some 3)
-- encoding.0004
#guard encodingLengthMatches 4 18 5 2 6 (some 5)
-- encoding.0005
#guard encodingLengthMatches 5 22 6 4 7 (some 6)
-- encoding.0006
#guard encodingLengthMatches 6 26 8 0 8 (some 7)
-- encoding.0007
#guard encodingLengthMatches 7 30 9 2 10 (some 9)
-- encoding.0008
#guard encodingLengthMatches 8 34 10 4 11 (some 10)
-- encoding.0009
#guard encodingLengthMatches 9 38 12 0 12 (some 11)
-- encoding.0010
#guard encodingLengthMatches 10 42 13 2 14 (some 13)
-- encoding.0011
#guard encodingLengthMatches 11 46 14 4 15 (some 14)
-- encoding.0012
#guard encodingLengthMatches 12 50 16 0 16 (some 15)
-- encoding.0013
#guard encodingLengthMatches 13 54 17 2 18 (some 17)
-- encoding.0014
#guard encodingLengthMatches 14 58 18 4 19 (some 18)
-- encoding.0015
#guard encodingLengthMatches 15 62 20 0 20 (some 19)
-- encoding.0016
#guard encodingLengthMatches 16 66 21 2 22 (some 21)
-- encoding.0017
#guard encodingLengthMatches 17 70 22 4 23 (some 22)
-- encoding.0018
#guard encodingLengthMatches 18 74 24 0 24 (some 23)
-- encoding.0019
#guard encodingLengthMatches 19 78 25 2 26 (some 25)
-- encoding.0020
#guard encodingLengthMatches 20 82 26 4 27 (some 26)
-- encoding.0021
#guard encodingLengthMatches 21 86 28 0 28 (some 27)
-- encoding.0022
#guard encodingLengthMatches 22 90 29 2 30 (some 29)
-- encoding.0023
#guard encodingLengthMatches 23 94 30 4 31 (some 30)
-- encoding.0024
#guard encodingLengthMatches 24 98 32 0 32 (some 31)
-- encoding.0025
#guard encodingLengthMatches 25 102 33 2 34 (some 33)
-- encoding.0026
#guard encodingLengthMatches 26 106 34 4 35 (some 34)
-- encoding.0027
#guard encodingLengthMatches 27 110 36 0 36 (some 35)
-- encoding.0028
#guard encodingLengthMatches 28 114 37 2 38 (some 37)
-- encoding.0029
#guard encodingLengthMatches 29 118 38 4 39 (some 38)
-- encoding.0030
#guard encodingLengthMatches 30 122 40 0 40 (some 39)
-- encoding.0031
#guard encodingLengthMatches 31 126 41 2 42 (some 41)
-- encoding.0032
#guard encodingLengthMatches 32 130 42 4 43 (some 42)
-- encoding.0033
#guard encodingLengthMatches 33 134 44 0 44 (some 43)
-- encoding.0034
#guard encodingLengthMatches 34 138 45 2 46 (some 45)
-- encoding.0035
#guard encodingLengthMatches 35 142 46 4 47 (some 46)
-- encoding.0036
#guard encodingLengthMatches 36 146 48 0 48 (some 47)
-- encoding.0037
#guard encodingLengthMatches 37 150 49 2 50 (some 49)
-- encoding.0038
#guard encodingLengthMatches 38 154 50 4 51 (some 50)
-- encoding.0039
#guard encodingLengthMatches 39 158 52 0 52 (some 51)
-- encoding.0040
#guard encodingLengthMatches 40 162 53 2 54 (some 53)
-- encoding.0041
#guard encodingLengthMatches 41 166 54 4 55 (some 54)
-- encoding.0042
#guard encodingLengthMatches 42 170 56 0 56 (some 55)
-- encoding.0043
#guard encodingLengthMatches 43 174 57 2 58 (some 57)
-- encoding.0044
#guard encodingLengthMatches 44 178 58 4 59 (some 58)
-- encoding.0045
#guard encodingLengthMatches 45 182 60 0 60 (some 59)
-- encoding.0046
#guard encodingLengthMatches 46 186 61 2 62 (some 61)
-- encoding.0047
#guard encodingLengthMatches 47 190 62 4 63 (some 62)
-- encoding.0048
#guard encodingLengthMatches 48 194 64 0 64 (some 63)
-- encoding.0049
#guard encodingLengthMatches 49 198 65 2 66 (some 65)
-- encoding.0050
#guard encodingLengthMatches 50 202 66 4 67 (some 66)
-- encoding.0051
#guard encodingLengthMatches 51 206 68 0 68 (some 67)
-- encoding.0052
#guard encodingLengthMatches 52 210 69 2 70 (some 69)
-- encoding.0053
#guard encodingLengthMatches 53 214 70 4 71 (some 70)
-- encoding.0054
#guard encodingLengthMatches 54 218 72 0 72 (some 71)
-- encoding.0055
#guard encodingLengthMatches 55 222 73 2 74 (some 73)
-- encoding.0056
#guard encodingLengthMatches 56 226 74 4 75 (some 74)
-- encoding.0057
#guard encodingLengthMatches 57 230 76 0 76 (some 75)
-- encoding.0058
#guard encodingLengthMatches 58 234 77 2 78 (some 77)
-- encoding.0059
#guard encodingLengthMatches 59 238 78 4 79 (some 78)
-- encoding.0060
#guard encodingLengthMatches 60 242 80 0 80 (some 79)
-- encoding.0061
#guard encodingLengthMatches 61 246 81 2 82 (some 81)
-- encoding.0062
#guard encodingLengthMatches 62 250 82 4 83 (some 82)
-- encoding.0063
#guard encodingLengthMatches 63 254 84 0 84 (some 83)
-- encoding.0064
#guard encodingLengthMatches 64 258 85 2 86 (some 85)
-- encoding.0065
#guard encodingLengthMatches 65 262 86 4 87 (some 86)
-- encoding.0066
#guard encodingLengthMatches 66 266 88 0 88 (some 87)
-- encoding.0067
#guard encodingLengthMatches 67 270 89 2 90 (some 89)
-- encoding.0068
#guard encodingLengthMatches 68 274 90 4 91 (some 90)
-- encoding.0069
#guard encodingLengthMatches 69 278 92 0 92 (some 91)
-- encoding.0070
#guard encodingLengthMatches 70 282 93 2 94 (some 93)
-- encoding.0071
#guard encodingLengthMatches 71 286 94 4 95 (some 94)
-- encoding.0072
#guard encodingLengthMatches 72 290 96 0 96 (some 95)
-- encoding.0073
#guard encodingLengthMatches 73 294 97 2 98 (some 97)
-- encoding.0074
#guard encodingLengthMatches 74 298 98 4 99 (some 98)
-- encoding.0075
#guard encodingLengthMatches 75 302 100 0 100 (some 99)
-- encoding.0076
#guard encodingLengthMatches 76 306 101 2 102 (some 101)
-- encoding.0077
#guard encodingLengthMatches 77 310 102 4 103 (some 102)
-- encoding.0078
#guard encodingLengthMatches 78 314 104 0 104 (some 103)
-- encoding.0079
#guard encodingLengthMatches 79 318 105 2 106 (some 105)
-- encoding.0080
#guard encodingLengthMatches 80 322 106 4 107 (some 106)
-- encoding.0081
#guard encodingLengthMatches 81 326 108 0 108 (some 107)
-- encoding.0082
#guard encodingLengthMatches 82 330 109 2 110 (some 109)
-- encoding.0083
#guard encodingLengthMatches 83 334 110 4 111 (some 110)
-- encoding.0084
#guard encodingLengthMatches 84 338 112 0 112 (some 111)
-- encoding.0085
#guard encodingLengthMatches 85 342 113 2 114 (some 113)
-- encoding.0086
#guard encodingLengthMatches 86 346 114 4 115 (some 114)
-- encoding.0087
#guard encodingLengthMatches 87 350 116 0 116 (some 115)
-- encoding.0088
#guard encodingLengthMatches 88 354 117 2 118 (some 117)
-- encoding.0089
#guard encodingLengthMatches 89 358 118 4 119 (some 118)
-- encoding.0090
#guard encodingLengthMatches 90 362 120 0 120 (some 119)
-- encoding.0091
#guard encodingLengthMatches 91 366 121 2 122 (some 121)
-- encoding.0092
#guard encodingLengthMatches 92 370 122 4 123 (some 122)
-- encoding.0093
#guard encodingLengthMatches 93 374 124 0 124 (some 123)
-- encoding.0094
#guard encodingLengthMatches 94 378 125 2 126 (some 125)
-- encoding.0095
#guard encodingLengthMatches 95 382 126 4 127 (some 126)
-- encoding.0096
#guard encodingLengthMatches 96 386 128 0 128 (some 127)
-- encoding.0097
#guard encodingLengthMatches 97 390 129 2 130 (some 129)
-- encoding.0098
#guard encodingLengthMatches 98 394 130 4 131 (some 130)
-- encoding.0099
#guard encodingLengthMatches 99 398 132 0 132 (some 131)
-- encoding.0100
#guard encodingLengthMatches 100 402 133 2 134 (some 133)
-- encoding.0101
#guard encodingLengthMatches 101 406 134 4 135 (some 134)
-- encoding.0102
#guard encodingLengthMatches 102 410 136 0 136 (some 135)
-- encoding.0103
#guard encodingLengthMatches 103 414 137 2 138 (some 137)
-- encoding.0104
#guard encodingLengthMatches 104 418 138 4 139 (some 138)
-- encoding.0105
#guard encodingLengthMatches 105 422 140 0 140 (some 139)
-- encoding.0106
#guard encodingLengthMatches 106 426 141 2 142 (some 141)
-- encoding.0107
#guard encodingLengthMatches 107 430 142 4 143 (some 142)
-- encoding.0108
#guard encodingLengthMatches 108 434 144 0 144 (some 143)
-- encoding.0109
#guard encodingLengthMatches 109 438 145 2 146 (some 145)
-- encoding.0110
#guard encodingLengthMatches 110 442 146 4 147 (some 146)
-- encoding.0111
#guard encodingLengthMatches 111 446 148 0 148 (some 147)
-- encoding.0112
#guard encodingLengthMatches 112 450 149 2 150 (some 149)
-- encoding.0113
#guard encodingLengthMatches 113 454 150 4 151 (some 150)
-- encoding.0114
#guard encodingLengthMatches 114 458 152 0 152 (some 151)
-- encoding.0115
#guard encodingLengthMatches 115 462 153 2 154 (some 153)
-- encoding.0116
#guard encodingLengthMatches 116 466 154 4 155 (some 154)
-- encoding.0117
#guard encodingLengthMatches 117 470 156 0 156 (some 155)
-- encoding.0118
#guard encodingLengthMatches 118 474 157 2 158 (some 157)
-- encoding.0119
#guard encodingLengthMatches 119 478 158 4 159 (some 158)
-- encoding.0120
#guard encodingLengthMatches 120 482 160 0 160 (some 159)
-- encoding.0121
#guard encodingLengthMatches 121 486 161 2 162 (some 161)
-- encoding.0122
#guard encodingLengthMatches 122 490 162 4 163 (some 162)
-- encoding.0123
#guard encodingLengthMatches 123 494 164 0 164 (some 163)
-- encoding.0124
#guard encodingLengthMatches 124 498 165 2 166 (some 165)
-- encoding.0125
#guard encodingLengthMatches 125 502 166 4 167 (some 166)
-- encoding.0126
#guard encodingLengthMatches 126 506 168 0 168 (some 167)
-- encoding.0127
#guard encodingLengthMatches 127 510 169 2 170 (some 169)
-- encoding.0128
#guard encodingLengthMatches 128 514 170 4 171 (some 170)
-- encoding.0129
#guard encodingLengthMatches 129 518 172 0 172 (some 171)
-- encoding.0130
#guard encodingLengthMatches 130 522 173 2 174 (some 173)
-- encoding.0131
#guard encodingLengthMatches 131 526 174 4 175 (some 174)
-- encoding.0132
#guard encodingLengthMatches 132 530 176 0 176 (some 175)
-- encoding.0133
#guard encodingLengthMatches 133 534 177 2 178 (some 177)
-- encoding.0134
#guard encodingLengthMatches 134 538 178 4 179 (some 178)
-- encoding.0135
#guard encodingLengthMatches 135 542 180 0 180 (some 179)
-- encoding.0136
#guard encodingLengthMatches 136 546 181 2 182 (some 181)
-- encoding.0137
#guard encodingLengthMatches 137 550 182 4 183 (some 182)
-- encoding.0138
#guard encodingLengthMatches 138 554 184 0 184 (some 183)
-- encoding.0139
#guard encodingLengthMatches 139 558 185 2 186 (some 185)
-- encoding.0140
#guard encodingLengthMatches 140 562 186 4 187 (some 186)
-- encoding.0141
#guard encodingLengthMatches 141 566 188 0 188 (some 187)
-- encoding.0142
#guard encodingLengthMatches 142 570 189 2 190 (some 189)
-- encoding.0143
#guard encodingLengthMatches 143 574 190 4 191 (some 190)
-- encoding.0144
#guard encodingLengthMatches 144 578 192 0 192 (some 191)
-- encoding.0145
#guard encodingLengthMatches 145 582 193 2 194 (some 193)
-- encoding.0146
#guard encodingLengthMatches 146 586 194 4 195 (some 194)
-- encoding.0147
#guard encodingLengthMatches 147 590 196 0 196 (some 195)
-- encoding.0148
#guard encodingLengthMatches 148 594 197 2 198 (some 197)
-- encoding.0149
#guard encodingLengthMatches 149 598 198 4 199 (some 198)
-- encoding.0150
#guard encodingLengthMatches 150 602 200 0 200 (some 199)
-- encoding.0151
#guard encodingLengthMatches 151 606 201 2 202 (some 201)
-- encoding.0152
#guard encodingLengthMatches 152 610 202 4 203 (some 202)
-- encoding.0153
#guard encodingLengthMatches 153 614 204 0 204 (some 203)
-- encoding.0154
#guard encodingLengthMatches 154 618 205 2 206 (some 205)
-- encoding.0155
#guard encodingLengthMatches 155 622 206 4 207 (some 206)
-- encoding.0156
#guard encodingLengthMatches 156 626 208 0 208 (some 207)
-- encoding.0157
#guard encodingLengthMatches 157 630 209 2 210 (some 209)
-- encoding.0158
#guard encodingLengthMatches 158 634 210 4 211 (some 210)
-- encoding.0159
#guard encodingLengthMatches 159 638 212 0 212 (some 211)
-- encoding.0160
#guard encodingLengthMatches 160 642 213 2 214 (some 213)
-- encoding.0161
#guard encodingLengthMatches 161 646 214 4 215 (some 214)
-- encoding.0162
#guard encodingLengthMatches 162 650 216 0 216 (some 215)
-- encoding.0163
#guard encodingLengthMatches 163 654 217 2 218 (some 217)
-- encoding.0164
#guard encodingLengthMatches 164 658 218 4 219 (some 218)
-- encoding.0165
#guard encodingLengthMatches 165 662 220 0 220 (some 219)
-- encoding.0166
#guard encodingLengthMatches 166 666 221 2 222 (some 221)
-- encoding.0167
#guard encodingLengthMatches 167 670 222 4 223 (some 222)
-- encoding.0168
#guard encodingLengthMatches 168 674 224 0 224 (some 223)
-- encoding.0169
#guard encodingLengthMatches 169 678 225 2 226 (some 225)
-- encoding.0170
#guard encodingLengthMatches 170 682 226 4 227 (some 226)
-- encoding.0171
#guard encodingLengthMatches 171 686 228 0 228 (some 227)
-- encoding.0172
#guard encodingLengthMatches 172 690 229 2 230 (some 229)
-- encoding.0173
#guard encodingLengthMatches 173 694 230 4 231 (some 230)
-- encoding.0174
#guard encodingLengthMatches 174 698 232 0 232 (some 231)
-- encoding.0175
#guard encodingLengthMatches 175 702 233 2 234 (some 233)
-- encoding.0176
#guard encodingLengthMatches 176 706 234 4 235 (some 234)
-- encoding.0177
#guard encodingLengthMatches 177 710 236 0 236 (some 235)
-- encoding.0178
#guard encodingLengthMatches 178 714 237 2 238 (some 237)
-- encoding.0179
#guard encodingLengthMatches 179 718 238 4 239 (some 238)
-- encoding.0180
#guard encodingLengthMatches 180 722 240 0 240 (some 239)
-- encoding.0181
#guard encodingLengthMatches 181 726 241 2 242 (some 241)
-- encoding.0182
#guard encodingLengthMatches 182 730 242 4 243 (some 242)
-- encoding.0183
#guard encodingLengthMatches 183 734 244 0 244 (some 243)
-- encoding.0184
#guard encodingLengthMatches 184 738 245 2 246 (some 245)
-- encoding.0185
#guard encodingLengthMatches 185 742 246 4 247 (some 246)
-- encoding.0186
#guard encodingLengthMatches 186 746 248 0 248 (some 247)
-- encoding.0187
#guard encodingLengthMatches 187 750 249 2 250 (some 249)
-- encoding.0188
#guard encodingLengthMatches 188 754 250 4 251 (some 250)
-- encoding.0189
#guard encodingLengthMatches 189 758 252 0 252 (some 251)
-- encoding.0190
#guard encodingLengthMatches 190 762 253 2 254 (some 253)
-- encoding.0191
#guard encodingLengthMatches 191 766 254 4 255 (some 254)
-- encoding.0192
#guard encodingLengthMatches 192 770 256 0 256 (some 255)
-- encoding.0193
#guard encodingLengthMatches 193 774 257 2 258 (some 257)
-- encoding.0194
#guard encodingLengthMatches 194 778 258 4 259 (some 258)
-- encoding.0195
#guard encodingLengthMatches 195 782 260 0 260 (some 259)
-- encoding.0196
#guard encodingLengthMatches 196 786 261 2 262 (some 261)
-- encoding.0197
#guard encodingLengthMatches 197 790 262 4 263 (some 262)
-- encoding.0198
#guard encodingLengthMatches 198 794 264 0 264 (some 263)
-- encoding.0199
#guard encodingLengthMatches 199 798 265 2 266 (some 265)
-- encoding.0200
#guard encodingLengthMatches 200 802 266 4 267 (some 266)
-- encoding.0201
#guard encodingLengthMatches 201 806 268 0 268 (some 267)
-- encoding.0202
#guard encodingLengthMatches 202 810 269 2 270 (some 269)
-- encoding.0203
#guard encodingLengthMatches 203 814 270 4 271 (some 270)
-- encoding.0204
#guard encodingLengthMatches 204 818 272 0 272 (some 271)
-- encoding.0205
#guard encodingLengthMatches 205 822 273 2 274 (some 273)
-- encoding.0206
#guard encodingLengthMatches 206 826 274 4 275 (some 274)
-- encoding.0207
#guard encodingLengthMatches 207 830 276 0 276 (some 275)
-- encoding.0208
#guard encodingLengthMatches 208 834 277 2 278 (some 277)
-- encoding.0209
#guard encodingLengthMatches 209 838 278 4 279 (some 278)
-- encoding.0210
#guard encodingLengthMatches 210 842 280 0 280 (some 279)
-- encoding.0211
#guard encodingLengthMatches 211 846 281 2 282 (some 281)
-- encoding.0212
#guard encodingLengthMatches 212 850 282 4 283 (some 282)
-- encoding.0213
#guard encodingLengthMatches 213 854 284 0 284 (some 283)
-- encoding.0214
#guard encodingLengthMatches 214 858 285 2 286 (some 285)
-- encoding.0215
#guard encodingLengthMatches 215 862 286 4 287 (some 286)
-- encoding.0216
#guard encodingLengthMatches 216 866 288 0 288 (some 287)
-- encoding.0217
#guard encodingLengthMatches 217 870 289 2 290 (some 289)
-- encoding.0218
#guard encodingLengthMatches 218 874 290 4 291 (some 290)
-- encoding.0219
#guard encodingLengthMatches 219 878 292 0 292 (some 291)
-- encoding.0220
#guard encodingLengthMatches 220 882 293 2 294 (some 293)
-- encoding.0221
#guard encodingLengthMatches 221 886 294 4 295 (some 294)
-- encoding.0222
#guard encodingLengthMatches 222 890 296 0 296 (some 295)
-- encoding.0223
#guard encodingLengthMatches 223 894 297 2 298 (some 297)
-- encoding.0224
#guard encodingLengthMatches 224 898 298 4 299 (some 298)
-- encoding.0225
#guard encodingLengthMatches 225 902 300 0 300 (some 299)
-- encoding.0226
#guard encodingLengthMatches 226 906 301 2 302 (some 301)
-- encoding.0227
#guard encodingLengthMatches 227 910 302 4 303 (some 302)
-- encoding.0228
#guard encodingLengthMatches 228 914 304 0 304 (some 303)
-- encoding.0229
#guard encodingLengthMatches 229 918 305 2 306 (some 305)
-- encoding.0230
#guard encodingLengthMatches 230 922 306 4 307 (some 306)
-- encoding.0231
#guard encodingLengthMatches 231 926 308 0 308 (some 307)
-- encoding.0232
#guard encodingLengthMatches 232 930 309 2 310 (some 309)
-- encoding.0233
#guard encodingLengthMatches 233 934 310 4 311 (some 310)
-- encoding.0234
#guard encodingLengthMatches 234 938 312 0 312 (some 311)
-- encoding.0235
#guard encodingLengthMatches 235 942 313 2 314 (some 313)
-- encoding.0236
#guard encodingLengthMatches 236 946 314 4 315 (some 314)
-- encoding.0237
#guard encodingLengthMatches 237 950 316 0 316 (some 315)
-- encoding.0238
#guard encodingLengthMatches 238 954 317 2 318 (some 317)
-- encoding.0239
#guard encodingLengthMatches 239 958 318 4 319 (some 318)
-- encoding.0240
#guard encodingLengthMatches 240 962 320 0 320 (some 319)
-- encoding.0241
#guard encodingLengthMatches 241 966 321 2 322 (some 321)
-- encoding.0242
#guard encodingLengthMatches 242 970 322 4 323 (some 322)
-- encoding.0243
#guard encodingLengthMatches 243 974 324 0 324 (some 323)
-- encoding.0244
#guard encodingLengthMatches 244 978 325 2 326 (some 325)
-- encoding.0245
#guard encodingLengthMatches 245 982 326 4 327 (some 326)
-- encoding.0246
#guard encodingLengthMatches 246 986 328 0 328 (some 327)
-- encoding.0247
#guard encodingLengthMatches 247 990 329 2 330 (some 329)
-- encoding.0248
#guard encodingLengthMatches 248 994 330 4 331 (some 330)
-- encoding.0249
#guard encodingLengthMatches 249 998 332 0 332 (some 331)
-- encoding.0250
#guard encodingLengthMatches 250 1002 333 2 334 (some 333)
-- encoding.0251
#guard encodingLengthMatches 251 1006 334 4 335 (some 334)
-- encoding.0252
#guard encodingLengthMatches 252 1010 336 0 336 (some 335)
-- encoding.0253
#guard encodingLengthMatches 253 1014 337 2 338 (some 337)
-- encoding.0254
#guard encodingLengthMatches 254 1018 338 4 339 (some 338)
-- encoding.0255
#guard encodingLengthMatches 255 1022 340 0 340 (some 339)
-- encoding.0256
#guard encodingLengthMatches 256 1026 341 2 342 (some 341)
-- encoding.0257
#guard encodingLengthMatches 257 1030 342 4 343 (some 342)
-- encoding.0258
#guard encodingLengthMatches 258 1034 344 0 344 (some 343)
-- encoding.0259
#guard encodingLengthMatches 259 1038 345 2 346 (some 345)
-- encoding.0260
#guard encodingLengthMatches 260 1042 346 4 347 (some 346)
-- encoding.0261
#guard encodingLengthMatches 261 1046 348 0 348 (some 347)
-- encoding.0262
#guard encodingLengthMatches 262 1050 349 2 350 (some 349)
-- encoding.0263
#guard encodingLengthMatches 263 1054 350 4 351 (some 350)
-- encoding.0264
#guard encodingLengthMatches 264 1058 352 0 352 (some 351)
-- encoding.0265
#guard encodingLengthMatches 265 1062 353 2 354 (some 353)
-- encoding.0266
#guard encodingLengthMatches 266 1066 354 4 355 (some 354)
-- encoding.0267
#guard encodingLengthMatches 267 1070 356 0 356 (some 355)
-- encoding.0268
#guard encodingLengthMatches 268 1074 357 2 358 (some 357)
-- encoding.0269
#guard encodingLengthMatches 269 1078 358 4 359 (some 358)
-- encoding.0270
#guard encodingLengthMatches 270 1082 360 0 360 (some 359)
-- encoding.0271
#guard encodingLengthMatches 271 1086 361 2 362 (some 361)
-- encoding.0272
#guard encodingLengthMatches 272 1090 362 4 363 (some 362)
-- encoding.0273
#guard encodingLengthMatches 273 1094 364 0 364 (some 363)
-- encoding.0274
#guard encodingLengthMatches 274 1098 365 2 366 (some 365)
-- encoding.0275
#guard encodingLengthMatches 275 1102 366 4 367 (some 366)
-- encoding.0276
#guard encodingLengthMatches 276 1106 368 0 368 (some 367)
-- encoding.0277
#guard encodingLengthMatches 277 1110 369 2 370 (some 369)
-- encoding.0278
#guard encodingLengthMatches 278 1114 370 4 371 (some 370)
-- encoding.0279
#guard encodingLengthMatches 279 1118 372 0 372 (some 371)
-- encoding.0280
#guard encodingLengthMatches 280 1122 373 2 374 (some 373)
-- encoding.0281
#guard encodingLengthMatches 281 1126 374 4 375 (some 374)
-- encoding.0282
#guard encodingLengthMatches 282 1130 376 0 376 (some 375)
-- encoding.0283
#guard encodingLengthMatches 283 1134 377 2 378 (some 377)
-- encoding.0284
#guard encodingLengthMatches 284 1138 378 4 379 (some 378)
-- encoding.0285
#guard encodingLengthMatches 285 1142 380 0 380 (some 379)
-- encoding.0286
#guard encodingLengthMatches 286 1146 381 2 382 (some 381)
-- encoding.0287
#guard encodingLengthMatches 287 1150 382 4 383 (some 382)
-- encoding.0288
#guard encodingLengthMatches 288 1154 384 0 384 (some 383)
-- encoding.0289
#guard encodingLengthMatches 289 1158 385 2 386 (some 385)
-- encoding.0290
#guard encodingLengthMatches 290 1162 386 4 387 (some 386)
-- encoding.0291
#guard encodingLengthMatches 291 1166 388 0 388 (some 387)
-- encoding.0292
#guard encodingLengthMatches 292 1170 389 2 390 (some 389)
-- encoding.0293
#guard encodingLengthMatches 293 1174 390 4 391 (some 390)
-- encoding.0294
#guard encodingLengthMatches 294 1178 392 0 392 (some 391)
-- encoding.0295
#guard encodingLengthMatches 295 1182 393 2 394 (some 393)
-- encoding.0296
#guard encodingLengthMatches 296 1186 394 4 395 (some 394)
-- encoding.0297
#guard encodingLengthMatches 297 1190 396 0 396 (some 395)
-- encoding.0298
#guard encodingLengthMatches 298 1194 397 2 398 (some 397)
-- encoding.0299
#guard encodingLengthMatches 299 1198 398 4 399 (some 398)
-- encoding.0300
#guard encodingLengthMatches 300 1202 400 0 400 (some 399)
-- encoding.0301
#guard encodingLengthMatches 301 1206 401 2 402 (some 401)
-- encoding.0302
#guard encodingLengthMatches 302 1210 402 4 403 (some 402)
-- encoding.0303
#guard encodingLengthMatches 303 1214 404 0 404 (some 403)
-- encoding.0304
#guard encodingLengthMatches 304 1218 405 2 406 (some 405)
-- encoding.0305
#guard encodingLengthMatches 305 1222 406 4 407 (some 406)
-- encoding.0306
#guard encodingLengthMatches 306 1226 408 0 408 (some 407)
-- encoding.0307
#guard encodingLengthMatches 307 1230 409 2 410 (some 409)
-- encoding.0308
#guard encodingLengthMatches 308 1234 410 4 411 (some 410)
-- encoding.0309
#guard encodingLengthMatches 309 1238 412 0 412 (some 411)
-- encoding.0310
#guard encodingLengthMatches 310 1242 413 2 414 (some 413)
-- encoding.0311
#guard encodingLengthMatches 311 1246 414 4 415 (some 414)
-- encoding.0312
#guard encodingLengthMatches 312 1250 416 0 416 (some 415)
-- encoding.0313
#guard encodingLengthMatches 313 1254 417 2 418 (some 417)
-- encoding.0314
#guard encodingLengthMatches 314 1258 418 4 419 (some 418)
-- encoding.0315
#guard encodingLengthMatches 315 1262 420 0 420 (some 419)
-- encoding.0316
#guard encodingLengthMatches 316 1266 421 2 422 (some 421)
-- encoding.0317
#guard encodingLengthMatches 317 1270 422 4 423 (some 422)
-- encoding.0318
#guard encodingLengthMatches 318 1274 424 0 424 (some 423)
-- encoding.0319
#guard encodingLengthMatches 319 1278 425 2 426 (some 425)
-- encoding.0320
#guard encodingLengthMatches 320 1282 426 4 427 (some 426)
-- encoding.0321
#guard encodingLengthMatches 321 1286 428 0 428 (some 427)
-- encoding.0322
#guard encodingLengthMatches 322 1290 429 2 430 (some 429)
-- encoding.0323
#guard encodingLengthMatches 323 1294 430 4 431 (some 430)
-- encoding.0324
#guard encodingLengthMatches 324 1298 432 0 432 (some 431)
-- encoding.0325
#guard encodingLengthMatches 325 1302 433 2 434 (some 433)
-- encoding.0326
#guard encodingLengthMatches 326 1306 434 4 435 (some 434)
-- encoding.0327
#guard encodingLengthMatches 327 1310 436 0 436 (some 435)
-- encoding.0328
#guard encodingLengthMatches 328 1314 437 2 438 (some 437)
-- encoding.0329
#guard encodingLengthMatches 329 1318 438 4 439 (some 438)
-- encoding.0330
#guard encodingLengthMatches 330 1322 440 0 440 (some 439)
-- encoding.0331
#guard encodingLengthMatches 331 1326 441 2 442 (some 441)
-- encoding.0332
#guard encodingLengthMatches 332 1330 442 4 443 (some 442)
-- encoding.0333
#guard encodingLengthMatches 333 1334 444 0 444 (some 443)
-- encoding.0334
#guard encodingLengthMatches 334 1338 445 2 446 (some 445)
-- encoding.0335
#guard encodingLengthMatches 335 1342 446 4 447 (some 446)
-- encoding.0336
#guard encodingLengthMatches 336 1346 448 0 448 (some 447)
-- encoding.0337
#guard encodingLengthMatches 337 1350 449 2 450 (some 449)
-- encoding.0338
#guard encodingLengthMatches 338 1354 450 4 451 (some 450)
-- encoding.0339
#guard encodingLengthMatches 339 1358 452 0 452 (some 451)
-- encoding.0340
#guard encodingLengthMatches 340 1362 453 2 454 (some 453)
-- encoding.0341
#guard encodingLengthMatches 341 1366 454 4 455 (some 454)
-- encoding.0342
#guard encodingLengthMatches 342 1370 456 0 456 (some 455)
-- encoding.0343
#guard encodingLengthMatches 343 1374 457 2 458 (some 457)
-- encoding.0344
#guard encodingLengthMatches 344 1378 458 4 459 (some 458)
-- encoding.0345
#guard encodingLengthMatches 345 1382 460 0 460 (some 459)
-- encoding.0346
#guard encodingLengthMatches 346 1386 461 2 462 (some 461)
-- encoding.0347
#guard encodingLengthMatches 347 1390 462 4 463 (some 462)
-- encoding.0348
#guard encodingLengthMatches 348 1394 464 0 464 (some 463)
-- encoding.0349
#guard encodingLengthMatches 349 1398 465 2 466 (some 465)
-- encoding.0350
#guard encodingLengthMatches 350 1402 466 4 467 (some 466)
-- encoding.0351
#guard encodingLengthMatches 351 1406 468 0 468 (some 467)
-- encoding.0352
#guard encodingLengthMatches 352 1410 469 2 470 (some 469)
-- encoding.0353
#guard encodingLengthMatches 353 1414 470 4 471 (some 470)
-- encoding.0354
#guard encodingLengthMatches 354 1418 472 0 472 (some 471)
-- encoding.0355
#guard encodingLengthMatches 355 1422 473 2 474 (some 473)
-- encoding.0356
#guard encodingLengthMatches 356 1426 474 4 475 (some 474)
-- encoding.0357
#guard encodingLengthMatches 357 1430 476 0 476 (some 475)
-- encoding.0358
#guard encodingLengthMatches 358 1434 477 2 478 (some 477)
-- encoding.0359
#guard encodingLengthMatches 359 1438 478 4 479 (some 478)
-- encoding.0360
#guard encodingLengthMatches 360 1442 480 0 480 (some 479)
-- encoding.0361
#guard encodingLengthMatches 361 1446 481 2 482 (some 481)
-- encoding.0362
#guard encodingLengthMatches 362 1450 482 4 483 (some 482)
-- encoding.0363
#guard encodingLengthMatches 363 1454 484 0 484 (some 483)
-- encoding.0364
#guard encodingLengthMatches 364 1458 485 2 486 (some 485)
-- encoding.0365
#guard encodingLengthMatches 365 1462 486 4 487 (some 486)
-- encoding.0366
#guard encodingLengthMatches 366 1466 488 0 488 (some 487)
-- encoding.0367
#guard encodingLengthMatches 367 1470 489 2 490 (some 489)
-- encoding.0368
#guard encodingLengthMatches 368 1474 490 4 491 (some 490)
-- encoding.0369
#guard encodingLengthMatches 369 1478 492 0 492 (some 491)
-- encoding.0370
#guard encodingLengthMatches 370 1482 493 2 494 (some 493)
-- encoding.0371
#guard encodingLengthMatches 371 1486 494 4 495 (some 494)
-- encoding.0372
#guard encodingLengthMatches 372 1490 496 0 496 (some 495)
-- encoding.0373
#guard encodingLengthMatches 373 1494 497 2 498 (some 497)
-- encoding.0374
#guard encodingLengthMatches 374 1498 498 4 499 (some 498)
-- encoding.0375
#guard encodingLengthMatches 375 1502 500 0 500 (some 499)
-- encoding.0376
#guard encodingLengthMatches 376 1506 501 2 502 (some 501)
-- encoding.0377
#guard encodingLengthMatches 377 1510 502 4 503 (some 502)
-- encoding.0378
#guard encodingLengthMatches 378 1514 504 0 504 (some 503)
-- encoding.0379
#guard encodingLengthMatches 379 1518 505 2 506 (some 505)
-- encoding.0380
#guard encodingLengthMatches 380 1522 506 4 507 (some 506)
-- encoding.0381
#guard encodingLengthMatches 381 1526 508 0 508 (some 507)
-- encoding.0382
#guard encodingLengthMatches 382 1530 509 2 510 (some 509)
-- encoding.0383
#guard encodingLengthMatches 383 1534 510 4 511 (some 510)
-- encoding.0384
#guard encodingLengthMatches 384 1538 512 0 512 (some 511)
-- encoding.0385
#guard encodingLengthMatches 385 1542 513 2 514 (some 513)
-- encoding.0386
#guard encodingLengthMatches 386 1546 514 4 515 (some 514)
-- encoding.0387
#guard encodingLengthMatches 387 1550 516 0 516 (some 515)
-- encoding.0388
#guard encodingLengthMatches 388 1554 517 2 518 (some 517)
-- encoding.0389
#guard encodingLengthMatches 389 1558 518 4 519 (some 518)
-- encoding.0390
#guard encodingLengthMatches 390 1562 520 0 520 (some 519)
-- encoding.0391
#guard encodingLengthMatches 391 1566 521 2 522 (some 521)
-- encoding.0392
#guard encodingLengthMatches 392 1570 522 4 523 (some 522)
-- encoding.0393
#guard encodingLengthMatches 393 1574 524 0 524 (some 523)
-- encoding.0394
#guard encodingLengthMatches 394 1578 525 2 526 (some 525)
-- encoding.0395
#guard encodingLengthMatches 395 1582 526 4 527 (some 526)
-- encoding.0396
#guard encodingLengthMatches 396 1586 528 0 528 (some 527)
-- encoding.0397
#guard encodingLengthMatches 397 1590 529 2 530 (some 529)
-- encoding.0398
#guard encodingLengthMatches 398 1594 530 4 531 (some 530)
-- encoding.0399
#guard encodingLengthMatches 399 1598 532 0 532 (some 531)
-- encoding.0400
#guard encodingLengthMatches 400 1602 533 2 534 (some 533)
-- encoding.0401
#guard encodingLengthMatches 401 1606 534 4 535 (some 534)
-- encoding.0402
#guard encodingLengthMatches 402 1610 536 0 536 (some 535)
-- encoding.0403
#guard encodingLengthMatches 403 1614 537 2 538 (some 537)
-- encoding.0404
#guard encodingLengthMatches 404 1618 538 4 539 (some 538)
-- encoding.0405
#guard encodingLengthMatches 405 1622 540 0 540 (some 539)
-- encoding.0406
#guard encodingLengthMatches 406 1626 541 2 542 (some 541)
-- encoding.0407
#guard encodingLengthMatches 407 1630 542 4 543 (some 542)
-- encoding.0408
#guard encodingLengthMatches 408 1634 544 0 544 (some 543)
-- encoding.0409
#guard encodingLengthMatches 409 1638 545 2 546 (some 545)
-- encoding.0410
#guard encodingLengthMatches 410 1642 546 4 547 (some 546)
-- encoding.0411
#guard encodingLengthMatches 411 1646 548 0 548 (some 547)
-- encoding.0412
#guard encodingLengthMatches 412 1650 549 2 550 (some 549)
-- encoding.0413
#guard encodingLengthMatches 413 1654 550 4 551 (some 550)
-- encoding.0414
#guard encodingLengthMatches 414 1658 552 0 552 (some 551)
-- encoding.0415
#guard encodingLengthMatches 415 1662 553 2 554 (some 553)
-- encoding.0416
#guard encodingLengthMatches 416 1666 554 4 555 (some 554)
-- encoding.0417
#guard encodingLengthMatches 417 1670 556 0 556 (some 555)
-- encoding.0418
#guard encodingLengthMatches 418 1674 557 2 558 (some 557)
-- encoding.0419
#guard encodingLengthMatches 419 1678 558 4 559 (some 558)
-- encoding.0420
#guard encodingLengthMatches 420 1682 560 0 560 (some 559)
-- encoding.0421
#guard encodingLengthMatches 421 1686 561 2 562 (some 561)
-- encoding.0422
#guard encodingLengthMatches 422 1690 562 4 563 (some 562)
-- encoding.0423
#guard encodingLengthMatches 423 1694 564 0 564 (some 563)
-- encoding.0424
#guard encodingLengthMatches 424 1698 565 2 566 (some 565)
-- encoding.0425
#guard encodingLengthMatches 425 1702 566 4 567 (some 566)
-- encoding.0426
#guard encodingLengthMatches 426 1706 568 0 568 (some 567)
-- encoding.0427
#guard encodingLengthMatches 427 1710 569 2 570 (some 569)
-- encoding.0428
#guard encodingLengthMatches 428 1714 570 4 571 (some 570)
-- encoding.0429
#guard encodingLengthMatches 429 1718 572 0 572 (some 571)
-- encoding.0430
#guard encodingLengthMatches 430 1722 573 2 574 (some 573)
-- encoding.0431
#guard encodingLengthMatches 431 1726 574 4 575 (some 574)
-- encoding.0432
#guard encodingLengthMatches 432 1730 576 0 576 (some 575)
-- encoding.0433
#guard encodingLengthMatches 433 1734 577 2 578 (some 577)
-- encoding.0434
#guard encodingLengthMatches 434 1738 578 4 579 (some 578)
-- encoding.0435
#guard encodingLengthMatches 435 1742 580 0 580 (some 579)
-- encoding.0436
#guard encodingLengthMatches 436 1746 581 2 582 (some 581)
-- encoding.0437
#guard encodingLengthMatches 437 1750 582 4 583 (some 582)
-- encoding.0438
#guard encodingLengthMatches 438 1754 584 0 584 (some 583)
-- encoding.0439
#guard encodingLengthMatches 439 1758 585 2 586 (some 585)
-- encoding.0440
#guard encodingLengthMatches 440 1762 586 4 587 (some 586)
-- encoding.0441
#guard encodingLengthMatches 441 1766 588 0 588 (some 587)
-- encoding.0442
#guard encodingLengthMatches 442 1770 589 2 590 (some 589)
-- encoding.0443
#guard encodingLengthMatches 443 1774 590 4 591 (some 590)
-- encoding.0444
#guard encodingLengthMatches 444 1778 592 0 592 (some 591)
-- encoding.0445
#guard encodingLengthMatches 445 1782 593 2 594 (some 593)
-- encoding.0446
#guard encodingLengthMatches 446 1786 594 4 595 (some 594)
-- encoding.0447
#guard encodingLengthMatches 447 1790 596 0 596 (some 595)
-- encoding.0448
#guard encodingLengthMatches 448 1794 597 2 598 (some 597)
-- encoding.0449
#guard encodingLengthMatches 449 1798 598 4 599 (some 598)
-- encoding.0450
#guard encodingLengthMatches 450 1802 600 0 600 (some 599)
-- encoding.0451
#guard encodingLengthMatches 451 1806 601 2 602 (some 601)
-- encoding.0452
#guard encodingLengthMatches 452 1810 602 4 603 (some 602)
-- encoding.0453
#guard encodingLengthMatches 453 1814 604 0 604 (some 603)
-- encoding.0454
#guard encodingLengthMatches 454 1818 605 2 606 (some 605)
-- encoding.0455
#guard encodingLengthMatches 455 1822 606 4 607 (some 606)
-- encoding.0456
#guard encodingLengthMatches 456 1826 608 0 608 (some 607)
-- encoding.0457
#guard encodingLengthMatches 457 1830 609 2 610 (some 609)
-- encoding.0458
#guard encodingLengthMatches 458 1834 610 4 611 (some 610)
-- encoding.0459
#guard encodingLengthMatches 459 1838 612 0 612 (some 611)
-- encoding.0460
#guard encodingLengthMatches 460 1842 613 2 614 (some 613)
-- encoding.0461
#guard encodingLengthMatches 461 1846 614 4 615 (some 614)
-- encoding.0462
#guard encodingLengthMatches 462 1850 616 0 616 (some 615)
-- encoding.0463
#guard encodingLengthMatches 463 1854 617 2 618 (some 617)
-- encoding.0464
#guard encodingLengthMatches 464 1858 618 4 619 (some 618)
-- encoding.0465
#guard encodingLengthMatches 465 1862 620 0 620 (some 619)
-- encoding.0466
#guard encodingLengthMatches 466 1866 621 2 622 (some 621)
-- encoding.0467
#guard encodingLengthMatches 467 1870 622 4 623 (some 622)
-- encoding.0468
#guard encodingLengthMatches 468 1874 624 0 624 (some 623)
-- encoding.0469
#guard encodingLengthMatches 469 1878 625 2 626 (some 625)
-- encoding.0470
#guard encodingLengthMatches 470 1882 626 4 627 (some 626)
-- encoding.0471
#guard encodingLengthMatches 471 1886 628 0 628 (some 627)
-- encoding.0472
#guard encodingLengthMatches 472 1890 629 2 630 (some 629)
-- encoding.0473
#guard encodingLengthMatches 473 1894 630 4 631 (some 630)
-- encoding.0474
#guard encodingLengthMatches 474 1898 632 0 632 (some 631)
-- encoding.0475
#guard encodingLengthMatches 475 1902 633 2 634 (some 633)
-- encoding.0476
#guard encodingLengthMatches 476 1906 634 4 635 (some 634)
-- encoding.0477
#guard encodingLengthMatches 477 1910 636 0 636 (some 635)
-- encoding.0478
#guard encodingLengthMatches 478 1914 637 2 638 (some 637)
-- encoding.0479
#guard encodingLengthMatches 479 1918 638 4 639 (some 638)
-- encoding.0480
#guard encodingLengthMatches 480 1922 640 0 640 (some 639)
-- encoding.0481
#guard encodingLengthMatches 481 1926 641 2 642 (some 641)
-- encoding.0482
#guard encodingLengthMatches 482 1930 642 4 643 (some 642)
-- encoding.0483
#guard encodingLengthMatches 483 1934 644 0 644 (some 643)
-- encoding.0484
#guard encodingLengthMatches 484 1938 645 2 646 (some 645)
-- encoding.0485
#guard encodingLengthMatches 485 1942 646 4 647 (some 646)
-- encoding.0486
#guard encodingLengthMatches 486 1946 648 0 648 (some 647)
-- encoding.0487
#guard encodingLengthMatches 487 1950 649 2 650 (some 649)
-- encoding.0488
#guard encodingLengthMatches 488 1954 650 4 651 (some 650)
-- encoding.0489
#guard encodingLengthMatches 489 1958 652 0 652 (some 651)
-- encoding.0490
#guard encodingLengthMatches 490 1962 653 2 654 (some 653)
-- encoding.0491
#guard encodingLengthMatches 491 1966 654 4 655 (some 654)
-- encoding.0492
#guard encodingLengthMatches 492 1970 656 0 656 (some 655)
-- encoding.0493
#guard encodingLengthMatches 493 1974 657 2 658 (some 657)
-- encoding.0494
#guard encodingLengthMatches 494 1978 658 4 659 (some 658)
-- encoding.0495
#guard encodingLengthMatches 495 1982 660 0 660 (some 659)
-- encoding.0496
#guard encodingLengthMatches 496 1986 661 2 662 (some 661)
-- encoding.0497
#guard encodingLengthMatches 497 1990 662 4 663 (some 662)
-- encoding.0498
#guard encodingLengthMatches 498 1994 664 0 664 (some 663)
-- encoding.0499
#guard encodingLengthMatches 499 1998 665 2 666 (some 665)
-- encoding.0500
#guard encodingLengthMatches 500 2002 666 4 667 (some 666)
-- encoding.0501
#guard encodingLengthMatches 501 2006 668 0 668 (some 667)
-- encoding.0502
#guard encodingLengthMatches 502 2010 669 2 670 (some 669)
-- encoding.0503
#guard encodingLengthMatches 503 2014 670 4 671 (some 670)
-- encoding.0504
#guard encodingLengthMatches 504 2018 672 0 672 (some 671)
-- encoding.0505
#guard encodingLengthMatches 505 2022 673 2 674 (some 673)
-- encoding.0506
#guard encodingLengthMatches 506 2026 674 4 675 (some 674)
-- encoding.0507
#guard encodingLengthMatches 507 2030 676 0 676 (some 675)
-- encoding.0508
#guard encodingLengthMatches 508 2034 677 2 678 (some 677)
-- encoding.0509
#guard encodingLengthMatches 509 2038 678 4 679 (some 678)
-- encoding.0510
#guard encodingLengthMatches 510 2042 680 0 680 (some 679)
-- encoding.0511
#guard encodingLengthMatches 511 2046 681 2 682 (some 681)
-- encoding.0512
#guard encodingLengthMatches 512 2050 682 4 683 (some 682)
-- encoding.0513
#guard encodingLengthMatches 513 2054 684 0 684 (some 683)
-- encoding.0514
#guard encodingLengthMatches 514 2058 685 2 686 (some 685)
-- encoding.0515
#guard encodingLengthMatches 515 2062 686 4 687 (some 686)
-- encoding.0516
#guard encodingLengthMatches 516 2066 688 0 688 (some 687)
-- encoding.0517
#guard encodingLengthMatches 517 2070 689 2 690 (some 689)
-- encoding.0518
#guard encodingLengthMatches 518 2074 690 4 691 (some 690)
-- encoding.0519
#guard encodingLengthMatches 519 2078 692 0 692 (some 691)
-- encoding.0520
#guard encodingLengthMatches 520 2082 693 2 694 (some 693)
-- encoding.0521
#guard encodingLengthMatches 521 2086 694 4 695 (some 694)
-- encoding.0522
#guard encodingLengthMatches 522 2090 696 0 696 (some 695)
-- encoding.0523
#guard encodingLengthMatches 523 2094 697 2 698 (some 697)
-- encoding.0524
#guard encodingLengthMatches 524 2098 698 4 699 (some 698)
-- encoding.0525
#guard encodingLengthMatches 525 2102 700 0 700 (some 699)
-- encoding.0526
#guard encodingLengthMatches 526 2106 701 2 702 (some 701)
-- encoding.0527
#guard encodingLengthMatches 527 2110 702 4 703 (some 702)
-- encoding.0528
#guard encodingLengthMatches 528 2114 704 0 704 (some 703)
-- encoding.0529
#guard encodingLengthMatches 529 2118 705 2 706 (some 705)
-- encoding.0530
#guard encodingLengthMatches 530 2122 706 4 707 (some 706)
-- encoding.0531
#guard encodingLengthMatches 531 2126 708 0 708 (some 707)
-- encoding.0532
#guard encodingLengthMatches 532 2130 709 2 710 (some 709)
-- encoding.0533
#guard encodingLengthMatches 533 2134 710 4 711 (some 710)
-- encoding.0534
#guard encodingLengthMatches 534 2138 712 0 712 (some 711)
-- encoding.0535
#guard encodingLengthMatches 535 2142 713 2 714 (some 713)
-- encoding.0536
#guard encodingLengthMatches 536 2146 714 4 715 (some 714)
-- encoding.0537
#guard encodingLengthMatches 537 2150 716 0 716 (some 715)
-- encoding.0538
#guard encodingLengthMatches 538 2154 717 2 718 (some 717)
-- encoding.0539
#guard encodingLengthMatches 539 2158 718 4 719 (some 718)
-- encoding.0540
#guard encodingLengthMatches 540 2162 720 0 720 (some 719)
-- encoding.0541
#guard encodingLengthMatches 541 2166 721 2 722 (some 721)
-- encoding.0542
#guard encodingLengthMatches 542 2170 722 4 723 (some 722)
-- encoding.0543
#guard encodingLengthMatches 543 2174 724 0 724 (some 723)
-- encoding.0544
#guard encodingLengthMatches 544 2178 725 2 726 (some 725)
-- encoding.0545
#guard encodingLengthMatches 545 2182 726 4 727 (some 726)
-- encoding.0546
#guard encodingLengthMatches 546 2186 728 0 728 (some 727)
-- encoding.0547
#guard encodingLengthMatches 547 2190 729 2 730 (some 729)
-- encoding.0548
#guard encodingLengthMatches 548 2194 730 4 731 (some 730)
-- encoding.0549
#guard encodingLengthMatches 549 2198 732 0 732 (some 731)
-- encoding.0550
#guard encodingLengthMatches 550 2202 733 2 734 (some 733)
-- encoding.0551
#guard encodingLengthMatches 551 2206 734 4 735 (some 734)
-- encoding.0552
#guard encodingLengthMatches 552 2210 736 0 736 (some 735)
-- encoding.0553
#guard encodingLengthMatches 553 2214 737 2 738 (some 737)
-- encoding.0554
#guard encodingLengthMatches 554 2218 738 4 739 (some 738)
-- encoding.0555
#guard encodingLengthMatches 555 2222 740 0 740 (some 739)
-- encoding.0556
#guard encodingLengthMatches 556 2226 741 2 742 (some 741)
-- encoding.0557
#guard encodingLengthMatches 557 2230 742 4 743 (some 742)
-- encoding.0558
#guard encodingLengthMatches 558 2234 744 0 744 (some 743)
-- encoding.0559
#guard encodingLengthMatches 559 2238 745 2 746 (some 745)
-- encoding.0560
#guard encodingLengthMatches 560 2242 746 4 747 (some 746)
-- encoding.0561
#guard encodingLengthMatches 561 2246 748 0 748 (some 747)
-- encoding.0562
#guard encodingLengthMatches 562 2250 749 2 750 (some 749)
-- encoding.0563
#guard encodingLengthMatches 563 2254 750 4 751 (some 750)
-- encoding.0564
#guard encodingLengthMatches 564 2258 752 0 752 (some 751)
-- encoding.0565
#guard encodingLengthMatches 565 2262 753 2 754 (some 753)
-- encoding.0566
#guard encodingLengthMatches 566 2266 754 4 755 (some 754)
-- encoding.0567
#guard encodingLengthMatches 567 2270 756 0 756 (some 755)
-- encoding.0568
#guard encodingLengthMatches 568 2274 757 2 758 (some 757)
-- encoding.0569
#guard encodingLengthMatches 569 2278 758 4 759 (some 758)
-- encoding.0570
#guard encodingLengthMatches 570 2282 760 0 760 (some 759)
-- encoding.0571
#guard encodingLengthMatches 571 2286 761 2 762 (some 761)
-- encoding.0572
#guard encodingLengthMatches 572 2290 762 4 763 (some 762)
-- encoding.0573
#guard encodingLengthMatches 573 2294 764 0 764 (some 763)
-- encoding.0574
#guard encodingLengthMatches 574 2298 765 2 766 (some 765)
-- encoding.0575
#guard encodingLengthMatches 575 2302 766 4 767 (some 766)
-- encoding.0576
#guard encodingLengthMatches 576 2306 768 0 768 (some 767)
-- encoding.0577
#guard encodingLengthMatches 577 2310 769 2 770 (some 769)
-- encoding.0578
#guard encodingLengthMatches 578 2314 770 4 771 (some 770)
-- encoding.0579
#guard encodingLengthMatches 579 2318 772 0 772 (some 771)
-- encoding.0580
#guard encodingLengthMatches 580 2322 773 2 774 (some 773)
-- encoding.0581
#guard encodingLengthMatches 581 2326 774 4 775 (some 774)
-- encoding.0582
#guard encodingLengthMatches 582 2330 776 0 776 (some 775)
-- encoding.0583
#guard encodingLengthMatches 583 2334 777 2 778 (some 777)
-- encoding.0584
#guard encodingLengthMatches 584 2338 778 4 779 (some 778)
-- encoding.0585
#guard encodingLengthMatches 585 2342 780 0 780 (some 779)
-- encoding.0586
#guard encodingLengthMatches 586 2346 781 2 782 (some 781)
-- encoding.0587
#guard encodingLengthMatches 587 2350 782 4 783 (some 782)
-- encoding.0588
#guard encodingLengthMatches 588 2354 784 0 784 (some 783)
-- encoding.0589
#guard encodingLengthMatches 589 2358 785 2 786 (some 785)
-- encoding.0590
#guard encodingLengthMatches 590 2362 786 4 787 (some 786)
-- encoding.0591
#guard encodingLengthMatches 591 2366 788 0 788 (some 787)
-- encoding.0592
#guard encodingLengthMatches 592 2370 789 2 790 (some 789)
-- encoding.0593
#guard encodingLengthMatches 593 2374 790 4 791 (some 790)
-- encoding.0594
#guard encodingLengthMatches 594 2378 792 0 792 (some 791)
-- encoding.0595
#guard encodingLengthMatches 595 2382 793 2 794 (some 793)
-- encoding.0596
#guard encodingLengthMatches 596 2386 794 4 795 (some 794)
-- encoding.0597
#guard encodingLengthMatches 597 2390 796 0 796 (some 795)
-- encoding.0598
#guard encodingLengthMatches 598 2394 797 2 798 (some 797)
-- encoding.0599
#guard encodingLengthMatches 599 2398 798 4 799 (some 798)
-- encoding.0600
#guard encodingLengthMatches 600 2402 800 0 800 (some 799)
-- encoding.0601
#guard encodingLengthMatches 601 2406 801 2 802 (some 801)
-- encoding.0602
#guard encodingLengthMatches 602 2410 802 4 803 (some 802)
-- encoding.0603
#guard encodingLengthMatches 603 2414 804 0 804 (some 803)
-- encoding.0604
#guard encodingLengthMatches 604 2418 805 2 806 (some 805)
-- encoding.0605
#guard encodingLengthMatches 605 2422 806 4 807 (some 806)
-- encoding.0606
#guard encodingLengthMatches 606 2426 808 0 808 (some 807)
-- encoding.0607
#guard encodingLengthMatches 607 2430 809 2 810 (some 809)
-- encoding.0608
#guard encodingLengthMatches 608 2434 810 4 811 (some 810)
-- encoding.0609
#guard encodingLengthMatches 609 2438 812 0 812 (some 811)
-- encoding.0610
#guard encodingLengthMatches 610 2442 813 2 814 (some 813)
-- encoding.0611
#guard encodingLengthMatches 611 2446 814 4 815 (some 814)
-- encoding.0612
#guard encodingLengthMatches 612 2450 816 0 816 (some 815)
-- encoding.0613
#guard encodingLengthMatches 613 2454 817 2 818 (some 817)
-- encoding.0614
#guard encodingLengthMatches 614 2458 818 4 819 (some 818)
-- encoding.0615
#guard encodingLengthMatches 615 2462 820 0 820 (some 819)
-- encoding.0616
#guard encodingLengthMatches 616 2466 821 2 822 (some 821)
-- encoding.0617
#guard encodingLengthMatches 617 2470 822 4 823 (some 822)
-- encoding.0618
#guard encodingLengthMatches 618 2474 824 0 824 (some 823)
-- encoding.0619
#guard encodingLengthMatches 619 2478 825 2 826 (some 825)
-- encoding.0620
#guard encodingLengthMatches 620 2482 826 4 827 (some 826)
-- encoding.0621
#guard encodingLengthMatches 621 2486 828 0 828 (some 827)
-- encoding.0622
#guard encodingLengthMatches 622 2490 829 2 830 (some 829)
-- encoding.0623
#guard encodingLengthMatches 623 2494 830 4 831 (some 830)
-- encoding.0624
#guard encodingLengthMatches 624 2498 832 0 832 (some 831)
-- encoding.0625
#guard encodingLengthMatches 625 2502 833 2 834 (some 833)
-- encoding.0626
#guard encodingLengthMatches 626 2506 834 4 835 (some 834)
-- encoding.0627
#guard encodingLengthMatches 627 2510 836 0 836 (some 835)
-- encoding.0628
#guard encodingLengthMatches 628 2514 837 2 838 (some 837)
-- encoding.0629
#guard encodingLengthMatches 629 2518 838 4 839 (some 838)
-- encoding.0630
#guard encodingLengthMatches 630 2522 840 0 840 (some 839)
-- encoding.0631
#guard encodingLengthMatches 631 2526 841 2 842 (some 841)
-- encoding.0632
#guard encodingLengthMatches 632 2530 842 4 843 (some 842)
-- encoding.0633
#guard encodingLengthMatches 633 2534 844 0 844 (some 843)
-- encoding.0634
#guard encodingLengthMatches 634 2538 845 2 846 (some 845)
-- encoding.0635
#guard encodingLengthMatches 635 2542 846 4 847 (some 846)
-- encoding.0636
#guard encodingLengthMatches 636 2546 848 0 848 (some 847)
-- encoding.0637
#guard encodingLengthMatches 637 2550 849 2 850 (some 849)
-- encoding.0638
#guard encodingLengthMatches 638 2554 850 4 851 (some 850)
-- encoding.0639
#guard encodingLengthMatches 639 2558 852 0 852 (some 851)
-- encoding.0640
#guard encodingLengthMatches 640 2562 853 2 854 (some 853)
-- encoding.0641
#guard encodingLengthMatches 641 2566 854 4 855 (some 854)
-- encoding.0642
#guard encodingLengthMatches 642 2570 856 0 856 (some 855)
-- encoding.0643
#guard encodingLengthMatches 643 2574 857 2 858 (some 857)
-- encoding.0644
#guard encodingLengthMatches 644 2578 858 4 859 (some 858)
-- encoding.0645
#guard encodingLengthMatches 645 2582 860 0 860 (some 859)
-- encoding.0646
#guard encodingLengthMatches 646 2586 861 2 862 (some 861)
-- encoding.0647
#guard encodingLengthMatches 647 2590 862 4 863 (some 862)
-- encoding.0648
#guard encodingLengthMatches 648 2594 864 0 864 (some 863)
-- encoding.0649
#guard encodingLengthMatches 649 2598 865 2 866 (some 865)
-- encoding.0650
#guard encodingLengthMatches 650 2602 866 4 867 (some 866)
-- encoding.0651
#guard encodingLengthMatches 651 2606 868 0 868 (some 867)
-- encoding.0652
#guard encodingLengthMatches 652 2610 869 2 870 (some 869)
-- encoding.0653
#guard encodingLengthMatches 653 2614 870 4 871 (some 870)
-- encoding.0654
#guard encodingLengthMatches 654 2618 872 0 872 (some 871)
-- encoding.0655
#guard encodingLengthMatches 655 2622 873 2 874 (some 873)
-- encoding.0656
#guard encodingLengthMatches 656 2626 874 4 875 (some 874)
-- encoding.0657
#guard encodingLengthMatches 657 2630 876 0 876 (some 875)
-- encoding.0658
#guard encodingLengthMatches 658 2634 877 2 878 (some 877)
-- encoding.0659
#guard encodingLengthMatches 659 2638 878 4 879 (some 878)
-- encoding.0660
#guard encodingLengthMatches 660 2642 880 0 880 (some 879)
-- encoding.0661
#guard encodingLengthMatches 661 2646 881 2 882 (some 881)
-- encoding.0662
#guard encodingLengthMatches 662 2650 882 4 883 (some 882)
-- encoding.0663
#guard encodingLengthMatches 663 2654 884 0 884 (some 883)
-- encoding.0664
#guard encodingLengthMatches 664 2658 885 2 886 (some 885)
-- encoding.0665
#guard encodingLengthMatches 665 2662 886 4 887 (some 886)
-- encoding.0666
#guard encodingLengthMatches 666 2666 888 0 888 (some 887)
-- encoding.0667
#guard encodingLengthMatches 667 2670 889 2 890 (some 889)
-- encoding.0668
#guard encodingLengthMatches 668 2674 890 4 891 (some 890)
-- encoding.0669
#guard encodingLengthMatches 669 2678 892 0 892 (some 891)
-- encoding.0670
#guard encodingLengthMatches 670 2682 893 2 894 (some 893)
-- encoding.0671
#guard encodingLengthMatches 671 2686 894 4 895 (some 894)
-- encoding.0672
#guard encodingLengthMatches 672 2690 896 0 896 (some 895)
-- encoding.0673
#guard encodingLengthMatches 673 2694 897 2 898 (some 897)
-- encoding.0674
#guard encodingLengthMatches 674 2698 898 4 899 (some 898)
-- encoding.0675
#guard encodingLengthMatches 675 2702 900 0 900 (some 899)
-- encoding.0676
#guard encodingLengthMatches 676 2706 901 2 902 (some 901)
-- encoding.0677
#guard encodingLengthMatches 677 2710 902 4 903 (some 902)
-- encoding.0678
#guard encodingLengthMatches 678 2714 904 0 904 (some 903)
-- encoding.0679
#guard encodingLengthMatches 679 2718 905 2 906 (some 905)
-- encoding.0680
#guard encodingLengthMatches 680 2722 906 4 907 (some 906)
-- encoding.0681
#guard encodingLengthMatches 681 2726 908 0 908 (some 907)
-- encoding.0682
#guard encodingLengthMatches 682 2730 909 2 910 (some 909)
-- encoding.0683
#guard encodingLengthMatches 683 2734 910 4 911 (some 910)
-- encoding.0684
#guard encodingLengthMatches 684 2738 912 0 912 (some 911)
-- encoding.0685
#guard encodingLengthMatches 685 2742 913 2 914 (some 913)
-- encoding.0686
#guard encodingLengthMatches 686 2746 914 4 915 (some 914)
-- encoding.0687
#guard encodingLengthMatches 687 2750 916 0 916 (some 915)
-- encoding.0688
#guard encodingLengthMatches 688 2754 917 2 918 (some 917)
-- encoding.0689
#guard encodingLengthMatches 689 2758 918 4 919 (some 918)
-- encoding.0690
#guard encodingLengthMatches 690 2762 920 0 920 (some 919)
-- encoding.0691
#guard encodingLengthMatches 691 2766 921 2 922 (some 921)
-- encoding.0692
#guard encodingLengthMatches 692 2770 922 4 923 (some 922)
-- encoding.0693
#guard encodingLengthMatches 693 2774 924 0 924 (some 923)
-- encoding.0694
#guard encodingLengthMatches 694 2778 925 2 926 (some 925)
-- encoding.0695
#guard encodingLengthMatches 695 2782 926 4 927 (some 926)
-- encoding.0696
#guard encodingLengthMatches 696 2786 928 0 928 (some 927)
-- encoding.0697
#guard encodingLengthMatches 697 2790 929 2 930 (some 929)
-- encoding.0698
#guard encodingLengthMatches 698 2794 930 4 931 (some 930)
-- encoding.0699
#guard encodingLengthMatches 699 2798 932 0 932 (some 931)
-- encoding.0700
#guard encodingLengthMatches 700 2802 933 2 934 (some 933)
-- encoding.0701
#guard encodingLengthMatches 701 2806 934 4 935 (some 934)
-- encoding.0702
#guard encodingLengthMatches 702 2810 936 0 936 (some 935)
-- encoding.0703
#guard encodingLengthMatches 703 2814 937 2 938 (some 937)
-- encoding.0704
#guard encodingLengthMatches 704 2818 938 4 939 (some 938)
-- encoding.0705
#guard encodingLengthMatches 705 2822 940 0 940 (some 939)
-- encoding.0706
#guard encodingLengthMatches 706 2826 941 2 942 (some 941)
-- encoding.0707
#guard encodingLengthMatches 707 2830 942 4 943 (some 942)
-- encoding.0708
#guard encodingLengthMatches 708 2834 944 0 944 (some 943)
-- encoding.0709
#guard encodingLengthMatches 709 2838 945 2 946 (some 945)
-- encoding.0710
#guard encodingLengthMatches 710 2842 946 4 947 (some 946)
-- encoding.0711
#guard encodingLengthMatches 711 2846 948 0 948 (some 947)
-- encoding.0712
#guard encodingLengthMatches 712 2850 949 2 950 (some 949)
-- encoding.0713
#guard encodingLengthMatches 713 2854 950 4 951 (some 950)
-- encoding.0714
#guard encodingLengthMatches 714 2858 952 0 952 (some 951)
-- encoding.0715
#guard encodingLengthMatches 715 2862 953 2 954 (some 953)
-- encoding.0716
#guard encodingLengthMatches 716 2866 954 4 955 (some 954)
-- encoding.0717
#guard encodingLengthMatches 717 2870 956 0 956 (some 955)
-- encoding.0718
#guard encodingLengthMatches 718 2874 957 2 958 (some 957)
-- encoding.0719
#guard encodingLengthMatches 719 2878 958 4 959 (some 958)
-- encoding.0720
#guard encodingLengthMatches 720 2882 960 0 960 (some 959)
-- encoding.0721
#guard encodingLengthMatches 721 2886 961 2 962 (some 961)
-- encoding.0722
#guard encodingLengthMatches 722 2890 962 4 963 (some 962)
-- encoding.0723
#guard encodingLengthMatches 723 2894 964 0 964 (some 963)
-- encoding.0724
#guard encodingLengthMatches 724 2898 965 2 966 (some 965)
-- encoding.0725
#guard encodingLengthMatches 725 2902 966 4 967 (some 966)
-- encoding.0726
#guard encodingLengthMatches 726 2906 968 0 968 (some 967)
-- encoding.0727
#guard encodingLengthMatches 727 2910 969 2 970 (some 969)
-- encoding.0728
#guard encodingLengthMatches 728 2914 970 4 971 (some 970)
-- encoding.0729
#guard encodingLengthMatches 729 2918 972 0 972 (some 971)
-- encoding.0730
#guard encodingLengthMatches 730 2922 973 2 974 (some 973)
-- encoding.0731
#guard encodingLengthMatches 731 2926 974 4 975 (some 974)
-- encoding.0732
#guard encodingLengthMatches 732 2930 976 0 976 (some 975)
-- encoding.0733
#guard encodingLengthMatches 733 2934 977 2 978 (some 977)
-- encoding.0734
#guard encodingLengthMatches 734 2938 978 4 979 (some 978)
-- encoding.0735
#guard encodingLengthMatches 735 2942 980 0 980 (some 979)
-- encoding.0736
#guard encodingLengthMatches 736 2946 981 2 982 (some 981)
-- encoding.0737
#guard encodingLengthMatches 737 2950 982 4 983 (some 982)
-- encoding.0738
#guard encodingLengthMatches 738 2954 984 0 984 (some 983)
-- encoding.0739
#guard encodingLengthMatches 739 2958 985 2 986 (some 985)
-- encoding.0740
#guard encodingLengthMatches 740 2962 986 4 987 (some 986)
-- encoding.0741
#guard encodingLengthMatches 741 2966 988 0 988 (some 987)
-- encoding.0742
#guard encodingLengthMatches 742 2970 989 2 990 (some 989)
-- encoding.0743
#guard encodingLengthMatches 743 2974 990 4 991 (some 990)
-- encoding.0744
#guard encodingLengthMatches 744 2978 992 0 992 (some 991)
-- encoding.0745
#guard encodingLengthMatches 745 2982 993 2 994 (some 993)
-- encoding.0746
#guard encodingLengthMatches 746 2986 994 4 995 (some 994)
-- encoding.0747
#guard encodingLengthMatches 747 2990 996 0 996 (some 995)
-- encoding.0748
#guard encodingLengthMatches 748 2994 997 2 998 (some 997)
-- encoding.0749
#guard encodingLengthMatches 749 2998 998 4 999 (some 998)
-- encoding.0750
#guard encodingLengthMatches 750 3002 1000 0 1000 (some 999)
-- encoding.0751
#guard encodingLengthMatches 751 3006 1001 2 1002 (some 1001)
-- encoding.0752
#guard encodingLengthMatches 752 3010 1002 4 1003 (some 1002)
-- encoding.0753
#guard encodingLengthMatches 753 3014 1004 0 1004 (some 1003)
-- encoding.0754
#guard encodingLengthMatches 754 3018 1005 2 1006 (some 1005)
-- encoding.0755
#guard encodingLengthMatches 755 3022 1006 4 1007 (some 1006)
-- encoding.0756
#guard encodingLengthMatches 756 3026 1008 0 1008 (some 1007)
-- encoding.0757
#guard encodingLengthMatches 757 3030 1009 2 1010 (some 1009)
-- encoding.0758
#guard encodingLengthMatches 758 3034 1010 4 1011 (some 1010)
-- encoding.0759
#guard encodingLengthMatches 759 3038 1012 0 1012 (some 1011)
-- encoding.0760
#guard encodingLengthMatches 760 3042 1013 2 1014 (some 1013)
-- encoding.0761
#guard encodingLengthMatches 761 3046 1014 4 1015 (some 1014)
-- encoding.0762
#guard encodingLengthMatches 762 3050 1016 0 1016 (some 1015)
-- encoding.0763
#guard encodingLengthMatches 763 3054 1017 2 1018 (some 1017)
-- encoding.0764
#guard encodingLengthMatches 764 3058 1018 4 1019 (some 1018)
-- encoding.0765
#guard encodingLengthMatches 765 3062 1020 0 1020 (some 1019)
-- encoding.0766
#guard encodingLengthMatches 766 3066 1021 2 1022 (some 1021)
-- encoding.0767
#guard encodingLengthMatches 767 3070 1022 4 1023 (some 1022)
-- encoding.0768
#guard encodingLengthMatches 768 3074 1024 0 1024 (some 1023)
-- encoding.0769
#guard encodingLengthMatches 769 3078 1025 2 1026 (some 1025)
-- encoding.0770
#guard encodingLengthMatches 770 3082 1026 4 1027 (some 1026)
-- encoding.0771
#guard encodingLengthMatches 771 3086 1028 0 1028 (some 1027)
-- encoding.0772
#guard encodingLengthMatches 772 3090 1029 2 1030 (some 1029)
-- encoding.0773
#guard encodingLengthMatches 773 3094 1030 4 1031 (some 1030)
-- encoding.0774
#guard encodingLengthMatches 774 3098 1032 0 1032 (some 1031)
-- encoding.0775
#guard encodingLengthMatches 775 3102 1033 2 1034 (some 1033)
-- encoding.0776
#guard encodingLengthMatches 776 3106 1034 4 1035 (some 1034)
-- encoding.0777
#guard encodingLengthMatches 777 3110 1036 0 1036 (some 1035)
-- encoding.0778
#guard encodingLengthMatches 778 3114 1037 2 1038 (some 1037)
-- encoding.0779
#guard encodingLengthMatches 779 3118 1038 4 1039 (some 1038)
-- encoding.0780
#guard encodingLengthMatches 780 3122 1040 0 1040 (some 1039)
-- encoding.0781
#guard encodingLengthMatches 781 3126 1041 2 1042 (some 1041)
-- encoding.0782
#guard encodingLengthMatches 782 3130 1042 4 1043 (some 1042)
-- encoding.0783
#guard encodingLengthMatches 783 3134 1044 0 1044 (some 1043)
-- encoding.0784
#guard encodingLengthMatches 784 3138 1045 2 1046 (some 1045)
-- encoding.0785
#guard encodingLengthMatches 785 3142 1046 4 1047 (some 1046)
-- encoding.0786
#guard encodingLengthMatches 786 3146 1048 0 1048 (some 1047)
-- encoding.0787
#guard encodingLengthMatches 787 3150 1049 2 1050 (some 1049)
-- encoding.0788
#guard encodingLengthMatches 788 3154 1050 4 1051 (some 1050)
-- encoding.0789
#guard encodingLengthMatches 789 3158 1052 0 1052 (some 1051)
-- encoding.0790
#guard encodingLengthMatches 790 3162 1053 2 1054 (some 1053)
-- encoding.0791
#guard encodingLengthMatches 791 3166 1054 4 1055 (some 1054)
-- encoding.0792
#guard encodingLengthMatches 792 3170 1056 0 1056 (some 1055)
-- encoding.0793
#guard encodingLengthMatches 793 3174 1057 2 1058 (some 1057)
-- encoding.0794
#guard encodingLengthMatches 794 3178 1058 4 1059 (some 1058)
-- encoding.0795
#guard encodingLengthMatches 795 3182 1060 0 1060 (some 1059)
-- encoding.0796
#guard encodingLengthMatches 796 3186 1061 2 1062 (some 1061)
-- encoding.0797
#guard encodingLengthMatches 797 3190 1062 4 1063 (some 1062)
-- encoding.0798
#guard encodingLengthMatches 798 3194 1064 0 1064 (some 1063)
-- encoding.0799
#guard encodingLengthMatches 799 3198 1065 2 1066 (some 1065)
-- encoding.0800
#guard encodingLengthMatches 800 3202 1066 4 1067 (some 1066)
-- encoding.0801
#guard encodingLengthMatches 801 3206 1068 0 1068 (some 1067)
-- encoding.0802
#guard encodingLengthMatches 802 3210 1069 2 1070 (some 1069)
-- encoding.0803
#guard encodingLengthMatches 803 3214 1070 4 1071 (some 1070)
-- encoding.0804
#guard encodingLengthMatches 804 3218 1072 0 1072 (some 1071)
-- encoding.0805
#guard encodingLengthMatches 805 3222 1073 2 1074 (some 1073)
-- encoding.0806
#guard encodingLengthMatches 806 3226 1074 4 1075 (some 1074)
-- encoding.0807
#guard encodingLengthMatches 807 3230 1076 0 1076 (some 1075)
-- encoding.0808
#guard encodingLengthMatches 808 3234 1077 2 1078 (some 1077)
-- encoding.0809
#guard encodingLengthMatches 809 3238 1078 4 1079 (some 1078)
-- encoding.0810
#guard encodingLengthMatches 810 3242 1080 0 1080 (some 1079)
-- encoding.0811
#guard encodingLengthMatches 811 3246 1081 2 1082 (some 1081)
-- encoding.0812
#guard encodingLengthMatches 812 3250 1082 4 1083 (some 1082)
-- encoding.0813
#guard encodingLengthMatches 813 3254 1084 0 1084 (some 1083)
-- encoding.0814
#guard encodingLengthMatches 814 3258 1085 2 1086 (some 1085)
-- encoding.0815
#guard encodingLengthMatches 815 3262 1086 4 1087 (some 1086)
-- encoding.0816
#guard encodingLengthMatches 816 3266 1088 0 1088 (some 1087)
-- encoding.0817
#guard encodingLengthMatches 817 3270 1089 2 1090 (some 1089)
-- encoding.0818
#guard encodingLengthMatches 818 3274 1090 4 1091 (some 1090)
-- encoding.0819
#guard encodingLengthMatches 819 3278 1092 0 1092 (some 1091)
-- encoding.0820
#guard encodingLengthMatches 820 3282 1093 2 1094 (some 1093)
-- encoding.0821
#guard encodingLengthMatches 821 3286 1094 4 1095 (some 1094)
-- encoding.0822
#guard encodingLengthMatches 822 3290 1096 0 1096 (some 1095)
-- encoding.0823
#guard encodingLengthMatches 823 3294 1097 2 1098 (some 1097)
-- encoding.0824
#guard encodingLengthMatches 824 3298 1098 4 1099 (some 1098)
-- encoding.0825
#guard encodingLengthMatches 825 3302 1100 0 1100 (some 1099)
-- encoding.0826
#guard encodingLengthMatches 826 3306 1101 2 1102 (some 1101)
-- encoding.0827
#guard encodingLengthMatches 827 3310 1102 4 1103 (some 1102)
-- encoding.0828
#guard encodingLengthMatches 828 3314 1104 0 1104 (some 1103)
-- encoding.0829
#guard encodingLengthMatches 829 3318 1105 2 1106 (some 1105)
-- encoding.0830
#guard encodingLengthMatches 830 3322 1106 4 1107 (some 1106)
-- encoding.0831
#guard encodingLengthMatches 831 3326 1108 0 1108 (some 1107)
-- encoding.0832
#guard encodingLengthMatches 832 3330 1109 2 1110 (some 1109)
-- encoding.0833
#guard encodingLengthMatches 833 3334 1110 4 1111 (some 1110)
-- encoding.0834
#guard encodingLengthMatches 834 3338 1112 0 1112 (some 1111)
-- encoding.0835
#guard encodingLengthMatches 835 3342 1113 2 1114 (some 1113)
-- encoding.0836
#guard encodingLengthMatches 836 3346 1114 4 1115 (some 1114)
-- encoding.0837
#guard encodingLengthMatches 837 3350 1116 0 1116 (some 1115)
-- encoding.0838
#guard encodingLengthMatches 838 3354 1117 2 1118 (some 1117)
-- encoding.0839
#guard encodingLengthMatches 839 3358 1118 4 1119 (some 1118)
-- encoding.0840
#guard encodingLengthMatches 840 3362 1120 0 1120 (some 1119)
-- encoding.0841
#guard encodingLengthMatches 841 3366 1121 2 1122 (some 1121)
-- encoding.0842
#guard encodingLengthMatches 842 3370 1122 4 1123 (some 1122)
-- encoding.0843
#guard encodingLengthMatches 843 3374 1124 0 1124 (some 1123)
-- encoding.0844
#guard encodingLengthMatches 844 3378 1125 2 1126 (some 1125)
-- encoding.0845
#guard encodingLengthMatches 845 3382 1126 4 1127 (some 1126)
-- encoding.0846
#guard encodingLengthMatches 846 3386 1128 0 1128 (some 1127)
-- encoding.0847
#guard encodingLengthMatches 847 3390 1129 2 1130 (some 1129)
-- encoding.0848
#guard encodingLengthMatches 848 3394 1130 4 1131 (some 1130)
-- encoding.0849
#guard encodingLengthMatches 849 3398 1132 0 1132 (some 1131)
-- encoding.0850
#guard encodingLengthMatches 850 3402 1133 2 1134 (some 1133)
-- encoding.0851
#guard encodingLengthMatches 851 3406 1134 4 1135 (some 1134)
-- encoding.0852
#guard encodingLengthMatches 852 3410 1136 0 1136 (some 1135)
-- encoding.0853
#guard encodingLengthMatches 853 3414 1137 2 1138 (some 1137)
-- encoding.0854
#guard encodingLengthMatches 854 3418 1138 4 1139 (some 1138)
-- encoding.0855
#guard encodingLengthMatches 855 3422 1140 0 1140 (some 1139)
-- encoding.0856
#guard encodingLengthMatches 856 3426 1141 2 1142 (some 1141)
-- encoding.0857
#guard encodingLengthMatches 857 3430 1142 4 1143 (some 1142)
-- encoding.0858
#guard encodingLengthMatches 858 3434 1144 0 1144 (some 1143)
-- encoding.0859
#guard encodingLengthMatches 859 3438 1145 2 1146 (some 1145)
-- encoding.0860
#guard encodingLengthMatches 860 3442 1146 4 1147 (some 1146)
-- encoding.0861
#guard encodingLengthMatches 861 3446 1148 0 1148 (some 1147)
-- encoding.0862
#guard encodingLengthMatches 862 3450 1149 2 1150 (some 1149)
-- encoding.0863
#guard encodingLengthMatches 863 3454 1150 4 1151 (some 1150)
-- encoding.0864
#guard encodingLengthMatches 864 3458 1152 0 1152 (some 1151)
-- encoding.0865
#guard encodingLengthMatches 865 3462 1153 2 1154 (some 1153)
-- encoding.0866
#guard encodingLengthMatches 866 3466 1154 4 1155 (some 1154)
-- encoding.0867
#guard encodingLengthMatches 867 3470 1156 0 1156 (some 1155)
-- encoding.0868
#guard encodingLengthMatches 868 3474 1157 2 1158 (some 1157)
-- encoding.0869
#guard encodingLengthMatches 869 3478 1158 4 1159 (some 1158)
-- encoding.0870
#guard encodingLengthMatches 870 3482 1160 0 1160 (some 1159)
-- encoding.0871
#guard encodingLengthMatches 871 3486 1161 2 1162 (some 1161)
-- encoding.0872
#guard encodingLengthMatches 872 3490 1162 4 1163 (some 1162)
-- encoding.0873
#guard encodingLengthMatches 873 3494 1164 0 1164 (some 1163)
-- encoding.0874
#guard encodingLengthMatches 874 3498 1165 2 1166 (some 1165)
-- encoding.0875
#guard encodingLengthMatches 875 3502 1166 4 1167 (some 1166)
-- encoding.0876
#guard encodingLengthMatches 876 3506 1168 0 1168 (some 1167)
-- encoding.0877
#guard encodingLengthMatches 877 3510 1169 2 1170 (some 1169)
-- encoding.0878
#guard encodingLengthMatches 878 3514 1170 4 1171 (some 1170)
-- encoding.0879
#guard encodingLengthMatches 879 3518 1172 0 1172 (some 1171)
-- encoding.0880
#guard encodingLengthMatches 880 3522 1173 2 1174 (some 1173)
-- encoding.0881
#guard encodingLengthMatches 881 3526 1174 4 1175 (some 1174)
-- encoding.0882
#guard encodingLengthMatches 882 3530 1176 0 1176 (some 1175)
-- encoding.0883
#guard encodingLengthMatches 883 3534 1177 2 1178 (some 1177)
-- encoding.0884
#guard encodingLengthMatches 884 3538 1178 4 1179 (some 1178)
-- encoding.0885
#guard encodingLengthMatches 885 3542 1180 0 1180 (some 1179)
-- encoding.0886
#guard encodingLengthMatches 886 3546 1181 2 1182 (some 1181)
-- encoding.0887
#guard encodingLengthMatches 887 3550 1182 4 1183 (some 1182)
-- encoding.0888
#guard encodingLengthMatches 888 3554 1184 0 1184 (some 1183)
-- encoding.0889
#guard encodingLengthMatches 889 3558 1185 2 1186 (some 1185)
-- encoding.0890
#guard encodingLengthMatches 890 3562 1186 4 1187 (some 1186)
-- encoding.0891
#guard encodingLengthMatches 891 3566 1188 0 1188 (some 1187)
-- encoding.0892
#guard encodingLengthMatches 892 3570 1189 2 1190 (some 1189)
-- encoding.0893
#guard encodingLengthMatches 893 3574 1190 4 1191 (some 1190)
-- encoding.0894
#guard encodingLengthMatches 894 3578 1192 0 1192 (some 1191)
-- encoding.0895
#guard encodingLengthMatches 895 3582 1193 2 1194 (some 1193)
-- encoding.0896
#guard encodingLengthMatches 896 3586 1194 4 1195 (some 1194)
-- encoding.0897
#guard encodingLengthMatches 897 3590 1196 0 1196 (some 1195)
-- encoding.0898
#guard encodingLengthMatches 898 3594 1197 2 1198 (some 1197)
-- encoding.0899
#guard encodingLengthMatches 899 3598 1198 4 1199 (some 1198)
-- encoding.0900
#guard encodingLengthMatches 900 3602 1200 0 1200 (some 1199)
-- encoding.0901
#guard encodingLengthMatches 901 3606 1201 2 1202 (some 1201)
-- encoding.0902
#guard encodingLengthMatches 902 3610 1202 4 1203 (some 1202)
-- encoding.0903
#guard encodingLengthMatches 903 3614 1204 0 1204 (some 1203)
-- encoding.0904
#guard encodingLengthMatches 904 3618 1205 2 1206 (some 1205)
-- encoding.0905
#guard encodingLengthMatches 905 3622 1206 4 1207 (some 1206)
-- encoding.0906
#guard encodingLengthMatches 906 3626 1208 0 1208 (some 1207)
-- encoding.0907
#guard encodingLengthMatches 907 3630 1209 2 1210 (some 1209)
-- encoding.0908
#guard encodingLengthMatches 908 3634 1210 4 1211 (some 1210)
-- encoding.0909
#guard encodingLengthMatches 909 3638 1212 0 1212 (some 1211)
-- encoding.0910
#guard encodingLengthMatches 910 3642 1213 2 1214 (some 1213)
-- encoding.0911
#guard encodingLengthMatches 911 3646 1214 4 1215 (some 1214)
-- encoding.0912
#guard encodingLengthMatches 912 3650 1216 0 1216 (some 1215)
-- encoding.0913
#guard encodingLengthMatches 913 3654 1217 2 1218 (some 1217)
-- encoding.0914
#guard encodingLengthMatches 914 3658 1218 4 1219 (some 1218)
-- encoding.0915
#guard encodingLengthMatches 915 3662 1220 0 1220 (some 1219)
-- encoding.0916
#guard encodingLengthMatches 916 3666 1221 2 1222 (some 1221)
-- encoding.0917
#guard encodingLengthMatches 917 3670 1222 4 1223 (some 1222)
-- encoding.0918
#guard encodingLengthMatches 918 3674 1224 0 1224 (some 1223)
-- encoding.0919
#guard encodingLengthMatches 919 3678 1225 2 1226 (some 1225)
-- encoding.0920
#guard encodingLengthMatches 920 3682 1226 4 1227 (some 1226)
-- encoding.0921
#guard encodingLengthMatches 921 3686 1228 0 1228 (some 1227)
-- encoding.0922
#guard encodingLengthMatches 922 3690 1229 2 1230 (some 1229)
-- encoding.0923
#guard encodingLengthMatches 923 3694 1230 4 1231 (some 1230)
-- encoding.0924
#guard encodingLengthMatches 924 3698 1232 0 1232 (some 1231)
-- encoding.0925
#guard encodingLengthMatches 925 3702 1233 2 1234 (some 1233)
-- encoding.0926
#guard encodingLengthMatches 926 3706 1234 4 1235 (some 1234)
-- encoding.0927
#guard encodingLengthMatches 927 3710 1236 0 1236 (some 1235)
-- encoding.0928
#guard encodingLengthMatches 928 3714 1237 2 1238 (some 1237)
-- encoding.0929
#guard encodingLengthMatches 929 3718 1238 4 1239 (some 1238)
-- encoding.0930
#guard encodingLengthMatches 930 3722 1240 0 1240 (some 1239)
-- encoding.0931
#guard encodingLengthMatches 931 3726 1241 2 1242 (some 1241)
-- encoding.0932
#guard encodingLengthMatches 932 3730 1242 4 1243 (some 1242)
-- encoding.0933
#guard encodingLengthMatches 933 3734 1244 0 1244 (some 1243)
-- encoding.0934
#guard encodingLengthMatches 934 3738 1245 2 1246 (some 1245)
-- encoding.0935
#guard encodingLengthMatches 935 3742 1246 4 1247 (some 1246)
-- encoding.0936
#guard encodingLengthMatches 936 3746 1248 0 1248 (some 1247)
-- encoding.0937
#guard encodingLengthMatches 937 3750 1249 2 1250 (some 1249)
-- encoding.0938
#guard encodingLengthMatches 938 3754 1250 4 1251 (some 1250)
-- encoding.0939
#guard encodingLengthMatches 939 3758 1252 0 1252 (some 1251)
-- encoding.0940
#guard encodingLengthMatches 940 3762 1253 2 1254 (some 1253)
-- encoding.0941
#guard encodingLengthMatches 941 3766 1254 4 1255 (some 1254)
-- encoding.0942
#guard encodingLengthMatches 942 3770 1256 0 1256 (some 1255)
-- encoding.0943
#guard encodingLengthMatches 943 3774 1257 2 1258 (some 1257)
-- encoding.0944
#guard encodingLengthMatches 944 3778 1258 4 1259 (some 1258)
-- encoding.0945
#guard encodingLengthMatches 945 3782 1260 0 1260 (some 1259)
-- encoding.0946
#guard encodingLengthMatches 946 3786 1261 2 1262 (some 1261)
-- encoding.0947
#guard encodingLengthMatches 947 3790 1262 4 1263 (some 1262)
-- encoding.0948
#guard encodingLengthMatches 948 3794 1264 0 1264 (some 1263)
-- encoding.0949
#guard encodingLengthMatches 949 3798 1265 2 1266 (some 1265)
-- encoding.0950
#guard encodingLengthMatches 950 3802 1266 4 1267 (some 1266)
-- encoding.0951
#guard encodingLengthMatches 951 3806 1268 0 1268 (some 1267)
-- encoding.0952
#guard encodingLengthMatches 952 3810 1269 2 1270 (some 1269)
-- encoding.0953
#guard encodingLengthMatches 953 3814 1270 4 1271 (some 1270)
-- encoding.0954
#guard encodingLengthMatches 954 3818 1272 0 1272 (some 1271)
-- encoding.0955
#guard encodingLengthMatches 955 3822 1273 2 1274 (some 1273)
-- encoding.0956
#guard encodingLengthMatches 956 3826 1274 4 1275 (some 1274)
-- encoding.0957
#guard encodingLengthMatches 957 3830 1276 0 1276 (some 1275)
-- encoding.0958
#guard encodingLengthMatches 958 3834 1277 2 1278 (some 1277)
-- encoding.0959
#guard encodingLengthMatches 959 3838 1278 4 1279 (some 1278)
-- encoding.0960
#guard encodingLengthMatches 960 3842 1280 0 1280 (some 1279)
-- encoding.0961
#guard encodingLengthMatches 961 3846 1281 2 1282 (some 1281)
-- encoding.0962
#guard encodingLengthMatches 962 3850 1282 4 1283 (some 1282)
-- encoding.0963
#guard encodingLengthMatches 963 3854 1284 0 1284 (some 1283)
-- encoding.0964
#guard encodingLengthMatches 964 3858 1285 2 1286 (some 1285)
-- encoding.0965
#guard encodingLengthMatches 965 3862 1286 4 1287 (some 1286)
-- encoding.0966
#guard encodingLengthMatches 966 3866 1288 0 1288 (some 1287)
-- encoding.0967
#guard encodingLengthMatches 967 3870 1289 2 1290 (some 1289)
-- encoding.0968
#guard encodingLengthMatches 968 3874 1290 4 1291 (some 1290)
-- encoding.0969
#guard encodingLengthMatches 969 3878 1292 0 1292 (some 1291)
-- encoding.0970
#guard encodingLengthMatches 970 3882 1293 2 1294 (some 1293)
-- encoding.0971
#guard encodingLengthMatches 971 3886 1294 4 1295 (some 1294)
-- encoding.0972
#guard encodingLengthMatches 972 3890 1296 0 1296 (some 1295)
-- encoding.0973
#guard encodingLengthMatches 973 3894 1297 2 1298 (some 1297)
-- encoding.0974
#guard encodingLengthMatches 974 3898 1298 4 1299 (some 1298)
-- encoding.0975
#guard encodingLengthMatches 975 3902 1300 0 1300 (some 1299)
-- encoding.0976
#guard encodingLengthMatches 976 3906 1301 2 1302 (some 1301)
-- encoding.0977
#guard encodingLengthMatches 977 3910 1302 4 1303 (some 1302)
-- encoding.0978
#guard encodingLengthMatches 978 3914 1304 0 1304 (some 1303)
-- encoding.0979
#guard encodingLengthMatches 979 3918 1305 2 1306 (some 1305)
-- encoding.0980
#guard encodingLengthMatches 980 3922 1306 4 1307 (some 1306)
-- encoding.0981
#guard encodingLengthMatches 981 3926 1308 0 1308 (some 1307)
-- encoding.0982
#guard encodingLengthMatches 982 3930 1309 2 1310 (some 1309)
-- encoding.0983
#guard encodingLengthMatches 983 3934 1310 4 1311 (some 1310)
-- encoding.0984
#guard encodingLengthMatches 984 3938 1312 0 1312 (some 1311)
-- encoding.0985
#guard encodingLengthMatches 985 3942 1313 2 1314 (some 1313)
-- encoding.0986
#guard encodingLengthMatches 986 3946 1314 4 1315 (some 1314)
-- encoding.0987
#guard encodingLengthMatches 987 3950 1316 0 1316 (some 1315)
-- encoding.0988
#guard encodingLengthMatches 988 3954 1317 2 1318 (some 1317)
-- encoding.0989
#guard encodingLengthMatches 989 3958 1318 4 1319 (some 1318)
-- encoding.0990
#guard encodingLengthMatches 990 3962 1320 0 1320 (some 1319)
-- encoding.0991
#guard encodingLengthMatches 991 3966 1321 2 1322 (some 1321)
-- encoding.0992
#guard encodingLengthMatches 992 3970 1322 4 1323 (some 1322)
-- encoding.0993
#guard encodingLengthMatches 993 3974 1324 0 1324 (some 1323)
-- encoding.0994
#guard encodingLengthMatches 994 3978 1325 2 1326 (some 1325)
-- encoding.0995
#guard encodingLengthMatches 995 3982 1326 4 1327 (some 1326)
-- encoding.0996
#guard encodingLengthMatches 996 3986 1328 0 1328 (some 1327)
-- encoding.0997
#guard encodingLengthMatches 997 3990 1329 2 1330 (some 1329)
-- encoding.0998
#guard encodingLengthMatches 998 3994 1330 4 1331 (some 1330)
-- encoding.0999
#guard encodingLengthMatches 999 3998 1332 0 1332 (some 1331)
-- encoding.1000
#guard encodingLengthMatches 1000 4002 1333 2 1334 (some 1333)
-- encoding.1001
#guard encodingLengthMatches 1001 4006 1334 4 1335 (some 1334)
-- encoding.1002
#guard encodingLengthMatches 1002 4010 1336 0 1336 (some 1335)
-- encoding.1003
#guard encodingLengthMatches 1003 4014 1337 2 1338 (some 1337)
-- encoding.1004
#guard encodingLengthMatches 1004 4018 1338 4 1339 (some 1338)
-- encoding.1005
#guard encodingLengthMatches 1005 4022 1340 0 1340 (some 1339)
-- encoding.1006
#guard encodingLengthMatches 1006 4026 1341 2 1342 (some 1341)
-- encoding.1007
#guard encodingLengthMatches 1007 4030 1342 4 1343 (some 1342)
-- encoding.1008
#guard encodingLengthMatches 1008 4034 1344 0 1344 (some 1343)
-- encoding.1009
#guard encodingLengthMatches 1009 4038 1345 2 1346 (some 1345)
-- encoding.1010
#guard encodingLengthMatches 1010 4042 1346 4 1347 (some 1346)
-- encoding.1011
#guard encodingLengthMatches 1011 4046 1348 0 1348 (some 1347)
-- encoding.1012
#guard encodingLengthMatches 1012 4050 1349 2 1350 (some 1349)
-- encoding.1013
#guard encodingLengthMatches 1013 4054 1350 4 1351 (some 1350)
-- encoding.1014
#guard encodingLengthMatches 1014 4058 1352 0 1352 (some 1351)
-- encoding.1015
#guard encodingLengthMatches 1015 4062 1353 2 1354 (some 1353)
-- encoding.1016
#guard encodingLengthMatches 1016 4066 1354 4 1355 (some 1354)
-- encoding.1017
#guard encodingLengthMatches 1017 4070 1356 0 1356 (some 1355)
-- encoding.1018
#guard encodingLengthMatches 1018 4074 1357 2 1358 (some 1357)
-- encoding.1019
#guard encodingLengthMatches 1019 4078 1358 4 1359 (some 1358)
-- encoding.1020
#guard encodingLengthMatches 1020 4082 1360 0 1360 (some 1359)
-- encoding.1021
#guard encodingLengthMatches 1021 4086 1361 2 1362 (some 1361)
-- encoding.1022
#guard encodingLengthMatches 1022 4090 1362 4 1363 (some 1362)
-- encoding.1023
#guard encodingLengthMatches 1023 4094 1364 0 1364 (some 1363)

-- Only width projections of the byte fixtures are modeled here.
-- encoding.mixed
#guard base64urlLength 4 == 6 && asciiBytes "AP_vAQ" == 6 &&
  decide (¬ base64urlLength 4 ≤ 5)
-- encoding.decodeOneExact
#guard base64urlLength 1 == asciiBytes "_w"
-- encoding.decodeTwoExact
#guard base64urlLength 2 == asciiBytes "__8"
-- encoding.beyondAuthBound
#guard let numerator := 4 * (1024 : Nat) + 2
  base64urlLength 1024 == 1366 && numerator == 4098 && decide (4094 < numerator)

-- Signed expiry and deadline arithmetic

-- expiry.before
#guard expiredAtCommit 99 100 == false &&
  decide ((99 : Int) < 100) == true
-- expiry.equal
#guard expiredAtCommit 100 100 == true &&
  decide ((100 : Int) < 100) == false
-- expiry.after
#guard expiredAtCommit 101 100 == true &&
  decide ((101 : Int) < 100) == false
-- expiry.minEqual
#guard expiredAtCommit (-9223372036854775808) (-9223372036854775808) == true &&
  decide (((-9223372036854775808) : Int) < (-9223372036854775808)) == false
-- expiry.minBefore
#guard expiredAtCommit (-9223372036854775808) (-9223372036854775807) == false &&
  decide (((-9223372036854775808) : Int) < (-9223372036854775807)) == true
-- expiry.signCross
#guard expiredAtCommit (-1) 0 == false &&
  decide (((-1) : Int) < 0) == true
-- expiry.zeroEqual
#guard expiredAtCommit 0 0 == true &&
  decide ((0 : Int) < 0) == false
-- expiry.maxBefore
#guard expiredAtCommit 9223372036854775806 9223372036854775807 == false &&
  decide ((9223372036854775806 : Int) < 9223372036854775807) == true
-- expiry.maxEqual
#guard expiredAtCommit 9223372036854775807 9223372036854775807 == true &&
  decide ((9223372036854775807 : Int) < 9223372036854775807) == false
-- expiry.extremeBefore
#guard expiredAtCommit (-9223372036854775808) 9223372036854775807 == false &&
  decide (((-9223372036854775808) : Int) < 9223372036854775807) == true
-- expiry.extremeAfter
#guard expiredAtCommit 9223372036854775807 (-9223372036854775808) == true &&
  decide ((9223372036854775807 : Int) < (-9223372036854775808)) == false

-- deadline.min
#guard checkedDeadline (-9223372036854775808) 1 == (some (-9223372036854775807)) &&
  i64Min == (-9223372036854775808) && i64Max - 1 == 9223372036854775806
-- deadline.negative
#guard checkedDeadline (-1) 1 == (some 0) &&
  i64Max - 1 == 9223372036854775806
-- deadline.longMin
#guard checkedDeadline (-9223372036854775808) 9223372036854775807 == (some (-1)) &&
  i64Max - 9223372036854775807 == 0
-- deadline.longLast
#guard checkedDeadline 0 9223372036854775807 == (some 9223372036854775807) &&
  i64Max - 9223372036854775807 == 0
-- deadline.longOverflow
#guard checkedDeadline 1 9223372036854775807 == none &&
  i64Max - 9223372036854775807 == 0
-- deadline.last
#guard checkedDeadline 9223372036854775806 1 == (some 9223372036854775807) &&
  i64Max - 1 == 9223372036854775806
-- deadline.firstOverflow
#guard checkedDeadline 9223372036854775807 1 == none &&
  i64Max - 1 == 9223372036854775806
-- deadline.sessionLast
#guard checkedDeadline 9223343236854775807 28800000000000 == (some 9223372036854775807) &&
  i64Max - 28800000000000 == 9223343236854775807
-- deadline.sessionOverflow
#guard checkedDeadline 9223343236854775808 28800000000000 == none &&
  i64Max - 28800000000000 == 9223343236854775807

-- Identity issuance and the arithmetic high-water mark

-- identity.initial
#guard let issued := checkedIdentity 0 18446744073709551615
  issued == (some 1) && issued.getD 0 == 1
-- identity.reuse
#guard let issued := checkedIdentity 9 18446744073709551615
  issued == (some 10) && issued.getD 9 == 10 &&
    decide (4 < issued.getD 0)
-- identity.last
#guard let issued := checkedIdentity 18446744073709551614 18446744073709551615
  issued == (some 18446744073709551615) && issued.getD 18446744073709551614 == 18446744073709551615 &&
    decide (18446744073709551614 < issued.getD 0)
-- identity.exhausted
#guard let issued := checkedIdentity 18446744073709551615 18446744073709551615
  issued == none && issued.getD 18446744073709551615 == 18446744073709551615
-- identity.exhaustedReuse
#guard let issued := checkedIdentity 18446744073709551615 18446744073709551615
  issued == none && issued.getD 18446744073709551615 == 18446744073709551615

-- Cookie value widths, scratch and exact/short capacity arithmetic

-- cookie.absent
#guard cookieLineBytes none == 0
-- cookie.setHttp
#guard let width := cookieValueBytes false false
  width == 106 &&
    width == asciiBytes "noko_session=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA; Path=/; HttpOnly; SameSite=Strict; Max-Age=28800" &&
    decide (width ≤ 106 ∧ width ≤ 256 ∧ ¬ width ≤ 105)
-- cookie.setHttps
#guard let width := cookieValueBytes false true
  width == 114 &&
    width == asciiBytes "noko_session=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA; Path=/; HttpOnly; SameSite=Strict; Max-Age=28800; Secure" &&
    decide (width ≤ 114 ∧ width ≤ 256 ∧ ¬ width ≤ 113)
-- cookie.clearHttp
#guard let width := cookieValueBytes true false
  width == 59 &&
    width == asciiBytes "noko_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0" &&
    decide (width ≤ 59 ∧ width ≤ 256 ∧ ¬ width ≤ 58)
-- cookie.clearHttps
#guard let width := cookieValueBytes true true
  width == 67 &&
    width == asciiBytes "noko_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0; Secure" &&
    decide (width ≤ 67 ∧ width ≤ 256 ∧ ¬ width ≤ 66)

-- Head sizing and total frame width

-- headFixture.fixedHeadBytes
#guard fixedHeadBytes == 172
-- headFixture.nextBytes
#guard nextLineBytes true == asciiBytes "X-Noko-Next: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n" && nextLineBytes false == 0

private def headMatches (reason decimalLength : String) (body : Nat)
    (noStore : Bool) (cookie : Option Nat) (hasNext : Bool)
    (expectedHead expectedFrame : Nat) : Bool :=
  let head := authHeadBytes (asciiBytes reason) (asciiBytes decimalLength) noStore cookie hasNext
  head == expectedHead && head + body == expectedFrame

-- head.absent.00
#guard headMatches "OK" "0" 0 false none false 175 175
-- head.absent.01
#guard headMatches "OK" "0" 0 false none true 254 254
-- head.absent.10
#guard headMatches "OK" "0" 0 true none false 200 200
-- head.absent.11
#guard headMatches "OK" "0" 0 true none true 279 279
-- head.setHttp.00
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes false false)) false 295 295
-- head.setHttp.01
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes false false)) true 374 374
-- head.setHttp.10
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes false false)) false 320 320
-- head.setHttp.11
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes false false)) true 399 399
-- head.setHttps.00
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes false true)) false 303 303
-- head.setHttps.01
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes false true)) true 382 382
-- head.setHttps.10
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes false true)) false 328 328
-- head.setHttps.11
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes false true)) true 407 407
-- head.clearHttp.00
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes true false)) false 248 248
-- head.clearHttp.01
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes true false)) true 327 327
-- head.clearHttp.10
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes true false)) false 273 273
-- head.clearHttp.11
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes true false)) true 352 352
-- head.clearHttps.00
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes true true)) false 256 256
-- head.clearHttps.01
#guard headMatches "OK" "0" 0 false (some (cookieValueBytes true true)) true 335 335
-- head.clearHttps.10
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes true true)) false 281 281
-- head.clearHttps.11
#guard headMatches "OK" "0" 0 true (some (cookieValueBytes true true)) true 360 360
-- head.length0
#guard headMatches "OK" "0" 0 true none false 200 200
-- head.length9
#guard headMatches "OK" "9" 9 true none false 200 209
-- head.length10
#guard headMatches "OK" "10" 10 true none false 201 211
-- head.length99
#guard headMatches "OK" "99" 99 true none false 201 300
-- head.length100
#guard headMatches "OK" "100" 100 true none false 202 302
-- head.length999
#guard headMatches "OK" "999" 999 true none false 202 1201
-- head.length1000
#guard headMatches "OK" "1000" 1000 true none false 203 1203
-- head.length9999
#guard headMatches "OK" "9999" 9999 true none false 203 10202
-- head.length10000
#guard headMatches "OK" "10000" 10000 true none false 204 10204
-- head.length99999
#guard headMatches "OK" "99999" 99999 true none false 204 100203
-- head.length100000
#guard headMatches "OK" "100000" 100000 true none false 205 100205
-- head.length131072
#guard headMatches "OK" "131072" 131072 true none false 205 131277
-- head.length131073
#guard headMatches "OK" "131073" 131073 true none false 205 131278
-- head.length999999
#guard headMatches "OK" "999999" 999999 true none false 205 1000204
-- head.length1000000
#guard headMatches "OK" "1000000" 1000000 true none false 206 1000206
-- head.reserve
#guard headMatches "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR" "131072" 131072 true (some (cookieValueBytes false true)) true 442 131514
-- head.reasonOver
#guard headMatches "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR" "131072" 131072 true (some (cookieValueBytes false true)) true 443 131515
-- head.twoByteBody
#guard headMatches "OK" "2" 2 true none false 200 202

-- Frame staging and the independent body envelope

-- frame.empty
#guard stageAuthFrame 0 0 0 0 == (some 0) &&
  decide (0 ≤ authBodyLimit) == true
-- frame.headShort
#guard let head := authHeadBytes (asciiBytes "OK") (asciiBytes "2")
    true none false
  head == 200 && stageAuthFrame 1024 199 head 2 == none &&
    decide (2 ≤ authBodyLimit) == true
-- frame.exact
#guard let head := authHeadBytes (asciiBytes "OK") (asciiBytes "2")
    true none false
  head == 200 && stageAuthFrame 1024 202 head 2 == (some 202) &&
    decide (2 ≤ authBodyLimit) == true
-- frame.oneShort
#guard let head := authHeadBytes (asciiBytes "OK") (asciiBytes "2")
    true none false
  head == 200 && stageAuthFrame 1024 201 head 2 == none &&
    decide (2 ≤ authBodyLimit) == true
-- frame.reserveSmall
#guard let head := authHeadBytes (asciiBytes "OK") (asciiBytes "2")
    true none false
  head == 200 && stageAuthFrame 514 514 head 2 == (some 202) &&
    decide (2 ≤ authBodyLimit) == true
-- frame.reserveMax
#guard let head := authHeadBytes (asciiBytes "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR") (asciiBytes "131072")
    true (some (cookieValueBytes false true)) true
  head == 442 && stageAuthFrame 131584 131584 head 131072 == (some 131514) &&
    authBodyLimit == 131072
-- frame.reserveExact
#guard let head := authHeadBytes (asciiBytes "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR") (asciiBytes "131072")
    true (some (cookieValueBytes false true)) true
  head == 442 && stageAuthFrame 131584 131514 head 131072 == (some 131514) &&
    decide (131072 ≤ authBodyLimit) == true
-- frame.reserveOneShort
#guard let head := authHeadBytes (asciiBytes "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR") (asciiBytes "131072")
    true (some (cookieValueBytes false true)) true
  head == 442 && stageAuthFrame 131584 131513 head 131072 == none &&
    decide (131072 ≤ authBodyLimit) == true
-- frame.machineOneShort
#guard let head := authHeadBytes (asciiBytes "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR") (asciiBytes "131072")
    true (some (cookieValueBytes false true)) true
  head == 442 && stageAuthFrame 131583 131584 head 131072 == none &&
    decide (131072 ≤ authBodyLimit) == true
-- frame.bodyPolicyOneOver
#guard let head := authHeadBytes (asciiBytes "OK") (asciiBytes "131073")
    true none false
  head == 205 && stageAuthFrame 131585 131278 head 131073 == (some 131278) &&
    decide (131073 ≤ authBodyLimit) == false
-- frame.headAtReserve
#guard stageAuthFrame 512 512 512 0 == (some 512) &&
  decide (0 ≤ authBodyLimit) == true
-- frame.headOverReserve
#guard stageAuthFrame 513 512 513 0 == none &&
  decide (0 ≤ authBodyLimit) == true
-- frame.headOverReserveFitsLargerBuffer
#guard stageAuthFrame 513 513 513 0 == (some 513) &&
  decide (0 ≤ authBodyLimit) == true

-- Registration body and combined exclusion array widths

section
-- As for registration_fixed_bound, allow reduction of the fixed JSON literals.
set_option maxRecDepth 4096

-- registrationFixture.fixedBytes
#guard registrationFixedBytes == 399

private def registrationMatches (widths : List Nat) (escapedName : Nat)
    (timeout : String) (digits outerArray innerArray body : Nat) : Bool :=
  asciiBytes timeout == digits &&
    registrationOptionsBytes widths escapedName digits == body &&
    exclusionEntries widths + 2 * (widths.length - 1) + 4 == outerArray + innerArray &&
    outerArray + descriptorBytes * widths.length == innerArray

-- registration.empty
#guard registrationMatches [] 4 "300000"
  6 2 2 521
-- registration.oneMin
#guard registrationMatches [2] 2 "300000"
  6 6 33 552
-- registration.oneMax
#guard registrationMatches [1364] 200 "300000"
  6 1368 1395 3672
-- registration.lastAdmitted
#guard registrationMatches (List.replicate 31 1364) 200 "300000"
  6 42378 43215 86502
-- registration.full
#guard registrationMatches (List.replicate 32 1364) 200 "300000"
  6 43745 44609 89263
-- registration.fullMaxMillis
#guard registrationMatches (List.replicate 32 1364) 200 "9223372036854"
  13 43745 44609 89270
-- registration.proofMax
#guard registrationMatches (List.replicate 32 1364) 200 "9223372036854775807"
  19 43745 44609 89276
-- registration.proofOneOverId
#guard registrationMatches [1365] 200 "9223372036854775807"
  19 1369 1396 3687

end

-- Ticket completion, including failure post-state

private def currentTicket : Ticket := ⟨1, 2, 3, 4⟩
private def incarnationTicket : Ticket := ⟨5, 2, 3, 4⟩
private def generationTicket : Ticket := ⟨1, 6, 3, 4⟩
private def slotTicket : Ticket := ⟨1, 2, 7, 4⟩
private def requestTicket : Ticket := ⟨1, 2, 3, 8⟩
private def distinctTicket : Ticket := ⟨1, 2, 3, 9⟩

-- ticket.absent.000
#guard decide (completeTicket none
  currentTicket false false false = (false, none))
-- ticket.absent.001
#guard decide (completeTicket none
  currentTicket false false true = (false, none))
-- ticket.absent.010
#guard decide (completeTicket none
  currentTicket false true false = (false, none))
-- ticket.absent.011
#guard decide (completeTicket none
  currentTicket false true true = (false, none))
-- ticket.absent.100
#guard decide (completeTicket none
  currentTicket true false false = (false, none))
-- ticket.absent.101
#guard decide (completeTicket none
  currentTicket true false true = (false, none))
-- ticket.absent.110
#guard decide (completeTicket none
  currentTicket true true false = (false, none))
-- ticket.absent.111
#guard decide (completeTicket none
  currentTicket true true true = (false, none))

-- ticket.match.000
#guard decide (completeTicket (some currentTicket)
  currentTicket false false false = (false, (some currentTicket)))
-- ticket.match.001
#guard decide (completeTicket (some currentTicket)
  currentTicket false false true = (false, (some currentTicket)))
-- ticket.match.010
#guard decide (completeTicket (some currentTicket)
  currentTicket false true false = (false, (some currentTicket)))
-- ticket.match.011
#guard decide (completeTicket (some currentTicket)
  currentTicket false true true = (false, (some currentTicket)))
-- ticket.match.100
#guard decide (completeTicket (some currentTicket)
  currentTicket true false false = (false, (some currentTicket)))
-- ticket.match.101
#guard decide (completeTicket (some currentTicket)
  currentTicket true false true = (false, (some currentTicket)))
-- ticket.match.110
#guard decide (completeTicket (some currentTicket)
  currentTicket true true false = (false, (some currentTicket)))
-- ticket.match.111
#guard decide (completeTicket (some currentTicket)
  currentTicket true true true = (true, none))

-- ticket.incarnation.000
#guard decide (completeTicket (some currentTicket)
  incarnationTicket false false false = (false, (some currentTicket)))
-- ticket.incarnation.001
#guard decide (completeTicket (some currentTicket)
  incarnationTicket false false true = (false, (some currentTicket)))
-- ticket.incarnation.010
#guard decide (completeTicket (some currentTicket)
  incarnationTicket false true false = (false, (some currentTicket)))
-- ticket.incarnation.011
#guard decide (completeTicket (some currentTicket)
  incarnationTicket false true true = (false, (some currentTicket)))
-- ticket.incarnation.100
#guard decide (completeTicket (some currentTicket)
  incarnationTicket true false false = (false, (some currentTicket)))
-- ticket.incarnation.101
#guard decide (completeTicket (some currentTicket)
  incarnationTicket true false true = (false, (some currentTicket)))
-- ticket.incarnation.110
#guard decide (completeTicket (some currentTicket)
  incarnationTicket true true false = (false, (some currentTicket)))
-- ticket.incarnation.111
#guard decide (completeTicket (some currentTicket)
  incarnationTicket true true true = (false, (some currentTicket)))

-- ticket.generation.000
#guard decide (completeTicket (some currentTicket)
  generationTicket false false false = (false, (some currentTicket)))
-- ticket.generation.001
#guard decide (completeTicket (some currentTicket)
  generationTicket false false true = (false, (some currentTicket)))
-- ticket.generation.010
#guard decide (completeTicket (some currentTicket)
  generationTicket false true false = (false, (some currentTicket)))
-- ticket.generation.011
#guard decide (completeTicket (some currentTicket)
  generationTicket false true true = (false, (some currentTicket)))
-- ticket.generation.100
#guard decide (completeTicket (some currentTicket)
  generationTicket true false false = (false, (some currentTicket)))
-- ticket.generation.101
#guard decide (completeTicket (some currentTicket)
  generationTicket true false true = (false, (some currentTicket)))
-- ticket.generation.110
#guard decide (completeTicket (some currentTicket)
  generationTicket true true false = (false, (some currentTicket)))
-- ticket.generation.111
#guard decide (completeTicket (some currentTicket)
  generationTicket true true true = (false, (some currentTicket)))

-- ticket.slot.000
#guard decide (completeTicket (some currentTicket)
  slotTicket false false false = (false, (some currentTicket)))
-- ticket.slot.001
#guard decide (completeTicket (some currentTicket)
  slotTicket false false true = (false, (some currentTicket)))
-- ticket.slot.010
#guard decide (completeTicket (some currentTicket)
  slotTicket false true false = (false, (some currentTicket)))
-- ticket.slot.011
#guard decide (completeTicket (some currentTicket)
  slotTicket false true true = (false, (some currentTicket)))
-- ticket.slot.100
#guard decide (completeTicket (some currentTicket)
  slotTicket true false false = (false, (some currentTicket)))
-- ticket.slot.101
#guard decide (completeTicket (some currentTicket)
  slotTicket true false true = (false, (some currentTicket)))
-- ticket.slot.110
#guard decide (completeTicket (some currentTicket)
  slotTicket true true false = (false, (some currentTicket)))
-- ticket.slot.111
#guard decide (completeTicket (some currentTicket)
  slotTicket true true true = (false, (some currentTicket)))

-- ticket.request.000
#guard decide (completeTicket (some currentTicket)
  requestTicket false false false = (false, (some currentTicket)))
-- ticket.request.001
#guard decide (completeTicket (some currentTicket)
  requestTicket false false true = (false, (some currentTicket)))
-- ticket.request.010
#guard decide (completeTicket (some currentTicket)
  requestTicket false true false = (false, (some currentTicket)))
-- ticket.request.011
#guard decide (completeTicket (some currentTicket)
  requestTicket false true true = (false, (some currentTicket)))
-- ticket.request.100
#guard decide (completeTicket (some currentTicket)
  requestTicket true false false = (false, (some currentTicket)))
-- ticket.request.101
#guard decide (completeTicket (some currentTicket)
  requestTicket true false true = (false, (some currentTicket)))
-- ticket.request.110
#guard decide (completeTicket (some currentTicket)
  requestTicket true true false = (false, (some currentTicket)))
-- ticket.request.111
#guard decide (completeTicket (some currentTicket)
  requestTicket true true true = (false, (some currentTicket)))

-- ticket.repeat.000
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket false false false = (false, none))
-- ticket.repeat.001
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket false false true = (false, none))
-- ticket.repeat.010
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket false true false = (false, none))
-- ticket.repeat.011
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket false true true = (false, none))
-- ticket.repeat.100
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket true false false = (false, none))
-- ticket.repeat.101
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket true false true = (false, none))
-- ticket.repeat.110
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket true true false = (false, none))
-- ticket.repeat.111
#guard decide (completeTicket (completeTicket (some currentTicket) currentTicket true true true).2
  currentTicket true true true = (false, none))

-- ticket.restagedOld.000
#guard decide (completeTicket (some distinctTicket)
  currentTicket false false false = (false, (some distinctTicket)))
-- ticket.restagedOld.001
#guard decide (completeTicket (some distinctTicket)
  currentTicket false false true = (false, (some distinctTicket)))
-- ticket.restagedOld.010
#guard decide (completeTicket (some distinctTicket)
  currentTicket false true false = (false, (some distinctTicket)))
-- ticket.restagedOld.011
#guard decide (completeTicket (some distinctTicket)
  currentTicket false true true = (false, (some distinctTicket)))
-- ticket.restagedOld.100
#guard decide (completeTicket (some distinctTicket)
  currentTicket true false false = (false, (some distinctTicket)))
-- ticket.restagedOld.101
#guard decide (completeTicket (some distinctTicket)
  currentTicket true false true = (false, (some distinctTicket)))
-- ticket.restagedOld.110
#guard decide (completeTicket (some distinctTicket)
  currentTicket true true false = (false, (some distinctTicket)))
-- ticket.restagedOld.111
#guard decide (completeTicket (some distinctTicket)
  currentTicket true true true = (false, (some distinctTicket)))

-- ticket.restagedNew.000
#guard decide (completeTicket (some distinctTicket)
  distinctTicket false false false = (false, (some distinctTicket)))
-- ticket.restagedNew.001
#guard decide (completeTicket (some distinctTicket)
  distinctTicket false false true = (false, (some distinctTicket)))
-- ticket.restagedNew.010
#guard decide (completeTicket (some distinctTicket)
  distinctTicket false true false = (false, (some distinctTicket)))
-- ticket.restagedNew.011
#guard decide (completeTicket (some distinctTicket)
  distinctTicket false true true = (false, (some distinctTicket)))
-- ticket.restagedNew.100
#guard decide (completeTicket (some distinctTicket)
  distinctTicket true false false = (false, (some distinctTicket)))
-- ticket.restagedNew.101
#guard decide (completeTicket (some distinctTicket)
  distinctTicket true false true = (false, (some distinctTicket)))
-- ticket.restagedNew.110
#guard decide (completeTicket (some distinctTicket)
  distinctTicket true true false = (false, (some distinctTicket)))
-- ticket.restagedNew.111
#guard decide (completeTicket (some distinctTicket)
  distinctTicket true true true = (true, none))

-- The distinct staging input is supplied by the owner.
-- ticket.consumeThenRepeat
#guard let first := completeTicket (some currentTicket) currentTicket true true true
  let repeatResult := completeTicket first.2 currentTicket true true true
  decide ((if first.1 then 1 else 0) + (if repeatResult.1 then 1 else 0) = (1 : Nat) ∧
    repeatResult.2 = none)
-- ticket.consumeThenRestage
#guard let first := completeTicket (some currentTicket) currentTicket true true true
  let oldResult := completeTicket (some distinctTicket) currentTicket true true true
  let newResult := completeTicket oldResult.2 distinctTicket true true true
  decide (first.2 = none ∧
    (if first.1 then 1 else 0) + (if oldResult.1 then 1 else 0) +
      (if newResult.1 then 1 else 0) = (2 : Nat) ∧ newResult.2 = none)

end AccountBounds
