#!/usr/bin/env python3
"""The suite leaves nothing at the repository root.

Each test writes its databases at the root as `_test_<name>` (a directory, a
.sqlite or .db file, and the journal SQLite keeps beside the file) and removes
them when it ends. Tests that forgot the journal, or removed a directory before
closing the store in it, left about 80 entries behind (AUDIT-16 QA-15, QA-16).
CI runs this right after the suite: any `_test_*` entry left fails it.

    python scripts/root_clean.py
"""

from __future__ import annotations

import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main() -> int:
    left = sorted(name for name in os.listdir(ROOT) if name.startswith("_test_"))
    for name in left:
        print(f"left at the root: {name}")
    print(f"root_clean: {len(left)} entries the suite left")
    return 1 if left else 0


if __name__ == "__main__":
    sys.exit(main())
