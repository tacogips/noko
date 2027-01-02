# Shell form of scripts/check_modes.py. Source it: . scripts/check-modes.sh
# ODIN_CHECK_RELEASE=1 runs both modes, unset or empty compiles with -o:none only,
# anything else is an error. It uses builtins only and starts no process.
case "${ODIN_CHECK_RELEASE:-}" in
  '')
    check_release=
    check_modes=none
    check_flags=-debug
    check_tool=none
    check_plain=-o:none
    check_noko=.raven/check/noko
    ;;
  1)
    check_release=1
    check_modes='none speed'
    check_flags='-debug -o:speed'
    check_tool=speed
    check_plain=
    check_noko=.raven/bin/noko
    ;;
  *)
    echo "ODIN_CHECK_RELEASE must be 1, or unset or empty, got '$ODIN_CHECK_RELEASE'" >&2
    exit 2
    ;;
esac
