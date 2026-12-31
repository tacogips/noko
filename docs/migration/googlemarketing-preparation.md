# Prepare a private Google Marketing login packet

Design for independent review at `c4782643614557ac7b40af157486fecdff29ac01`.
This addresses only P2 `cliAssessment.connectorSetup` in the incoming integrated
browser gap report. Source inspection only. Implementation and verification are open.

## Decision and parity

Ship one local Darwin command in the installed CLI. It translates an explicit
owner decision and one private credential input into the existing login file.
The owner can check the inputs without writing anything. Only a separate,
unchanged login can install credentials.

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`crates/plugins/google-marketing/cli/src/auth.rs` (40–81, 139–236, 271–300)
selected private client configuration by profile, defaulted to Google Ads,
rejected scope overrides and offered browser suppression for state-checked
loopback PKCE. The practical loss is going from a client file to usable setup
without writing a program. [Current instructions](googlemarketing.md#accounts-and-policy)
stop at an Odin encoder. [Reviewed rules 4–5 and credential custody](socialnative.md)
translate profile to explicit alias and require separate owner authority.
Restore the file journey within those rules. Keep manual presentation even
when login omits `--no-browser`. Do not restore environment JSON, ambient
profile/token lookup, browser launch, retired binaries or arbitrary redirects.

**Invariant.** Every emitted packet represents exactly the approved alias,
role, provider identity, credential kind, scope set, rights, targets, roots
and ceilings. Its private tail is byte-identical to the checked input.
Preparation cannot establish identity, confer a grant, authorize a call,
inspect accounts, change a login or submit an effect. Failure never reports
success. No packet bytes reach a terminal, pipe, log or public result.

## Installed journey and help

Work in a fresh private directory owned by the invoking user (0700, no ACL).
Put the reviewed decision in `approval.json` and the downloaded Google client
file in `credential`, both private 0600 regular files. Use separate directories
for separate aliases. These are literal leaf names. No path search or shell
expansion inside Noko. Proposed literal help examples follow.

```sh
noko connector google-marketing prepare-login --check --read-grant approval.json --read-grant credential
noko connector google-marketing prepare-login --read-grant approval.json --read-grant credential --create-grant login.packet
noko connector google-marketing auth login --account mr --role google-ads:reader --no-browser < login.packet
```

Accept exactly the first two tails in that order for preparation. Each grant
authorizes only the named local file action. The owner selects the account
and product role inside the approval. Login independently selects them again.
No stdout on success, exit 0. Explain in `prepare-login --help` and `-h`
that check validates the would-be packet offline, create repeats every check,
and login is a separate step that can contact Google. Show the complete
decision format below, the three modes, file restrictions, explicit empty
target meaning and independent Ads developer requirement. Direct users to
family operation help for rights. Never print input values or client JSON.
Keep files private through login and remove sensitive copies under owner
control when done. Do not use shell variables, inline secrets or command
substitution. Never pipe a packet to login.

### Owner decision

Example with synthetic identifiers only. The owner must already know the
verified provider subject and approved client ID. A client file cannot supply
approval or prove the subject.

```json
{
  "version": 1, "approved": true, "owner": "local",
  "account": "mr", "role": "google-ads:reader", "mode": "pkce",
  "issuer": "https://accounts.google.com",
  "subject": "synthetic-subject", "client": "synthetic-client",
  "scopes": "https://www.googleapis.com/auth/adwords",
  "rights": ["google-ads.agency-search"], "targets": ["123"], "roots": [""],
  "limits": {"requestBytes": 262144, "responseBytes": 8388608,
             "fileBytes": 0, "requests": 1, "seconds": 120}
}
```

The private owner file is the existing trust boundary. The explicit assertion
records intent, it is no signature or defense against a compromised owner.
Require exactly these keys and types at both levels. Use `wire.object`
(strict bounded `soceffects.decode_json`) on 1–98304 bytes of approval
input. Reject unknown, missing or
duplicate members, invalid UTF-8, trailing data, noncanonical or overflowing
unsigned integers, nulls and coercions. Read byte limits as u64 and counts
and seconds as u32. Require literal version 1, true, `OWNER` and
`google.GOOGLE_SOCIAL_ISSUER`. No endpoints, raw credentials, scope switches
or alternative owners. No interpolation, trimming, sorting or deduplication.

* Use `socialauth.parse_auth(.Google_Marketing, {"login","--account",A,"--role",R})`
  with the full qualified role. This uses `auth.valid_name` and the indexed
  product role, distinct from the provider subject. Keep all nine profiles in
  [the account table](googlemarketing.md#accounts-and-policy). Require the
  exact canonical full `profile_info(profile).scopes` for bearer modes and
  check `scopes_allow` for every bearer right. AdMob reader requires both
  scopes. The four Ads roles remain distinct even with identical scopes.
* For every explicit local operation name use `spec.resolve`, `spec.get`,
  exact name equality, `googlemarketing.profile(row)` and
  `socialauth.Right{socialauth.Operation(row.id), row.name}`. Require one
  matching profile and origin across all rows and `profile_audience` for
  the kind. Never enumerate a role into grants. Reject unknown, qualified,
  planned, excluded and cross-role entries. The AdMob writer's sole local
  plan may be named under its catalog policy as today. It still consumes
  no credentials and enables no remote creation or saved operation.
* Require nonempty sorted unique rights and target sets, no wildcard.
  `socialauth/lease.odin:allow` tests membership independently. Approval
  covers **every combination** of those sets. Use separate aliases for
  narrower combinations. No automatic empty target. Accept an explicitly
  listed empty string only for account-wide listing (row shape `.Empty`)
  or bearer receipt status on an effect. Require a nonempty target for
  rows needing one unless provisioning status alone. For the local AdMob
  plan use its exact target account. Use the
  exact operands from `reader.build` and `bind_operation`, including customer
  and full removal resource, both inspection URLs, and manager and client
  where needed. Policy validation checks the allowed set, never claims an
  operand pair, grant or future action will pass runtime binding.
* Require exactly one empty root and zero file bytes. A filesystem root
  such as `/` is different from the empty file_root used by `need`.
  The preparation directory never enters the policy. Require approved
  ceilings to cover each row's `bounds` as compared by `need` (including
  three requests for link rows). Keep requests and seconds positive even
  for a local policy. Never enlarge ceilings or change execution caps.
* Construct `socialauth.Policy` with `POLICY_VERSION`, then call
  `socialauth.policy_encode(p, googlemarketing.catalog, a)`. Require
  `.Ok`, retaining all codec constraints including printable identifiers
  and targets up to 512 bytes, strict ordering, distinct IDs, 1–256 rights
  before catalog restrictions and at most 16384 encoded bytes. Never
  concatenate secret material into policy or implement another codec.

### Credential and packet bytes

| Approval mode | Policy kind | Packet mode | Private credential file |
|---|---|---|---|
| `pkce` | `.Bearer` | `pkce` | One Google OAuth client JSON document |
| `bearer-import` | `.Bearer` | `import` | Four LF-terminated fields |
| `developer-import` | `.App_Secret` | `import` | Four LF-terminated fields, Ads only |

For PKCE check strict single-object JSON with duplicate rejection, then
`google.client_parse` on the original 1–65536 bytes. Require `.None`,
matching client ID and the local `google.social_sign_in` path checks
(visible, starts with slash, at most 1024 bytes, no `%?#@`). Keep
`google/client.odin` authoritative for installed versus web, pinned Google
URIs, web secret, explicit numeric loopback redirect and installed bare
loopback fallback. Never reserialize the document or present a URL here.

For import reuse the family `take_line` and `decimal_size` rules. Exactly
Unix expiry, access token, optional refresh key, optional private client
secret, each ending in LF, then EOF. Require canonical decimal fitting i64,
no sign, no leading zero except zero, no CR or extra line. Require nonempty
access and `secret.visible` (ASCII 0x21–0x7e) and `secret.MAX_BYTES` (16 KiB)
per nonempty secret. Bearer expiry must exceed a positive current Unix time,
checked again at login. Developer input requires zero expiry, developer token
in the access slot, both optional lines empty and scopes exactly empty.
Require a separate alias, matching Ads role, subject, client and issuer when
used with the bearer. A single offline file cannot prove that pairing.
Preserve `phase_bind`, matching developer rights for each phase, independent
lookup reader and all related grants. Never derive a developer policy from
a bearer, grant lookup automatically or claim Google introspected a developer
token.

Build in bounded private memory, checking remaining capacity before each copy.
Use exactly `noko.google-marketing.login.v1\nMODE\nN\nPOLICY\nTAIL` where N
is canonical decimal byte length of POLICY alone. TAIL is the full credential
file, no extra newline. Limit the complete file to 96 KiB. Before either
success parse the constructed framing using the same line and decimal helpers,
check exact offsets, mode, separator and tail, and `policy_decode` with
`OWNER` and `catalog`. Compare every field and vector by value to the
approval. Check-only discards the result. Never invoke `private_login` to
validate. The existing login reader and all previously accepted v1 packets
remain unchanged.

## File custody and refusals

Validate the complete CLI before I/O. Pin `.` as a directory descriptor
with CLOEXEC and check `intentstore.private_directory`. Use only the fixed
leaves relative to it. Open inputs read-only, NOFOLLOW, NONBLOCK and CLOEXEC,
check `private_input_stat` before allocation and after `read_open`, enforcing
effective UID, regular 0600, one link, no extended ACL and bounded positive
size. Validate approval before opening credential. Check descriptor and
no-follow directory entry identity, size, mtime and ctime around reads and
again before publication. Compare a full digest of each pinned snapshot with
a bounded reread before finalization. Keep immutable checked bytes. Reject
substitution, aliases, short reads, growth, closed or unsafe descriptors and
directory drift. Neither shell redirection nor FD 0 can prove the original
path was symlink-free. Preparation opens its own leaves. Login retains its
existing descriptor checks.

Use `intentstore.publish_guarded` in `intentstore/files_darwin.odin` with
a synchronous final identity check and checked input closes before linking.
Check-only closes inputs itself. Track remaining descriptors for cleanup
on every failure. Preserve exclusive private staging, full file sync,
no-replace link, owned staging cleanup and directory sync. Close the directory
and check errors before returning. A false result or late close error can
leave a complete file or private staging residue. Return failure, warn
generically to inspect privately and never overwrite, delete an ambiguous
entry, auto-retry or start login. No partial final file. No output leaf or
staging in check mode.

One synchronous owner holds buffers and descriptor state through the guard.
Use a bounded zeroed-on-release arena for private parsing, check allocation
and growth, borrow only until cleanup. Destroy decoded vectors with
`policy_destroy` before wiping their backing bytes. Call `google.client_destroy`
for the owned config. Explicitly wipe approval, credential, packet, encoded
policy, scratch and rereads before freeing with their original allocators.
No owning struct copies, escaping slices, background work or deferred result
changes.

Exit 2 for malformed CLI, missing, duplicate, mismatched or extra file grants,
mixed modes, scope, endpoint, token, client, paid, grant, workflow or other
flags. Exit 1 for unsafe or invalid private data, allocation, I/O or output
failure. Use fixed diagnostics only, without argument, parser, path, identifier
or secret interpolation. No environment credential or endpoint selection.
Keep existing auth exits, including invalid arguments 2. Client JSON alone
on login stdin remains refused. Existing login can open its private store
before packet refusal. Preparation must never call `open_host`, read HOME
for storage, open a journal, start transport, bind a listener, invoke a
provider or launch a browser.

## Minimal integration and compatibility

* In `odin/connectors/registry/family_googlemarketing.odin` add one
  `Social_Command` with words `{"prepare-login"}` and empty operation,
  plus a short family guide pointer. In
  `odin/cmd/noko/connector_googlemarketing_darwin.odin` extend
  `googlemarketing_local_help` and the local switch before `marketing.parse`.
  Point auth help to preparation. Use the existing exact three-word help
  callback. Add `odin/connectors/googlemarketing/googlemarketing_prepare_darwin.odin`
  for a synchronous family entry taking the tail and allocator, returning
  a closed result for CLI mapping, with private parsing and file helpers.
  Reuse existing family dependencies. Update the setup section of
  `docs/migration/googlemarketing.md` with the installed examples.
* A nested `auth prepare` registration conflicts with prefix rejection in
  `registry/social.odin:social_metadata_valid`. The early help router in
  `cmd/noko/connector_social_darwin.odin` requires exact local words, and
  `googlemarketing_policy.odin:auth_args` normalizes at most eight arguments
  to the shared five-word `socialauth/cli.odin:parse_auth`. Neither that
  parser nor the service operation parser accepts preparation. Leave them
  closed. Preserve bare auth help, aliases, qualified and unqualified roles,
  matching product selection, default Ads, login-only optional
  `--no-browser`, status, refresh and logout. Help with operands, malformed
  help and `prepare-login --help --operation` remain usage errors without
  dispatch.
* A root verb or discovery row would violate [the reviewed discovery
  contract](native-social-discovery.md), `production_registry_join_test.odin`
  and `tests/socialnative/discovery.py`. Keep root help byte-stable (181),
  legacy services (36, index 36 refused), social start 217, 499 operations,
  52 schema-only refusals, Marketing 42 and both exclusions. No changes to
  `main.odin`, operator tables, saved steps, registry validation, inventory,
  general `noko google auth`, Google Service roles or its 22 operations.
  Keep local auth separate from Google Ads network `.validate` operations,
  offline plans, preview, apply and status. No new grantable name.
* Login still runs `social.run_auth` with `marketing.private_login`.
  PKCE retains `google.social_sign_in`, manual presentation, state, single
  callback and exchange. Import retains `secret.make_secret`, `soc.observe`
  and `soc.login` with observed state, generation and login. Keep bearer
  tokeninfo subject, audience, scopes, issuer when present and expiry checks,
  auxiliary private verification, observed put, indexed role and stale
  approval fences. No change to credential record size or format.

## Acceptance for the coordinator

1. Extend `tests/socialnative/googlemarketing/driver/inventory_test.odin`
   inside the selected `registration_and_scope_inventory` test to assert
   the local selector and unchanged operations. Add package tests in
   `odin/connectors/googlemarketing/googlemarketing_prepare_darwin_test.odin`.
   Compare independently constructed typed policies and exact v1 bytes for
   installed and web PKCE, bearer and Ads developer import. Cover every
   role, wrong product, issuer, subject omission, wrong client, extra scope,
   mixed rights, stale expiry, noncanonical numbers, empty and wildcard
   targets, incorrect root, malformed JSON, redirects, line endings,
   limits at and over bounds, and every allocation failure. Exercise file
   races, links, ACL, wrong mode/owner, special files, changed snapshots,
   short I/O, sync/close errors and competing publication with no clobber.
2. Extend `tests/socialnative/googlemarketing/cli_probe.py` using the
   installed binary in isolated private HOME and cwd. Keep all existing
   assertions. Use the existing writable private fixture sandbox for create
   and the read-only sandbox for check and help. For stdin login cases use
   a local child helper retaining all Seatbelt denials and timeout.
   `discovery.CLI.call` fixes stdin to DEVNULL and expects empty stdout
   on failure, whereas `run_auth` can emit public failure status. Assert
   the actual fixed status separately without changing that shared helper.
   Require exact help, malformed tails, no store on preparation, no canary
   in outputs or failure logs, existing output unchanged and check-only
   no writes. Test raw-client refusal and old hand-built packets. Import a
   synthetic developer packet, status, logout and reopen. Exercise bearer
   PKCE, refresh and mismatch through injected fake Google peers in
   `tests/socialnative/googlemarketing/driver/main.odin` and
   `tests/socialnative/googlemarketing/probe.py` only, retaining manual
   presentation and zero real traffic. No production endpoint override.
3. Coordinator to check and vet `odin/connectors/googlemarketing`,
   `odin/connectors/registry`, `odin/cmd/noko` and the external driver
   with `-vet-nil-deref -vet-uninitialized -vet-atomic-access`. Run package
   and importer tests with fatal bad-memory checks, separate address and
   thread sanitizers for manual storage, and compare package dependency
   exports before and after. Registry must still import only the family
   spec for Marketing. Include `odin/{guides,operator,specialistmatrix}`
   and `odin/connectors/{apple,calendar,github,gmail,gmailwrite,googledocs,matrix,notion,publicworkflow,web}`
   in the registry importer checks.
   Retain `verify:completion-social` (googlemarketing-units, -probe, -cli,
   discovery and consumer), `verify:packages`, `verify:connector-base`,
   `verify:help-guides`, `verify:cli-matrix`, `verify:google-auth`,
   `verify:google-service`, `verify:safety` and `verify:check-modes`.
   Default checks use `-o:none`. Leave release mode and full integration
   to the coordinator. Record final exits and complete logs for each run.

No changed state machine, verified calculation, provider protocol or
publication primitive. Ordinary parser, custody and compatibility tests
cover this addition. No new Lean theorem, Quint model or replay change.
Retain all existing formal obligations, negative controls, bounds and
current-consumer replays. No gate result is claimed here.
