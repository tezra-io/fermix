#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml>=6,<7"]
# ///
"""Print the trace store a run loading CONFIG reads, resolved by the runners' own rule
(evallib.config.trace_backend): EVAL_TRACE_BACKEND when set, else the file's
`traces.backend`, else opik.

`capability-daemon.sh` starts its daemon exporting to this store and hands its runners
the same one, so the wrapper and the runners cannot disagree on it.

  bin/trace_backend.py CONFIG    print opik or arize_phoenix

Exit 0 with the store on stdout; exit 2 with the reason on stderr for a value the
runners refuse (an empty EVAL_TRACE_BACKEND among them) or a config they cannot read.
"""

from __future__ import annotations

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from evallib import config as cfgmod  # noqa: E402


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print("usage: trace_backend.py CONFIG", file=sys.stderr)
        return 2
    try:
        backend = cfgmod.load_trace_backend(argv[0])
    except (OSError, ValueError) as exc:
        print(f"trace_backend.py: {exc}", file=sys.stderr)
        return 2
    print(backend)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
