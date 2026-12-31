package guides

import spec "../connectors/wrike/spec"

WRIKE_GUIDE :: `Wrike Connector

Register a private, owner-bound policy and separate reader, writer or admin profile:
  noko connector wrike auth login --account NAME --host HOST --role ROLE --policy FILE
  noko connector wrike auth status --account NAME
  noko connector wrike auth refresh --account NAME
  noko connector wrike auth logout --account NAME

Pinned hosts are www.wrike.com, app-eu.wrike.com and app-us2.wrike.com.
OAuth prints a sign-in URL for this invocation. Finish through its loopback callback.
Use --token-file FILE at login for a separately bound opaque token profile.

Read a closed GraphQL document with exact grants for every root:
  noko connector wrike query DOCUMENT --account NAME --grant OP [--operation NAME] [--variables-file FILE]
  noko connector wrike query-file FILE --account NAME --grant OP [--operation NAME] [--variables JSON]
  noko connector wrike operation OP --account NAME --grant OP --variables JSON [--select FIELDS]
For download, supply the approved destination and --sink-grant with that exact path.

Preview one write with --plan. Repeat its operands with --apply ID --confirm DIGEST.
Use --status ID with only the account and grant to inspect a saved attempt.
A separately approved reader can reconcile a correlated write with --reader-account and --reader-grant.
For enrolled specialist events, give --tracker-event ID and --tracker-policy FILE
with tasks.create or tasks.update. Apply records approval. Specialist serve delivers it.
See docs/connectors/wrike-tracker.md for enrollment and recovery.
See docs/connectors/wrike.md for policy and workflow setup.

`

wrike_help :: proc(output: []u8, selected := spec.ID.Invalid) -> (string, bool) {
	used := 0
	add :: proc(buf: []u8, at: ^int, text: string) -> bool {
		if len(text) > len(buf) - at^ {return false}
		at^ += copy(buf[at^:], text)
		return true
	}
	if selected == .Invalid && !add(output, &used, WRIKE_GUIDE) {return "", false}
	for index in 1..=spec.COUNT {
		row := spec.get(spec.ID(index))
		if selected != .Invalid && row.id != selected {continue}
		for text in ([?]string{"  noko connector wrike ", row.name, " --account NAME --grant ", row.name,
		                       spec.syntax(row.id), "\n"}) {
			if !add(output, &used, text) {return "", false}
		}
		if row.id == .Tasks_Create || row.id == .Tasks_Update {
			for text in ([?]string{"  noko connector wrike ", row.name, " --account WRITER --grant ", row.name,
			                       " --tracker-event ID --tracker-policy FILE (--plan | --apply ID --confirm DIGEST)\n"}) {
				if !add(output, &used, text) {return "", false}
			}
		}
	}
	return string(output[:used]), used > 0
}

// Only the additive operation index displays this section.
WRIKE_WORKFLOW_HELP :: `
Saved workflows use the catalog snapshot and exact step ID.
Use --plan --snapshot TOKEN --step STEP to review a saved effect.
A correlated effect requires its separate reader account and operation grant.
Run and resume require the same explicit connector rights.
See docs/connectors/wrike.md for saved workflow examples.
`
