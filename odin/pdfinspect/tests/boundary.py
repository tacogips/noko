"""Check that the private parser helper stays private (verify:pdf-inspection).

Usage: python -B boundary.py PROBE_DIR

The probe uses one exported name and one private helper. The compiler must
refuse it, and the refusal must be about that helper only. A probe that
compiles, or that fails for another reason, is an error.
"""
import subprocess
import sys

if len(sys.argv) != 2:
    sys.exit("usage: boundary.py PROBE_DIR")

result = subprocess.run(["odin", "check", sys.argv[1], "-vet", "-vet-packages:main"],
                        capture_output=True, text=True, timeout=300)
text = result.stdout + result.stderr
if result.returncode == 0:
    sys.exit("the private probe must not compile")
errors = [line for line in text.splitlines() if "Error:" in line]
if len(errors) != 1:
    sys.exit(f"expected exactly one error, got {len(errors)}\n{text}")
line = errors[0]
if "parse_value" not in line:
    sys.exit(f"the error must name the private helper\n{text}")
lowered = line.lower()
if not any(word in lowered for word in ("private", "not exported", "undeclared", "not declared")):
    sys.exit(f"the error must be about visibility\n{text}")
print("private helper refused:", line.strip())
