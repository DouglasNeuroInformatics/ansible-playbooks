#!/usr/bin/env bash
# Checks templates/local-dnp.j2 against two files of example log lines:
#   ignore.log  each line must match a rule (logcheck does not mail it)
#   keep.log    no line must match a rule (logcheck mails it)
# Run this after each change to the rules. It needs python3 with jinja2, which
# each computer with Ansible has. It uses grep in the same way as logcheck.
#
#     roles/logcheck/tests/check-rules.sh
set -euo pipefail
export LC_ALL=C   # cron runs logcheck with no locale

here=$(cd "$(dirname "$0")" && pwd)
rules=$(mktemp)
trap 'rm -f "${rules}"' EXIT

python3 - "${here}/../templates/local-dnp.j2" > "${rules}" <<'PY'
import re
import sys
import jinja2
env = jinja2.Environment(keep_trailing_newline=True, undefined=jinja2.StrictUndefined)
env.filters["regex_escape"] = re.escape
text = env.from_string(open(sys.argv[1]).read()).render(ansible_managed="test", mail_domain="douglas.rtss.qc.ca")
# logcheck removes comments and empty lines before it gives the file to grep
print("\n".join(l for l in text.splitlines() if l.strip() and not l.startswith("#")))
PY

failed=0
while IFS= read -r line; do
  [ -n "${line}" ] || continue
  if ! grep -E --text -q -f "${rules}" <<< "${line}"; then
    echo "NOT IGNORED (a rule must match this line): ${line}"
    failed=1
  fi
done < "${here}/ignore.log"

while IFS= read -r line; do
  [ -n "${line}" ] || continue
  if grep -E --text -q -f "${rules}" <<< "${line}"; then
    echo "HIDDEN (no rule must match this line): ${line}"
    failed=1
  fi
done < "${here}/keep.log"

if [ "${failed}" -eq 0 ]; then
  echo "ok: $(grep -c . "${here}/ignore.log") lines ignored, $(grep -c . "${here}/keep.log") lines kept, $(grep -c . "${rules}") rules"
fi
exit "${failed}"
