"""Fermix E2E eval runner library.

Drives realistic queries into the trace-exporting Fermix dev daemon, pulls each
turn's trace from the trace store (Opik or Arize Phoenix), grades it against
YAML-declared expectations (structural gates + optional LLM judge), and renders
MD/HTML/JSON reports.
"""

__all__ = ["config", "suites", "traces", "opik", "arize_phoenix", "driver", "grade",
           "judge", "report",
           "scoring", "pricing", "aggregate", "experiments", "leaderboard",
           "release_gate", "session_ids", "uplift", "checker", "safe_rm"]
