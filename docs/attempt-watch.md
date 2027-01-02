# Watch local workflow attempts

Use `--stall-recovery` on `noko workflow run` to monitor local agent attempts in a durable run. Noko checks for new agent text while the attempt is active. A stalled Codex turn can receive a follow-up on its original connection. Noko can start a replacement after it confirms that the old turn ended, joined, and left no outstanding tool effects.

```sh
noko workflow run --store "$store" --run-id 7 --max-steps 12 --deadline-ms 60000 \
  --stall-recovery --stall-check-interval-seconds 1 --stall-threshold-seconds 3 \
  --stall-nudge-grace-seconds 2 --stall-max-nudges 1 --stall-max-handover-restarts 1 \
  --authorize-launch --watch-codex "$codex" --trusted-profile \
  --model "$configured_model" --workdir "$work" --home "$private_root" "$workflow"
```

Use a canonical absolute executable path, a private working directory and a private root inside it. Noko creates a fresh child directory for each Codex dispatch. The model comes from your configuration. The existing `--authorize-launch --claude` grant works for one-shot Claude attempts, which can use the rerun path. Each node's admitted sandbox still applies.

| Option | Default | Meaning |
| --- | --- | --- |
| `--stall-check-interval-seconds N` | 30 | Maximum interval between stall checks |
| `--stall-threshold-seconds N` | 180 | Time without new text before stall recovery |
| `--stall-nudge-grace-seconds N` | 90 | Delivery time bound and grace after confirmed delivery |
| `--stall-strategy nudge\|rerun` | `nudge` | Try a follow-up on a live Codex turn, or proceed directly to stopping the old attempt |
| `--stall-max-nudges N` | 2 | Maximum follow-up claims per attempt, from 0 to 32 |
| `--stall-max-handover-restarts N` | 2 | Shared rerun and handover cap for the run, from 0 to 32 |
| `--stall-nudge-prompt TEXT` | `continue` | Nonblank UTF-8 text up to 4096 bytes, with no NUL |

Time options use positive decimal integers. The check interval must be at most the threshold, and the threshold must be below the workflow deadline. The `--max-steps` budget covers scheduler issues, follow-up claims and replacement reservations together. Follow-ups and replacements consume their units when committed. Reserve room in the budget for downstream steps and joins.

Use `--durable-window` immediately after the run ID for a durable-window plan. Ordinary plans can have sequential agent steps and static local fanout. A lone `--no-stall-recovery` selects ordinary execution. The older `--stall-seconds` and `--max-replacements` pair selects the legacy monitor and has its own syntax.

`workflow status` and `workflow cancel` use the store and run ID. To resume with launch authority, pass the matching grant and include `--durable-window` for a window run. Recovery uses the original sealed policy. A selected reservation that never dispatched may rotate to a fresh attempt. A dispatched attempt left open by an interrupted owner freezes as ambiguous on takeover. Noko does not resend an unresolved follow-up or restore a live provider session from disk.

The watch summary distinguishes observed starts, pending usage, missing cost and reported zero cost. The nudge prompt is stored in a private sealed input file. Keep the store private.
