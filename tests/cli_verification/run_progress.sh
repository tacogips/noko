set -eu
python -B odin/runprogress/check.py
work="$RAVEN_RUN_DIR"
for mode in none speed; do
  cp "$1/production-$mode" "$work/rp-noko-$mode"
  cp "$1/driver-$mode" "$work/rp-driver-$mode"
  python -B tests/run_progress/check.py "$work/rp-noko-$mode" "$work/rp-driver-$mode"
done
