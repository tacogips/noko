# Read topic details in Noko

Open **Topics** in the Noko app and select an active topic from the local
Topics store. The topic header offers **Upkeep history**, **Upkeep
suggestions**, **Look-around history**, **Look-around suggestions** and
**Memory**. Select a row under **Agents working** or **Finished agent tasks**
to open its receipt. When the task is still selected, **Receipt** opens it
again. A board card can take you to its task information. Details require a
row from the Topics store.

Use **Next** for the next page of the current job and tab. Each page shows up
to four entries. Scroll within the pane to see all its fields. **Back** or
Escape returns to the task list. Selecting a tab again starts with its first
page. A page cursor belongs to the selection that produced it and expires
when that selection is cleared.

## What you can read

- **Receipt** shows the topic, exact drone ID, local placement, stored state,
  cancel request, elapsed time, event count and stored and total answer bytes.
  Queued, starting and running receipts are marked unfinished. Truncated,
  cancelled, failed and unknown results keep their stored states. **Owner lost**
  means an active record no longer has a running owner. Reading it does not
  settle the task. Message, answer, detail and usage fields stay out of the receipt.
- **History** shows the sequence, occurrence, scheduled and fired Unix seconds,
  stage, outcome, attempt, event receipt and run when recorded. **Publication
  unknown** and **Terminal result unconfirmed** describe evidence still missing
  from the recorded state. Revoking permission to fire a job can leave the
  local owner's history available.
- **Suggestions** shows pending feedback for the selected job, with the
  occurrence, workflow, before and after settings and caps, base, policy,
  generation and digest. Resolve a suggestion through the existing topic job
  commands and reselect the tab to start at the first page.
- **Memory** shows the current revision, selected version and canonical entries
  under Instructions, Preferences, Notes and History. Text is displayed as
  written data after the topic memory redactor has checked it. The pane does
  not execute instructions or offer an export. Redaction checks recognized
  secret formats and literals registered with the host. The memory store keeps
  its limits of 500 entries, 4,000 bytes per field and 32 MiB per document.

Cancel, pause and resume remain separate controls. The detail tabs never ask
a job to run, accept or dismiss a suggestion, or change memory.

## Scope and retry

The app uses MainBot 1 in the private Topics store under
`$HOME/.noko/nokoapp/topics`. Receipts also require the matching private
drones store. The current local owner must have access to the exact active
topic. The active profile is checked when reading and a profile change clears
the selection. Switching profiles does not move the Topics or drones stores.

Details refresh while open, including polls where nothing changes in the
lists. The app clears detail when a read observes a denial, a busy store, a
policy change or a missing or damaged store. It cannot detect an external
change before a poll observes it. Selecting another topic, using **Refresh**
in the status menu, pausing, leaving Topics or closing the window clears the
current detail immediately. After reopening or resuming, select again.

**Detail unavailable. Select the topic or agent task again.** means the exact
subject or its authority could not be established. **The detail store is busy.
Select again to retry.** means a store was in use. When **Too many requests are
waiting. Try again.** appears, reselect after outstanding requests drain. Each
of these clears the old page and its cursor. The list can still show its last
successful read.

## Inspect the same subject from the CLI

Use the current topic policy revision for `P` and the receipt's drone ID for
`D`. Replace `upkeep` with `look-around` for the other job.

```sh
T="$HOME/.noko/nokoapp/topics"
noko drone status "$D" --output json
noko events schedules topic history --topics "$T" --bot 1 --topic topic:side --revision "$P" --job upkeep --limit 4
noko events schedules topic suggestions --topics "$T" --bot 1 --topic topic:side --revision "$P" --job upkeep --limit 4
noko memory topic show --topics "$T" --bot 1 --topic topic:side --revision "$P"
```

The drone CLI can return values outside the desktop receipt's projection.
