set -eu
mise run noko:raven
mkdir -p .raven/noko-flowrun-reference
git archive --format=tar --output=.raven/noko-flowrun-reference.tar 3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7 crates/core/noko-runner/src crates/core/noko-workflow/src
tar -xf .raven/noko-flowrun-reference.tar -C .raven/noko-flowrun-reference
