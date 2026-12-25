#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
panel="$repo_root/panel/index.html"
sed -n '/<script>/,/<\/script>/p' "$panel" | sed '1d;$d' | node --check --input-type=commonjs

python3 - "$panel" <<'PY'
from pathlib import Path
import re
import sys

html = Path(sys.argv[1]).read_text()

required = (
    'const esc = value =>',
    'data-armed="0"',
    'data-quarantine="prune_verified"',
    'prune_verified',
    '/api/status',
    '/api/recent',
    '/api/library',
    '/api/quarantine',
    '/api/quarantine/action',
)

for marker in required:
    assert marker in html, f"missing panel contract: {marker}"

forbidden = (
    '["automations", "Automations"]',
    '/api/config',
    '/api/decisions',
    '/api/thumb',
    'big-shoulders',
    'archival-paper',
)

for marker in forbidden:
    assert marker not in html, f"unexpected legacy UI marker: {marker}"

assert re.search(r"\son[a-z]+\s*=", html) is None, "use delegated handlers, not inline events"
assert "style=" not in html, "keep presentation in CSS, not inline style attributes"
PY

echo "panel static checks passed"