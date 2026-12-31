# V browser view witness inventory

The V section of [adversarial.json](adversarial.json) records independent
pre-implementation expectations for the standalone
[account_view](../../../odin/localweb/account_view.qnt) projection. The
[approved design](../proofs/binding/remaining.md#freeze-expectations-separately-from-observations) was reviewed
at `113fba8da8248c3c766fede6f257483d5799243d`. The literal names, pair order
and forbidden observations come from the
[immutable witnesses and controls](../../../docs/migration/browser-ceremony-models.md#immutable-witnesses-and-controls).
The [session contract](../../../docs/migration/browser-account-session.md#b-complete-the-browser-ceremony)
requires verified fragment removal before requests, explicit secure top-level
intent, complete validated responses, matching callback tickets, view erasure
on loss and advisory-only status. The
[shared cuts](../../../docs/migration/browser-ceremony-models.md#shared-cuts-and-concrete-refinement)
allow a full client response to precede server release failure. In these rows
`nextAccepted` is local memory, and activation requires separate server and
joined evidence.

## Expand and compare a vector

1. Start each vector with the complete `initRow` at row 0. For row `i > 0`,
   select the edge at `vectors[run][i - 1]`. Its old state is the previous
   row's fully expanded `view`. A `<run>:<row>` edge key names the first
   occurrence of that same old view, operand, decision and post. A disabled
   prefix uses the same edge keys and ends immediately before the attempted
   action.
2. Begin `inp` with `initRow.inp`, `view` with the old view and
   `retiredBefore` with `initRow.retiredBefore`. Apply the edge's `input`,
   `state` and `retiredBefore` leaf replacements to those bases respectively.
   Prepend the respective record name to each relative path when comparing
   the row. Use the edge's explicit `effect` and `priorActive` every time.
   A missing leaf inherits from its base. An empty array replaces the
   whole set. `priorActive` is the old active ticket even on non-callback
   actions. `retiredBefore` is the full old view when the nonzero input
   ticket differs from that old active ticket and is cold otherwise.
3. Decode the retained ITF mechanically. Read `states` in array order,
   require `#meta.index` to equal the zero-based row, and use the five
   declared variables. Decode `{"#bigint":"N"}` as the exact decimal integer,
   `{"#set":[...]}` as a set of decoded integers and records recursively by
   field name. Keep JSON booleans and strings at their declared types. Set
   membership is order-independent. Only the row metadata is outside the
   comparison. For each refutation transcript, read successive
   `[State N]` blocks and their five variable assignments. Decode
   `Rec("field", value, ...)` as name/value pairs and `Set(...)` by the
   same membership rule. Compare every row and require the exact row count
   for each historical trace or transcript.
4. Compare every row by the 37 paths in `V.binding.comparatorOrder` from
   the supplied V model inventory. Its order is `inp`, `view`, `effect`,
   `priorActive`, then `retiredBefore`, with nested declaration order and
   each set as one field. The ITF serialization puts effect first. For a
   pair, compare the complete input sequence and each prefix row, then take
   the first unequal path at the first differing row. Evaluate the named
   predicate and the conjunction `safe` independently. Use the separate
   predicate order at model lines 397–398 for the first failed conjunct.
5. `arm` and `branch` identify the ordinary production `step` alternative.
   `chosen` gives every sampled member. `decision` gives fixed literal
   operands and the production setting of any changed decision.
   `guards` records applicable tests against the old state or input.
   `requiredTrue` lists the enabling subset. An enabled refusal has a
   complete post. A mutant terminal edge keeps the control's chooser
   members and guards and identifies its single changed operand.
   `firstViolation.precedingObservationFrom` points to the complete
   preceding true observation in the vector.

The normative rows were derived from normal init, the reviewed event
contract, the production alternatives and the directed helper bodies.
Historical bytes and logs were decoded and compared separately.

## Production witnesses

The chooser counts below account for all 22 production `oneOf` sites at
lines 317–356. Fixed false/true operands are explicit in the inventory.
The shown members are examples of the literal per-edge choices. For
callbacks the chooser domain is always `{1,2}` and allocation additionally
requires `0 < ticket <= issued`. Out-of-date allocated tickets exercise a
different branch from unallocated tickets.

| Production alternative | Choosers and example members | Enabling conditions and observations |
| --- | --- | --- |
| capture | fragments (empty) | Cold and fragment still na. Captures the class and emits replaceHistory. |
| scrub | scrubResults (removed) | Cold with captured class. Removal preserves invitation presence only for canonical. Failure invalidates. |
| ready | None | Scrubbed. Moves to idle. |
| start | intents (login), contexts (explicitSecureTop) | Always records. Refuses prior to removal, while scrubbed, outside explicit secure top-level intent, and for register without invitation. Exhaustion clears with no request and keeps issued at 2. |
| passivePrompt | None, allowAutomatic=false | Idle. Records the denied passive attempt with no effect. |
| receiveHeaders | ticket (1), headersSeen (absent) | Allocated. Matching requires a reply phase with frame na. Canonical finish/status headers hold pending successor. Only canonical login finish headers add a witness to loginHeaders. |
| receiveChunk | ticket (1), positive ∪ details (userU) | Allocated. Matching requires a reply phase and headers or prefix. With allowPrefix=false the frame advances to prefix with no render. |
| optionsEnd | ticket (1), valid ∪ badOptions ∪ badBodies (badLists) | Allocated. Matching requires options and headers or prefix. Only valid completes and prompts with allowBadLists=false. |
| credential | ticket (1), credentials (missingHandle) | Allocated. Matching requires prompt. Only valid sends a finish with allowMissingHandle=false. |
| finishEnd | ticket (1), details ∪ badBodies (userU) | Allocated. Matching requires finish and headers or prefix. A complete name can render for registration, or for login with pending next. A retired ticket stutters with allowLateSuccess=false. |
| statusEnd | ticket (1), details ∪ signedOut ∪ badBodies (userV) | Allocated. Matching requires status and headers or prefix. A complete name is advisory and next stays unaccepted with allowAdoption=false. Signed out shows neither kind of name. |
| logoutEnd | ticket (2), ack ∪ badBodies (ack) | Allocated. Matching requires logout and headers or prefix. Ack confirms logout. |
| callbackError | ticket (1), failures (timeout) | Allocated. With requireTicket=true it invalidates only a matching active nonzero ticket outside settled. |
| callbackFinally | ticket (1) | Allocated. Records the callback without changing the view. |
| reset | resets (bindingLoss) | Always enabled. Erase clears dependent state while scrub result, issued high water and login header witnesses survive. Logout and enrollment uncertainty persist as specified. |
| idlePoll | None | The production wrapper requires invalidated. The named refutation guides also have fallback idlePoll arms, none reached on these retained prefixes. |

Both disabled attempts start at cold init and select allocated-domain
candidate ticket 1 with issued 0. The action's allocation predicate fails
before any matching-phase branch can admit the event. The attempted
options completion would need options and frame progress on a matching
ticket. The attempted credential completion would need prompt. The
disabled transcript reports both exact names, with no trace in the receipt
or directed directories for either attempt.

## Directed path cuts

| Ordinary stem | Intermediate and final observations |
| --- | --- |
| emptyScrub | Empty capture still emits replaceHistory. Removal and ready precede register refusal at row 4 with no invitation or allocation. |
| inviteRegister | Canonical capture becomes invitation presence at row 2 and is cleared on register at row 4. Valid options prompt at row 6. Register finish at row 7 and complete userV at row 9 render identity with nextAccepted 0. |
| invalidScrub | Invalid fragment is cleared with invalidInvitation. Register refuses at row 4 and explicit login starts at row 5. |
| scrubFailure | Failed removal reports scrubFailed at row 2. Login at row 3 has no request or allocation. |
| verifiedLogin | Login options, prompt and credential precede canonical finish headers at row 8. Complete userU renders and accepts ticket 1 at row 9. Logout wins next at row 10, clearing detail and local successor immediately, then confirms at row 12. |
| advisoryStatus | Canonical status headers hold pending next. Complete userV at row 6 renders advisory only and clears pending. A second status clears the advisory and its signed-out end at row 9 renders nothing. |
| cancelPrompt | Prompt has ticket 1. Cancelled credential invalidates at row 7 with no finish effect. |
| lateFinish | Ticket 1 had canonical login finish headers before logout took ticket 2 at row 9. Logout confirms at row 11. The delayed completion at row 12 leaves no detail or successor and has no effect. |
| staleFinally | Two login starts allocate tickets 1 and 2. Finally for ticket 1 at row 6 preserves ticket 2's options. Ticket 2 can still prompt at row 8. |
| partialBody | A userU prefix and a further positive chunk at rows 9 and 10 keep pending next with no render or acceptance. Truncated end at row 11 invalidates and clears next. |
| invalidOptions | Options are explicitly initiated with a consumed invitation. badLists refuses at row 6 before any prompt. |
| cookieSwap | Loss at row 10 clears actual rendered identity and local next. Status under ticket 2 can only render advisory at row 13. |
| logoutLost | Logout invalidates detail at row 10. Matching disconnect at row 11 leaves logoutUnconfirmed. Finally at row 12 leaves it intact. |
| hideRestore | Registration finish is in flight at row 7. Pagehide and restore preserve enrollmentUncertain at rows 8–9. Retired finish at row 10 is inert. Explicit login can start with ticket 2 at row 11. |
| exhaustedIntent | Two consecutive starts consume both tickets. Third and fourth attempts at rows 6–7 leave issued 2, active 0 and no effects. |

The controls expand from the same init. The guides move through capture,
scrub and ready as the old phase allows, then select explicit start, absent
options headers and valid options before credential submission. The register
guide uses canonical capture and badLists only at options end. The stale
error guide allocates both login tickets before using ticket 1. The
late-success guide requires pending login next, starts logout, receives its
headers and acknowledges it before attempting the old callback. The
revocation guide first reaches a genuine rendered lifecycle detail. The
prefix guide cuts at pending canonical finish headers and the status guide
at the corresponding status header observation. The two ordering cases for
finish and logout appear in verifiedLogin and lateFinish. A selected C
detail after observed binding loss remains a separate obligation.

## First differences and violations

| X | Row, first field and ordinary → changed value | First violated clause of safe in its written order |
| --- | --- | --- |
| skipScrub | 2, view.phase, cold → options | skipScrubSafe |
| autoPrompt | 4, view.phase, idle → prompt | autoPromptSafe |
| badLists | 6, view.phase, invalidated → prompt | badListsSafe |
| missingHandle | 7, view.phase, invalidated → finish | missingHandleSafe |
| omitTicket | 6, view.phase, options → invalidated | omitTicketSafe |
| lateSuccess | 12, view.nextAccepted, 0 → 1 | omitTicketSafe |
| retainRevoked | 10, view.detail, na → userU | retainRevokedSafe |
| partialRender | 9, view.phase, finish → settled | partialRenderSafe |
| statusAdopt | 6, view.nextAccepted, 0 → 1 | statusAdoptSafe |

The named lateSuccessSafe predicate is true through logout confirmation and
false at row 12. The same row changes the saved view of a retired callback,
so omitTicketSafe fails earlier in conjunct order. Both observations and all
other false top-level conjuncts are recorded separately from the first field.
The refutation receipt targets lateSuccessSafe. The control's ticket 1
callback leaves the saved ticket 2 logout view intact. The partialRender
control and mutant both reach frame prefix, with the first difference in
phase because the changed branch settles and renders. The retainRevoked
mutation keeps prior detail and its rendered ticket on the invalidated view.

## Asset controls

The distinct top-level `assetControls` section follows the literal case order
in the [asset contract](../../../docs/migration/browser-ceremony-models.md#asset-and-replay-contract).
The fixture edits and expected first rejection components mirror the ordinary
[in-memory controls](../../local_web/browser_asset.py) using the account files
and account recipe named by the contract. `clean` and `exact15360` are the
only successes. The latter refreshes the receipt of a document of exactly
15,360 bytes. The next byte fails the packed length component. The six
independent missing inputs identify their own file components. The two CSP
controls distinguish swapping tokens from refreshing the document and
reducer digests while leaving the script CSP stale. The parser mismatch
fixture keeps a single raw pair for each block, then puts style in an
unexpected HTML context. Freeze the expected first components along with the
names so a later rejection for a different component fails the control.

## Historical evidence and open gates

The 24 ordinary traces contain 215 rows including init, and the nine
directed mutant traces contain 71. They share 72 distinct edges. The
33 supplied ITFs under `.raven/bcv-nom1/nominal` and
`.raven/bcv-nom1/mutant` match the directed receipt digests and ordered
expectations. The separately supplied transcripts in `.riela/incoming`
give the recorded exits and exact executed ordinary, disabled and mutant
names. All nine per-name simulator logs match their receipt digests and
the corresponding full mutant vectors. The historical options preserve
seed 42, 20,000 samples, 60 steps and 180-second limits. The refutation logs
identify the simulator, and the receipt arguments have no backend override.
The simulation receipt and transcript record the historical Rust seed
12345 and 1,000 samples and traces at 60 steps. The simulation ITF bytes
were outside this packet.

The historical V exhaustive receipt and its separate driver log report
Veil holding safe over 22,710 states with exit 0, elapsed 34.623 seconds and
a 180-second limit. The complete engine log is absent from the supplied
packet. Preserve that observation, log path and digest while the coordinator
reconciles the original log and evidence key. The original B no-verdict
record and separate A evidence remain in force. This inventory supplies
pre-implementation review data only. Independent review, current typed
replay, joined projections, compiling production mutations, asset checks and
regeneration, installed acceptance and final integration remain coordinator
gates.
