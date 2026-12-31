# Offline desktop delivery command

`noko-desktop-delivery` prepares and observes an unsigned macOS arm64 desktop
bundle inside a private run. `Noko.app` contains the native app, the `noko`
CLI and the adjacent `noko-storage` worker. The command supports build, stage,
inspection, dry packaging, status and reviewed changes to the private
installation tree. Use `--help` without starting the launcher.

## Start a private run

Use the foreground launcher at
[`odin/cmd/noko-desktop-delivery/offline_launcher.py`](../../odin/cmd/noko-desktop-delivery/offline_launcher.py)
with Python 3.11 or later on the Darwin arm64 host. Resolve the repository's
build root before starting the launcher. Supply the coordinator-built command
and two separately reviewed, private, prepared input directories. A run that
only observes an empty installation can start with just `--command` and
`--build-root`.

```sh
build_root=$(python3 -B scripts/odin_paths.py)
python3 -B odin/cmd/noko-desktop-delivery/offline_launcher.py \
  --command "$delivery_command" --build-root "$build_root" \
  --source "$reviewed_source_export" --source-digest "$reviewed_source_digest" \
  --toolchain "$reviewed_offline_toolchain" --toolchain-digest "$reviewed_toolchain_digest" \
  --revision "$reviewed_source_revision" \
  --icon "$reviewed_icon" --icon-digest "$reviewed_icon_digest"
```

The digests for the two directories are the canonical snapshots from
`desktopdelivery/local.snapshot_digest` over the prepared trees. Compute and
review them before authorizing a build. The source export holds the pinned
dependencies and `VERSION`. The toolchain holds the pinned compiler,
libraries, offline SDK and tools. The optional `--fixture-versions` permits
synthetic versions in check builds. The repository requires an independently
reviewed ICNS for staging. It has no approved production icon to use as a
default.

Keep the same trusted launcher alive across commands. It prints its private
run location, then reads one JSON object per line. It holds an exclusive
lifecycle lease, opens the workspace and installation parent, and starts a
fresh command process for each request. Keep all app, CLI and worker activity
under that same foreground owner. Finish and join every such process before
asking for another delivery operation. The test consumer follows this rule
when it runs the product under a synthetic profile. Run in an offline
environment with the reviewed offline inputs under your exclusive custody.

The launcher creates separate `home`, `config`, `data`, `state`, `cache`,
`scratch`, `workspace` and `install` directories. A command uses descriptor
3 for the workspace, 4 for the installation parent, 5 for the private grant
channel and 6 for the run. Build additionally borrows source and toolchain
descriptors 7 and 8. The launcher presents independently pinned identities
over the channel and consumes each grant over the same per-process channel
while the native adapter holds its lock. Use the launcher controls to
authorize a request. A preview digest is public.

## Operate the command

Enter commands as JSON argument arrays. `authorize` is an explicit decision
by the launcher operator for a build, stage or reviewed apply. Use lowercase
pins in the form `generation:digest`. The command returns state and review
tokens as lowercase hexadecimal. Copy them from the output for the current
run. The launcher wraps the command exit code, stdout and stderr in its own
JSON response.

```json
{"args":["build","--version","1.2.3","--build-number","1"],"authorize":true}
{"args":["stage","--build","BUILD_PIN"],"authorize":true}
{"args":["inspect","--bundle","BUNDLE_PIN"]}
{"args":["status"]}
{"args":["install","--bundle","BUNDLE_PIN","--expect","STATE"]}
{"args":["install","--bundle","BUNDLE_PIN","--expect","STATE","--apply","REVIEW"],"authorize":true}
```

Stage uses the reviewed icon and fixed metadata. Inspect and status check
the pinned data without launching the product. The bundle pin authenticates
the sidecar. The separate `tree_digest` describes the closed bundle tree.
Keep each staged sidecar available in the private workspace while its
generation is installed or retained for rollback.

Before an upgrade, exercise compatible reads for both generations against the
same isolated profile. Record the independently observed pair with
`"compatible":["CURRENT_PIN","BUNDLE_PIN"]` on the install preview and apply
requests. This is an attestation from the custodian who ran those checks.
Review the new plan with the current state and use its digest for apply.
The version and build number are independent. Use increasing build numbers
for different generations.

Preview `rollback --previous PIN --expect STATE` to exchange current and
previous. Preview `uninstall --expect STATE` to retire both managed
generations. Apply either with the exact reviewed arguments followed by
`--apply REVIEW` and with `authorize` set to true. The profile and its schema
have their own lifecycle. Binary rollback restores the previous bundle.

When the command reports outstanding recovery, retain the whole private run.
Use `recover --transaction ID --expect STATE` with the observed durable state.
Review the reported changes, then submit the same arguments with a fresh
review digest and explicitly authorize apply. A completed transaction may
return its recorded acknowledgement. An unknown slot or an unconfirmed
metadata write can fence the run. Retain that evidence for the owner to
inspect. End the foreground launcher after its last command returns.
The launcher leaves run teardown to the owner.

## Produce a dry package plan

Create a signing input inside the private workspace using the launcher
control. The `signing` value is a single leaf and the `text` is a bounded
configuration. Inputs are created exclusively. Start with the unprovisioned
fixture or use the synthetic Developer ID fields described in the
[dry packaging contract](desktopdelivery-dry-packaging.md).

```json
{"signing":"unprovisioned.toml","text":"mode = \"unprovisioned\"\n"}
{"args":["package","--bundle","BUNDLE_PIN","--dry-run","--signing","unprovisioned.toml"]}
{"args":["package","--bundle","BUNDLE_PIN","--signing","unprovisioned.toml"],"dry_setting":"1"}
```

Dry service actions are ordered requirements with pending results and redacted
references. A Developer ID plan can include planned entitlement bytes and a
commented DMG cask preview. The staged product remains unprovisioned and
passkeys remain unavailable. The preview carries no final image or checksum.
See the [approved offline scope](desktopdelivery.md#operator-surface-and-authority)
for the command's authority and the limits of the private run.

## Verification entry points

The coordinator builds the native command at `odin/cmd/noko-desktop-delivery`
and the sibling probe at `tests/desktop_delivery/command/sibling`. Run
the existing early-help consumer and the new foreground command consumer
using those binaries.

```sh
python3 -B tests/desktop_delivery/core/check_help.py "$delivery_command"
python3 -B tests/desktop_delivery/command/check.py \
  --command "$delivery_command" --build-root "$build_root" --status-only
python3 -B tests/desktop_delivery/command/check.py \
  --command "$delivery_command" --build-root "$build_root" \
  --source "$reviewed_source_export" --source-digest "$reviewed_source_digest" \
  --toolchain "$reviewed_offline_toolchain" --toolchain-digest "$reviewed_toolchain_digest" \
  --revision "$reviewed_source_revision" --sibling-consumer "$sibling_probe"
```

The full consumer requests two native builds. It verifies the closed bundles,
relocation under a path with spaces, worker sibling substitution refusal,
redacted packaging plans, lifecycle refusals and the install, upgrade,
rollback, return and uninstall sequence. It exercises the real CLI and
70,000-byte storage payload across the two generations. Keep the independent
interruption, recovery, mutation and platform probes from the design in the
coordinator's acceptance run.
