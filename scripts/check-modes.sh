# Shell form of scripts/check_modes.py. Source it: . scripts/check-modes.sh
# ODIN_CHECK_RELEASE=1 runs both modes, unset or empty compiles with -o:none only,
# anything else is an error. ODIN_CHECK_CONTROLS=1 and the release run also set
# check_controls, which guards every deliberate fault. It uses builtins only and starts no process.
case "${ODIN_CHECK_RELEASE:-}" in
  '')
    check_release=
    check_controls=
    check_modes=none
    check_flags=-debug
    check_tool=none
    check_plain=-o:none
    check_noko=.raven/check/noko
    ;;
  1)
    check_release=1
    check_controls=1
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
case "${ODIN_CHECK_CONTROLS:-}" in
  '') ;;
  1) check_controls=1 ;;
  *)
    echo "ODIN_CHECK_CONTROLS must be 1, or unset or empty, got '$ODIN_CHECK_CONTROLS'" >&2
    exit 2
    ;;
esac
