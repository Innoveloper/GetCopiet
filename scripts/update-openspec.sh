#!/usr/bin/env bash
set -euo pipefail

# Runs `openspec update` (unless --sync-only is passed) and idempotently injects
# Copiet's concise pointer block into OpenSpec workflows and skills so custom
# instructions live in .agents/rules/openspec_workflow.md and openspec/config.yaml.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ "${1:-}" != "--sync-only" ]]; then
  openspec update
fi

python3 - <<'PY'
from pathlib import Path
import re

pointer_block = """<!-- COPIET_OPENSPEC_POINTER_START -->
**Copiet Project Overrides (Mandatory):**
Read and follow `.agents/rules/openspec_workflow.md`, `.agents/rules/code_quality_and_naming.md`, `.agents/rules/gradle-daemon-hygiene.md`, and `openspec/config.yaml` (using `/grill-me` before drafting/updating, `/plan`-level file-by-file table blueprints + Automated/Manual verification, and presenting a structured User-Facing `.md` review artifact with `RequestFeedback: true` and waiting for **Proceed** *before* creating/editing `openspec/changes/` files).
<!-- COPIET_OPENSPEC_POINTER_END -->"""

targets = [
    ".agents/workflows/opsx-explore.md",
    ".agents/workflows/opsx-propose.md",
    ".agents/workflows/opsx-update.md",
    ".agents/workflows/opsx-apply.md",
    ".agents/skills/openspec-explore/SKILL.md",
    ".agents/skills/openspec-propose/SKILL.md",
    ".agents/skills/openspec-update-change/SKILL.md",
    ".agents/skills/openspec-apply-change/SKILL.md",
]

legacy_block_re = re.compile(
    r"\*\*Copiet Project Overrides \(Mandatory\):\*\*\n(?:\s*(?:-|\d+\.)\s+.*\n)+\n?",
    re.MULTILINE,
)
pointer_re = re.compile(
    r"<!-- COPIET_OPENSPEC_POINTER_START -->.*?<!-- COPIET_OPENSPEC_POINTER_END -->\n*",
    re.DOTALL,
)

for rel in targets:
    path = Path(rel)
    if not path.exists():
        continue
    text = path.read_text(encoding="utf-8")
    if not text.startswith("---\n"):
        continue
    end_idx = text.find("\n---\n", 4)
    if end_idx == -1:
        continue
    frontmatter = text[: end_idx + 5]
    body = text[end_idx + 5 :]
    body = pointer_re.sub("", body)
    body = legacy_block_re.sub("", body)
    body = body.lstrip("\n")
    updated = f"{frontmatter}\n{pointer_block}\n\n{body}"
    if updated != text:
        path.write_text(updated, encoding="utf-8")
        print(f"Updated {rel}")
    else:
        print(f"Up-to-date {rel}")
PY
