# Local operations in Noko

Open **Noko → Open Noko → Operations → Local operations**. The catalog lists the
active profile’s user and project workflow bindings from
`~/.noko/nokoapp/instances`. A fresh installation without a profile catalog
uses the implicit `default` profile. Choose a binding to see its Run action
and retained executions. **Overview** returns to the run counts, attention
list and supervisor service log.

## Prepare and run a binding

For example, create and select a private definition with workflow ID `report`.
Use the private instances store of the app and replace the absolute definition
path with your own.

```sh
I="$HOME/.noko/nokoapp/instances"
F="/absolute/private/report.json"
noko instance create --store "$I" --profile default --scope user --identity nightly --workflow report --definition "$F" --display-name Nightly --if-revision 0
noko instance reload --store "$I" --profile default --scope user --identity nightly --if-revision 1 --definition "$F"
```

Select **user / nightly · report**, then **Run selected local instance**. The
confirmation shows the profile, scope, identity, workflow, instance revision
and proposed session. **Cancel**, Return and Escape dismiss the confirmation.
Click **Confirm Run** to authorize that session and consent to a cancellation
request for this launch when the app quits. Closing or hiding the window
leaves the job with the running app. Changing profiles hides the previous
profile’s detail.

A local Run requires a selected compute definition and the app’s private
invocation owner. Agent steps need the CLI’s explicit launch grant. A grant
for reading status does not authorize execution. The screen may show:

| Message | Meaning |
| --- | --- |
| Reload this instance in the CLI before running. | The live instance revision has no selected definition. Use the current revision when reloading. |
| This plan requires an agent grant. Local Operations runs compute only. | Use the existing agent-aware CLI operation when you can supply its grant. |
| UnsupportedSettings | This binding has settings that the local instance execution path refuses. |
| The request is stale or unavailable. Refresh and select again. | The address or its authority changed before the action could take effect. |
| Too many requests are waiting. Refresh to try again. | The request did not enter the action queue. |
| Unresolved custody. | A reservation exists. The desktop is waiting for confirmed terminal evidence and cannot offer a repeat while the reservation remains active. |

Confirmation addresses the displayed number. An identical retained request
opens its existing receipt. A consumed, expired, abandoned or mismatched
number is stale. After a completed launch, review the list and confirm a
fresh preview to run intentionally again. **Refresh**, Command-R and the
status-menu **Refresh** reread the current source.

For a held run, note its exact session, select the same binding in **Instances**
and verify that **Stop run** names that session in its confirmation. The first
accepted cancellation reason is retained. Ordinary completion may win a race
with Stop. Quitting asks only the owned, journaled launch to stop. If the feed
cannot physically join within the app’s three-second shutdown grace, the app
reports a service that did not stop. Check durable evidence on the next open.

## Inspect a receipt

Choose a session under **Retained executions**. **Run events** shows the
confirmed journal’s revision, event kind, step ticket and attempt where present,
outcome and terminal cause. **First** starts after 0. **Next** uses the displayed
next offset. An empty final page says **End of run events.** Use **Choose page**
to select a boundary of the same confirmed journal. The normal page holds up
to 32 rows and the event reader accepts 1–64. The first journal record is its
header and does not occupy a row.

A window reconnect in the same app process reauthorizes the page at the last
selected boundary. After restarting the app, select the retained session and
use **Choose page** to reach a boundary from its confirmed head. If authority,
the receipt or its chain changes, the screen clears the page and asks for a fresh
selection. External changes take effect on observation. The instance store keeps
100 settled executions per live binding and limits retained history to 4,096
rows per key. Compacted or retired entries lose their Operations links.

Run events contain only structural journal fields. They omit step input and
output, environment values, paths, provider details and backend event
payloads. The supervisor’s rotated log in **Overview** uses its own cursor.
For independent reads of the instance history, the same structural events and
recorded backend log classes, use:

```sh
noko instance executions --store "$I" --profile default --scope user --identity nightly --limit 100
S=1
noko session events "$S" --store "$I/run-$S" --after 0 --limit 2
noko session logs "$S" --store "$I/run-$S" --output json
```

Set `S` to the actual session. Compute executions can have no backend log
classes.
