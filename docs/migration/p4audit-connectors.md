# Connector lifecycle, payload bounds and Matrix failure handling

Design for independent review at 12071de5801000a7d695dcb96b3fb52a2e8bf310. No prior design, review artifacts or declared upstream dependencies in this slice. All anchors below refer to this revision. Only SYS-R210 requires a production edit. All implicated sources are tracked here. No dependency or package boundary change is proposed.

## Acceptance method

Extend the selected cases in place. Keep each existing assertion, inventory count, refusal, witness, proof, replay and mutation control. Use the named gate in each section. The separate evidence report below records discovery only. For implementation, record each controlled fault as a reproducible single delta with the same trigger and input on base and candidate. Use isolated copies for faults, including any observation seam needed on both sides. Verify the fault was reached independently of the check under test. Require a complete passing old selection with the fault, clean success on the candidate and rejection of that same fault at the specified assertion. For a false refusal also record actual refusal and corrected acceptance of the same legal input. A crash, unrelated assertion, missing selection, failed compile or timeout cannot demonstrate rejection. Report earlier detection as counterevidence and leave that judgment open. For a repair already merged identify the introducing commit and reverse only that repair in scratch. Freeze scope conflicts for replanning.

## CONNECT-P18-019

**Check defect, verify:notion-read and verify:notion-write.** In tests/notion_read/check.py:477–478,518–520 the real Case.server returns the shared Server. tests/notion_write/cases.py:46,735 inherits it. tests/connector_base/server.py:34–49,55–83 gives daemon threads unchecked timed joins and can swallow script exceptions or lose them on the handler thread. A handler can still own a request or fixture after the driver received its bytes. report_case at check.py:1250 must see all failures before scanning and disposing of the case.

Implement a Notion-local Server subclass in tests/notion_read/check.py and return it from Case.server. Initialize synchronized per-instance failure storage before starting the acceptor. Guard accept, handler and script execution, including errors the base _serve would absorb. Distinguish expected peer shutdown in cut/cancel cases from a script or unexpected transport failure. Preserve the original script assignment interface. On all exits set stop, wake waits, stop accepting, join acceptor before enumerating workers, close listener and join every started worker even after an error. Bound blocking IO, use stop-aware waits and close failed-start sockets. A deadline breach fails the case and still requires quiescence before reuse. Surface late errors alongside any body exception through the existing sanitized reporting path. Never include request secrets.

Exercise actual loopback read and write cases, including success, refusal and a raised body exception. Hold a handler after flushing the response on an event. Have a controller observe entry to join or premature context return, then release the handler in finally and join the controller. Assert exit strictly follows handler completion, listener closed, no live thread or new writes in a fresh case. Raise a late sentinel and require it at the case boundary. Disable the handler join on both versions with the same event held. Old close can return alive, new live-worker/order assertion must fail even if teardown later rescues it. Do not use timing as the oracle. No shared server edit. Neither the Notion chunk proof nor a Quint model covers Python thread lifetime.

## CONNECT-R55-001

**Check defect, verify:matrix.** odin/cmd/noko/specialist_matrix_darwin.odin:115–117 spec_matrix_note_to sends text followed by LF. This is a warning line, with no separate readiness handshake. In odin/cmd/noko/specialist_matrix_darwin_test.odin:155–170,356–361,450–452 note_drain counts y bytes and accepts EOF as empty. A five-byte yyyy! passes. The existing length check already catches simple truncation and extra bytes.

In that test file extend note_drain to compare bytes in order across reads against a borrowed expected frame, tracking exact length and termination separately from total and marks. Keep nonblocking bounds, retry EINTR within the bound and require EAGAIN on the still-open live pipe. Require yyyy followed by exactly one LF for taken rows and actual complete writes in note_refused_calls, including restoration errors. Preserve partial, full, no-write and rescue semantics. In a_lane_note_never_waits_for_its_reader exercise the real writer and pipe via note_fake_write: replace only LF by ! while reporting the original write count. Require failure specifically at frame equality. Also inject misplaced LF, missing LF, appended byte and premature EOF, including EOF after an otherwise correct frame by closing all writer owners once. Retain valid split reads. Do not claim old acceptance for lengths it already rejects.

## CONNECT-R55-002

**Check defect, verify:matrix.** Same test file lines 341–348,376–388,437–439,472–479 discard ten direct deferred closes and one conditional duplicate close. The early reader close is already checked. The worker borrows descriptors until note_launch destroys it at 314.

Use a local fixed owner record per pipe with invalid initial slots for reader, writer and dup. Register cleanup immediately after pipe succeeds, record dup only on success. Consume and invalidate each slot once, inspect every close result independently, and report failures to testing.T even on early returns. Reuse the same primitive for the early closed-reader setup. Never retry a failed close. Finalize before emitting NOTE_CLOSED. No borrowed end closes before join except the intentional reader removal before launch. Preserve the hard rescue exit and expected fatal SIGPIPE subprocess in tests/matrix/note.py. Process death is not evidence of successful cleanup.

For every acquisition site and role, perform a real close then substitute one failure status. Record acquisition, join, close order, actual OS success and reported error separately. Exercise prime/setup failure, failed dup, no thread, rescue, refused operations and protected closed reader. Assert acquired equals consumed, no duplicate, no outstanding handles, and exactly the injected owner fails. Use a collecting result for negative self-controls and the same result checked by the real test. Mutate away the result check for one deferred writer. Old ignores the error, candidate must diagnose that writer despite successful OS release. Keep the checked early-reader negative control. Both R55 findings concern native descriptors outside specialist/matrix.qnt inv (unique runs, posting and fencing) and Specialist.lean at_most_one_effect. Retain those obligations and real replay.

## CONNECT-R56-001

**Check defect, verify:connector-host.** odin/connectors/host/host_darwin_test.odin:106–108,140–143,171–174 uses unchecked make before pins.odin:293 indexes the buffer, then unchecked formatting and replacement. A fixture failure cannot stand for a rejected registration.

Change only host_darwin_test.odin. Give hex_encode a caller-owned fixed digest-sized hex array. Remove unchecked hex_of allocation also for its other callers using separate live buffers. Share a damaged-lock constructor between both listing tests. Locate the unique expected digest in the correct row, make one checked exact byte copy of PINS_LOCK with an explicit allocator, flip just the first hex digit in the copy, verify length and single difference and decode the changed digest before use. Return empty with explicit setup error on failure and release any partial storage. Owner frees the original full allocation after listed_pin consumes the borrowed string. Never edit the original. Reserve/check the seen list or use fixed storage.

Fail each remaining allocation in turn then run past the last failure. Require the setup error, no pin call, immutable original and zero leaks/bad frees. As the differential fault, supply empty storage with allocation failure before encoding/copying and suppress its status. Record the old unchecked access separately if it traps: that is counterevidence to old silent acceptance. Also exercise a fault that discards a setup error while returning plausible bytes via the same scratch seam. Require explicit setup rejection, never count a bounds trap. Clean rows must match verified_pin and the altered lock must reach listed_pin (pins.odin:231), reject only its victim and preserve the computed digest and cache counts. Preserve Admission.lean permits_sound, host/model.qnt safe and invoke_wrong_pin_run. These cover admission, separate from fixture memory safety.

## CONNECT-R57-003

**Check defect, verify:apple-read.** tests/apple_read/check.py:261–299 and 382–386 test sparse pages and a single adjacent skip separately. odin/connectors/apple/scripts.odin:187–218 NOTES_SEARCH increments once per matching body before testing the selected size. read.odin:278 advances by returned items. Oversized skipped hits count once, nonmatches count zero and lookahead is never consumed.

Extend search_limits in that Python file. Use IDs 0 through 8 with matches 1,3,5,7. First take two ordinary hits, then grow 1 to plain over limit without moving its match. Resume with first=1 twice. Expect [1,3], [5], [7], candidate indices 0 through 5, 7, 8 respectively, decoded unpadded URL-base64 cursor prefixes 1:0:0:2 and 1:0:0:3 then null (cursor.odin:52–78). Feed the actual tokens back unchanged. Assert order, uniqueness, complete union, one bulk ID/body pair and exact acquired volume via notes_traffic with built bodies, ordered body/name reads only for selected IDs. Repeat with both skipped hits grown, and an exact-limit selected hit. Keep independent oversized-selected refusal. In scratch count an oversized match twice when offset exceeds one. Old adjacent and ordinary sparse controls agree, mixed continuation returns 3 instead of 5 and must fail at the ordered page assertion. No Lean or Quint contract models this script or its traffic.

## CONNECT-R64-001

**Check defect, verify:notion-write.** tests/notion_write/cases.py:713–738,938–981 passes None for “ids alone”. fake_notion.py:117–127,161–166 Fake.store always emits object, id and type. odin/connectors/notion/publish.odin:325–337,455–485 appended requires exact pending cardinality and fresh valid IDs, checks type when supplied and calls take_id with typed false. Typed listings remain mandatory.

In cases.py retain the default typed case under an accurate label and the resegmented case. Add an explicit first pending PATCH edit replacing each result by a fresh single-key id object. Capture the final serialized answer body in published after editing, independently compare its decoded results to the ordered IDs actually stored under the new page, and check the two subsequent PATCH paths, [2,1,1], successful status and normalized tree. Refuse missing id, missing row, extra row, malformed, duplicate and already-bound page ID via refused_after with BAD_RESPONSE/6, partial progress, exact incomplete state and no later writes or listings. A fresh unseen valid ID has no independent expected value in the decoder. Do not demand it infer a swap from opaque IDs alone. Retain shown-content reversal checks. Force typed=true only at appended's pending take_id call in scratch. Record the false refusal of the literal body and clean acceptance on restoring false. Require the new success assertion to kill that fault. Keep Publish.lean chunks_keep_everything, chunks_within_limits and cut_keeps_order. They do not establish wire identity and there is no corresponding Notion Quint transition.

## CONNECT-R69-001

**Check defect, verify:apple-read.** tests/apple_read/check.py:51–62 Result.failed checks status/code and reads message. search_growth.refused at 404–408 and search_reply_growth.refused at 509 onward can accept partial data alongside them. odin/connectors/apple/cli.odin:61–74 render_failure and apple.odin:166–167 define the exact reaped read failure.

Add a local growth assertion in this Python file used for both refusal paths. Keep failed and traffic assertions. Require exit 2, empty stderr for these clean fake runs, and exactly one LF-terminated stdout line matching the literal compact object in field order ok=false, code and message. FILE_TOO_LARGE uses “The result is larger than the limit.” and CONFLICT uses “The list changed while it was read. Start again without --after.” Compare bytes to catch duplicate keys, injected values and additional output. Do not narrow unrelated unreaped or write failures. Feed otherwise correct Result streams carrying a page under data, a sibling page, items or next_cursor alone, a nested error with page, leaked snippet in message, duplicate key and trailing second page. Require the precise shape rejection for parseable mutants. Trailing JSON already fails parsing. Keep exact byte-limit success, one-byte-over refusal, exact snippet and no later read/search. No model covers rendered Apple error bytes.

## REQ-connect-13

**Driver gap, verify:package-github and verify:package-store-sync.** tests/package_github/driver/main.odin:64–72,138 wires a string-only callback. Production odin/cmd/noko/package_store_darwin.odin:247–251,315 returns pkglocal.Download with result.published on refusal. odin/pkgstore/local/source_darwin.odin:458–492 github_archive retains the stage, reports recovery and exits before caching. work_destroy:95–104 skips it. Publication here means a failed download that left the name visible. A successful download followed by invalid archive validation still uses ordinary cleanup.

Mirror the production callback and wiring in the driver. Pass real errors including published and preserve the nonempty message fallback. Add a config-only flag in Config and Host defaulting off. Only after a successful loopback fetch to the supplied target, synthesize the connector result .File with published=true before normal conversion to Download. This cuts at the callback boundary with real bytes and real github_archive. It does not simulate a physical crash or prove directory sync. github.odin:101–102,124,171 and github_test.odin:76–125 cover mapping and the separate save probe. Preserve transport isolation and driver_rules.

In tests/package_github/check.py extend Case.drive:235 and whole_repository:301 using a distinct private project. Pin the exact served ZIP in Hub.bytes, retain the same bytes for comparison. Exercise an actual prepublication 404 first with Case.refused, no residual or state changes. Then enable the cut and require one redirect chain, exit 1, empty output, exact unsynced message with the unverified directory suffix and exactly one real direct stage beneath the private tmp, containing only regular source.zip with identical bytes. Check Case.state unchanged and no journal. Reopen by invoking a fresh driver with the same project, home and tmp, cut off. Require fresh requests, successful install, lock, rows and shipped list, unchanged old directory/file identities and bytes, no new residual. Use drive and explicit assertions here so ok/refused retain their zero-leftover contracts. Let private fixture cleanup own the residual.

Reverse only the retained guard in work_destroy in a scratch copy. Require the old GitHub selection to miss unconditional removal and the new one to fail on missing stage. Also drop published at the driver boundary and require recovery diagnostic failure. **Counterevidence**: local/durability_darwin_test.odin:429,642–683 already asserts retention of replaced bytes through published_download_cases. Record that independent detection separately and leave overall novelty open. Preserve Pkgstore.lean refused_keeps, refusals_preserve, model.qnt inv and replay. Logical store invariance alone says nothing about residual bytes.

## SYS-R210

**Product defect, verify:specialist-serve and verify:matrix.** odin/cmd/noko/specialist_exec_darwin.odin:515–528 spec_run has already called host.settle_run. When no prior reason exists and diagnostic concatenation fails, the fallback still returns .Failed. specialist_pass_darwin.odin:105–121 spec_live_execute latches only .Broken. At 265–271 the drive stops the current queue, but a successful scratch-to-pass clone returns a nonfatal reason. At 291–295 spec_queued_pass therefore reports broken=false. spec_matrix_jobs at specialist_exec_darwin.odin:765–777 can settle cancellations, renew and deliver. Later queued jobs already stop on an ordinary failure. The bug is permission for subsequent Matrix effects.

Change specialist_exec_darwin.odin only in production. Add a diagnostic-only allocator to Spec_Faults:79, read only when configured by tests, otherwise use the existing temporary allocator. Pass it to that concatenate only. On allocator error or empty result return task_id, .Broken, INCOMPLETE_REASON immediately. Document .Broken at 439 as fatal including memory loss. Keep the already committed failed job, ordinary populated diagnostic and .Failed path intact. No second settlement, rollback or new enum. The existing live.broken bit and early return propagate this independently of text. Keep pass cloning and its own failure handling. One-shot execution still refuses and specialist_service_darwin.odin:107–117 treats .Broken as fatal. Cleanup of locks, plans and scratch remains mandatory.

Extend specialist_pass_darwin_test.odin:397–428,659–719 under specialist_pass_delivers_after_a_failed_job_only and specialist_matrix_does_nothing_after_a_fatal_job. Reuse Pass_Fixture, RUN_FAILS, counted_settle, count_delivery and tracking allocator. Use fresh stores for a direct queued pass and for pass through spec_matrix_jobs. Inject one fail-once allocator at the diagnostic, count the hit and allow subsequent cloning. Require broken=true with unchanged fallback, a failed at version 3, b queued at 0, c cancel_requested at 1, zero executed successes, post-pass settlements and deliveries. Compare durable job/outbox state through the second handle before any draining observer. Count final lease renewal through a test-only observer immediately before the final forced renewal if needed to distinguish writes from legitimate earlier renewals. Require zero after the cut. Check no leaked plan, lock or invalid free, clear hooks and resume without rerunning a. Keep ordinary failure with detailed reason, one settlement and one delivery, plus the separate reason-clone OOM control at 786–805. Mutate only .Broken back to .Failed on the cut, retaining identical text. Require failure of the fatal bit and downstream effect counters in independent rows. Keep Specialist.lean settled_is_stable, at_most_one_effect and settle_never_relaunches, specialist/model.qnt, service.qnt inv and matrix.qnt inv with witnesses and production replay. They constrain settlement and authority. Native tests must establish the allocation cut.

## Verification plan

Use the completion roles, medium effort and both Codex speed modes disabled. Independent read-only design review precedes implementation. Independent implementation review must cover the same sealed commit as verification. Missing review stays open. No shared harness, inventory, findings, model or proof edits. Use private HOME and temp per run under confirmed internal roots, reuse the local Quint evaluator and Apalache before changing HOME for model checks. No providers, real credentials, UI, global changes or external links. Compare prepared inputs with gitlinks before any dependency attribution.

Use the following command with just affected tasks for focused work, batching compatible checks once. Reserve the complete command for sealed verification. Integration belongs to the coordinator.

~~~sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:notion-read verify:notion-write verify:matrix verify:specialist-serve verify:connector-host verify:apple-read verify:package-github verify:package-store-sync verify:safety
~~~

Keep ODIN_CHECK_RELEASE unset and take modes from scripts/check_modes.py. Use odin check for vetting including nil dereference, uninitialized and atomic access. Build only for execution or required artifacts. Keep fatal bad memory enabled, allocator sweeps, address and thread sanitizer coverage for new manual memory, callbacks or threading, thread owner comments and join-before-release. Record unavailable sanitizer runs as gaps. Keep binaries and traces under .raven. Use one foreground runner through exit. Record each exact command, revision, delta, input, selected count, expected and observed assertion, final exit and complete runner log path per ID, including clean and fault runs. No exploratory full suite.

---

# Separate evidence report — design baseline only

Revision as above. No prior review or matched gate logs were present in .raven/completion. The following local probes used the inherited internal build roots. Full probe commands and combined output are embedded here at docs/migration/p4audit-connectors.md under A, B and C. They are standalone discovery observations, not gate results. No candidate exists yet. All differential gate results, sanitizer runs and independent reviews remain open.

### A — lifecycle, literal identities, error envelope, pipe predicates and source counts

Expected safe close, bare IDs, rejected extra payloads and a unique LF frame. Observed the opposite for the held join, Fake.store, both parsed leaks and same-size substitution. The pipe portion uses OS pipes and the old count predicate, not the Odin runner. Source counts identify discarded closes, unchecked setup, separate fixtures, absent callback and fallback branch. These counts cannot establish native mutant survival.

~~~sh
set -e
root=$(mise exec -- python -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rmdir "$run"' EXIT
mise exec -- env HOME="$run" TMPDIR="$run" TEMP="$run" TMP="$run" python -B - <<'PY'
import sys, threading as t, json, runpy, pathlib, types, os
sys.path[:0]=['tests/connector_base','tests/notion_write']
from server import Server
from fake_notion import Fake
s=Server.__new__(Server)
s.stop=t.Event()
s.listener=types.SimpleNamespace(close=lambda:None)
s.acceptor=t.Thread()
s.acceptor.start()
release=t.Event()
h=t.Thread(target=release.wait)
h.start()
s.threads=[h]
h.join=lambda timeout:None
try:
 s.close()
 print("close returned, handler live",h.is_alive())
finally:
 release.set()
 t.Thread.join(h)
f=Fake()
print("PATCH result keys",sorted(f.store(f.root(),[dict(type="paragraph",paragraph={})])[0]))
a=runpy.run_path('tests/apple_read/check.py')
for k in ['data','page']:
 d=dict(ok=False,code='FILE_TOO_LARGE',message='The result is larger than the limit.')
 d[k]=dict(items=['leak'],next_cursor='cursor')
 a['Result'](types.SimpleNamespace(returncode=2,stdout=json.dumps(d).encode(),stderr=b''),'').failed(d['code'],2)
 print('accepted',k)
for line in [b'yyyy\n',b'yyyy!',b'yyyy',b'yyyy\n!']:
 r,w=os.pipe()
 os.write(w,line)
 os.close(w)
 b=os.read(r,4096)
 print(line,len(b)==5 and b.count(b'y')==4,os.read(r,1))
 os.close(r)
for file,terms in [
 ('odin/cmd/noko/specialist_matrix_darwin_test.odin',['defer posix.close','defer if copied']),
 ('odin/connectors/host/host_darwin_test.odin',['buf := make([]u8, 2 * DIGEST_BYTES','lock, _ := strings.replace(PINS_LOCK']),
 ('tests/apple_read/check.py',['"the page behind an oversized hit"','page(sparse,']),
 ('tests/package_github/driver/main.odin',['github_download','github       = github_service']),
 ('odin/cmd/noko/specialist_exec_darwin.odin',['else INCOMPLETE_REASON','return task_id, .Failed, reason','if broken {return reason}'])]:
 src=pathlib.Path(file).read_text()
 print(file,[src.count(term) for term in terms])
PY
~~~

Complete output, exit 0

~~~text
close returned, handler live True
PATCH result keys ['id', 'object', 'type']
accepted data
accepted page
b'yyyy\n' True b''
b'yyyy!' True b''
b'yyyy' False b''
b'yyyy\n!' False b''
odin/cmd/noko/specialist_matrix_darwin_test.odin [10, 1]
odin/connectors/host/host_darwin_test.odin [1, 2]
tests/apple_read/check.py [1, 3]
tests/package_github/driver/main.odin [0, 1]
odin/cmd/noko/specialist_exec_darwin.odin [1, 1, 1]
~~~

### B — production Notes script in fake JavaScriptCore world

Expected identical ordinary controls and divergence only on the mixed fixture. False means clean and True means double advancement. Last columns are selected ID and candidate count. This exercises the script directly, without the CLI cursor layer.

~~~sh
set -e
root=$(mise exec -- python -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rmdir "$run"' EXIT
mise exec -- env HOME="$run" TMPDIR="$run" TEMP="$run" TMP="$run" python -B - <<'PY'
import runpy,json,re,pathlib,subprocess,os,tempfile
a=runpy.run_path('tests/apple_read/check.py')
src=pathlib.Path('odin/connectors/apple/scripts.odin').read_text()
def part(name):return re.search(name+r' :: [^`]*`([^`]*)`',src)[1]
js=part('SCRIPT_HEAD')+part('NOTE_OF')+part('NOTES_SEARCH')+part('SCRIPT_TAIL')
for kind,hits,offset in [('adjacent','AB',1),('sparse','xAxBxCxDx',2),('mixed','xAxBxCxDx',2)]:
 world=a['notes_world'](*[a['note'](str(i),'other' if x=='x' else a['repeated']('needle','z',a['NOTE_LIMIT']) if x=='A' and kind!='sparse' else 'needle') for i,x in enumerate(hits)],count_bodies=True)
 inp=dict(first=1,offset=offset,limit=a['NOTE_LIMIT'],output=a['REPLY_LIMIT'],query='needle')
 for bad in (False,True):
  script='const input='+json.dumps(inp)+';\n'+(js.replace('hits++ < input.offset','(hits += body.length > input.limit && input.offset > 1 ? 2 : 1) <= input.offset') if bad else js)
  with tempfile.NamedTemporaryFile(mode='w',suffix='.js') as f:
   f.write('const world='+json.dumps(world)+';\n'+pathlib.Path('tests/apple_read/world.js').read_text()+'\nprint((0,eval)('+json.dumps(script)+'));')
   f.flush()
   p=subprocess.run([runpy.run_path('tests/apple_read/fake_osascript.py')['JSC'],f.name],capture_output=True,check=True)
   print(kind,bad,json.loads(p.stdout)['value']['items'][0]['id'],p.stderr.count(b'EVENT candidate '))
PY
~~~

Complete output, exit 0

~~~text
adjacent False 1 2
adjacent True 1 2
sparse False 5 8
sparse True 5 8
mixed False 5 8
mixed True 3 6
~~~

### C — isolated failed diagnostic branch

Expected .Broken on nil allocation. Actual fallback text passed and fatal state failed. This extracts the current branch with fixed code text. It does not run the store or delivery lane.

~~~sh
set -e
root=$(mise exec -- python -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rmdir "$run"' EXIT
mise exec -- env HOME="$run" TMPDIR="$run" TEMP="$run" TMP="$run" python -B - <<'PY'
import os,sys,subprocess,pathlib,tempfile
sys.path.insert(0,'scripts')
import check_modes
src=pathlib.Path('odin/cmd/noko/specialist_exec_darwin.odin').read_text()
branch=src.split('case .Failed:')[1].split('case .Completed:')[0].replace('flowrun.code_text(result.code)','"failed"')
with tempfile.TemporaryDirectory(dir='.raven') as d:
 p=pathlib.Path(d).resolve()
 (p/'probe.odin').write_text('''package main
import "core:testing"
import "core:strings"
import "core:mem"
import "core:fmt"
INCOMPLETE_REASON :: "specialist workflow did not complete"
End :: enum {Broken,Failed}
probe :: proc() -> (string,End,string) {
 task_id := "a"
 reason := ""
 context.temp_allocator = mem.nil_allocator()
 '''+branch+'''
}
@(test)
cut :: proc(t:^testing.T) {
 _,end,reason := probe()
 testing.expect(t, reason == INCOMPLETE_REASON)
 testing.expect(t, end == .Broken, "diagnostic lost but end is still Failed")
}
''')
 r=subprocess.run(['odin','test',str(p),check_modes.tool(),'-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true','-out:'+str(p/'test')])
 sys.exit(r.returncode)
PY
~~~

Complete output, exit 1

~~~text
[INFO ] --- [2026-12-26 23:56:12] Starting test runner with 1 thread. Set with -define:ODIN_TEST_THREADS=n.
[INFO ] --- [2026-12-26 23:56:12] The random seed sent to every test is: 60447765332750. Set with -define:ODIN_TEST_RANDOM_SEED=n.
[INFO ] --- [2026-12-26 23:56:12] Memory tracking is enabled. Tests will log their memory usage if there's an issue.
[INFO ] --- [2026-12-26 23:56:12] < Final Mem/ Total Mem> <  Peak Mem> (#Free/Alloc) :: [package.test_name]
[ERROR] --- [2026-12-26 23:56:12] [probe.odin:25:cut()] diagnostic lost but end is still Failed

Finished 1 test in 1.591ms. The test failed.
 - main.cut 	diagnostic lost but end is still Failed

~~~
