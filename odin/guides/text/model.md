# noko model

List models and choose the default model of each route. `list` and `show` read the private models
file and the provider records of a profile. No model name is built in.

## Commands

```text
noko model list [--provider NAME] [--output text|json] [PROFILE]
noko model show ID [--output text|json] [PROFILE]
noko model refresh --route ROUTE [--source SOURCE] [--authorize-launch --codex ABS] [--credential-fd FD]
noko model refresh pricing --route openrouter --source openrouter-models-api --provider P --model M --grant-provider P --grant-model M --profile-dir ROOT --profile NAME [--actor ACTOR] [--test-loopback PORT]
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

## OpenRouter pricing

Use the profile and actor that own the provider registration. The instance must
declare the exact model or serve the configured OpenRouter default. The model
must also be present in the recorded OpenRouter listing. The provider and model
grants must repeat the requested instance and model byte for byte.

For an offline fixture, start its keyless listener on the explicit port and
refresh the list before quoting. Run both commands with the same private HOME.

```sh
noko model refresh --route openrouter --source openrouter-models-api --test-loopback "$PORT"
noko model refresh pricing --route openrouter --source openrouter-models-api \
  --provider "$PROVIDER" --model "$MODEL" --grant-provider "$PROVIDER" --grant-model "$MODEL" \
  --profile-dir "$ROOT" --profile "$PROFILE" --test-loopback "$PORT"
```

The quote names the instance, exact model, listing source and revisions, and
includes the observation time and response SHA-256. The input and output
records describe USD per token in each direction. A known rate has a decimal
string amount with its original precision. A missing rate has `known: false`
and no amount. A supplied decimal zero has `known: true`.

A quote is read-only and applies to a single observation. A stale response or
a change in the owning profile, provider revision or listing requires another
explicit observation. The test port requires a `test-loopback` listing and
produces a `test-loopback` quote. The public source requires a matching
`openrouter-models-api` listing and stays gated pending corroboration of the
provider's rate units. A quote carries no launch grant.
