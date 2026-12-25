# noko model

List models and choose the default model of each route. `list` and `show` read the private models
file and the provider records of a profile. No model name is built in.

## Commands

```text
noko model list [--provider NAME] [--output text|json] [PROFILE]
noko model show ID [--output text|json] [PROFILE]
noko model refresh --route ROUTE [--source SOURCE] [--authorize-launch --codex ABS] [--credential-fd FD]
noko model default set --route ROUTE MODEL
noko model default show [--route ROUTE] [--output text|json]
noko model default clear --route ROUTE
```

## Examples

```sh
noko model list --output json
noko model default set --route codex "$MODEL"
noko model default show --route codex
```

## Notes

PROFILE is `--profile-dir ROOT --profile NAME [--actor ACTOR]`. Only `refresh` starts a program or
uses the network, and `default set` and `clear` write the models file. A command that starts an agent
without `--model` uses the default and refuses when there is none. Routes, sources and grants are in
`noko model --help` and `noko model refresh --help`.
Exit 0 success, 1 failure or unknown model, 2 usage.
