set -eu
mise run noko:raven
mkdir -p .raven/noko-flowapi-reference
git archive --format=tar --output=.raven/noko-flowapi-reference.tar 3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7 crates/services/noko-server/src/workflow_ops.rs crates/sdk/noko-tool-kit/src/graphql
tar -xf .raven/noko-flowapi-reference.tar -C .raven/noko-flowapi-reference
