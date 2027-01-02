# noko package

Create, install, run and publish workflow packages. `noko workflow package` is the same family.

## Commands

```text
noko package init DIR [--package-name NAME] [--overwrite] [--output text|json]
noko package validate PATH [--output text|json]
noko package list [--scope project|user] [OPTIONS]
noko package status [NAME] [OPTIONS]
noko package pack DIR [--destination FILE] [--overwrite]
noko package search [QUERY] [--scope project|user] [OPTIONS]
noko package registry add|list|remove|index [OPTIONS]
noko package publish SOURCE [--dry-run] [--yes] [--create-pr] [OPTIONS]
noko package install [SOURCE] [--locked] [--overwrite] [--no-dependencies] [OPTIONS]
noko package ci [NAME] [--source SOURCE] [--no-dependencies] [OPTIONS]
noko package update NAME [--dry-run] [--local-path DIR] [OPTIONS]
noko package remove NAME
noko package checkout NAME [--destination DIR] [--overwrite]
noko package sync [--scope user|project|all]
noko package run TARGET [--store DIR] [--input FILE] [GRANT]
noko package temp-run PATH [--store DIR] [--input FILE] [GRANT]
```

## Examples

```sh
noko package validate "$DIR"
noko package list --scope project --output json
```

## Synced workflows

Use `noko workflow list --source package` to find workflow IDs from synced installations.
User installations are visible across projects. Project installations are visible from their own
project. Use `--scope user` or `--scope project` on workflow reads to select an installation scope.
For packages with several workflows, start a unique visible ID with `noko run WORKFLOW_ID`. If
multiple visible sources provide that ID, the named run is refused.

## Registry reads

Use `--refresh --registry ID --authorize-registry` with `search`, `list` or `status` to refresh
one configured GitHub registry before the query. A cache miss alone does not start a refresh.

Use `noko package install NAME --registry ID --authorize-registry` to acquire a release from
the selected index when its package directory is absent. The lock records the release URL,
archive SHA-256 and package tree digest. Use `ci NAME --authorize-registry` or
`install NAME --locked --authorize-registry` to replay the locked archive, and
`update NAME --authorize-registry` to select a new release from the same registry.

## Notes

GRANT is `--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]`; an agent step
of `run` or `temp-run` starts only with it and has the access its step declares. `install`, `update`,
`remove`, `checkout` and `sync` change local files. `publish` can write a branch and a pull request,
so try `--dry-run` first. `noko package list --help` prints the options of the reading, `registry`, `pack` and `publish`
forms, and `noko package install --help` those of the installing and running ones.
The bare word `package` has no help form.
Exit 0 success, 1 failure, 2 usage. See `noko help workflow`.
