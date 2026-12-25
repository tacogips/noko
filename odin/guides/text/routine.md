# noko routine

Keep a local registry of recurring work. Active means eligible for simulation: no schedule or
service is registered and no workflow is launched.

## Commands

```text
noko routine create --routine-store ROOT --name NAME --task TEXT --workflow ID --catalog-token SNAPSHOT --request-id R (--every Nm | --schedule "*/N * * * *") [--criteria TEXT] [--policy P] [--queue-cap N] [--concurrency-cap N]
noko routine inspect ID --routine-store ROOT [--active A --queued Q]
noko routine list --routine-store ROOT [--status active|disabled|completed] [--workflow ID] [--limit N]
noko routine disable ID --routine-store ROOT --request-id R --expected-revision N
noko routine set-status ID active|disabled --routine-store ROOT --request-id R --expected-revision N
noko routine set-overlap-policy ID --routine-store ROOT --request-id R --expected-revision N (--policy P [--queue-cap N | --concurrency-cap N] | --clear)
noko routine complete ID --routine-store ROOT --request-id R --expected-revision N [--note TEXT]
noko routine delete ID --routine-store ROOT --request-id R --expected-revision N
noko routine serve --routine-store ROOT --once --read
```

## Examples

```sh
noko routine list --routine-store "$ROOT"
noko routine inspect "$ID" --routine-store "$ROOT"
```

## Notes

ROOT is an absolute private (0700) directory. R is 32 lowercase hex and repeats an exact retry.
P is skip, cancelRunning, queue or concurrent. Completion is terminal. See `noko routine --help`
and `noko routine serve --help`. Exit 0 success, 1 failure, 2 usage.
