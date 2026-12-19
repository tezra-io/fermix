"""Read-only client for the local Opik REST API: the eval's Opik trace store.

Fermix's `fermix_opik` plugin only POSTs traces; nothing reads them back. This is
the read side the eval needs, as a backend of evallib.traces.TraceStore, which holds
the matching and settlement logic every store shares. Verified endpoints (Opik local,
no auth):

    GET {base}/projects
    GET {base}/traces?project_name=NAME&filters=JSON&size=N -> {content:[trace,...]}
    GET {base}/traces/{id}                                  -> trace
    GET {base}/spans?project_name=NAME&trace_id=ID&size=N   -> {content:[span,...]}

Trace fields used: thread_id, name, input.text, output.text, metadata,
usage.total_tokens, total_estimated_cost, duration, span_count, llm_span_count,
has_tool_spans, error_info (present only on failure), start_time.
Span fields used: type (llm|tool|general), name, parent_span_id, metadata.status,
error_info, total_estimated_cost, start_time.

This is the layout every trace store returns (evallib/arize_phoenix.py reads Phoenix
into it), so the graders never ask which store a trace came from.
"""

from __future__ import annotations

import json
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

from .traces import BACKENDS, TraceStore, TraceStoreError, check_thread, read_json


class OpikError(TraceStoreError):
    store = BACKENDS["opik"].label


_OPIK_THREAD_OPERATORS = {"equals": "=", "starts_with": "starts_with",
                          "ends_with": "ends_with"}


class OpikClient(TraceStore):
    backend = "opik"
    error = OpikError

    def __init__(self, base_url: str, project: str, timeout_s: float = 8.0,
                 api_key: str | None = None, workspace: str | None = None,
                 ui_base: str | None = None):
        self.base = base_url.rstrip("/")
        self.project = project
        self.timeout = timeout_s
        self.api_key = api_key or None
        self.workspace = workspace or None
        # The web UI's base, for report links only.
        self.ui_base = ui_base.rstrip("/") if ui_base else None

    def _headers(self, headers: dict) -> dict:
        """Hosted Opik (Comet cloud) auth; a local unauthenticated Opik adds none."""
        if self.api_key:
            headers["authorization"] = self.api_key
        if self.workspace:
            headers["Comet-Workspace"] = self.workspace
        return headers

    def _get(self, path: str, params: dict | None = None) -> dict:
        url = self.base + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        return read_json(url, self._headers({"Accept": "application/json"}), self.timeout,
                         OpikError)

    def _post(self, path: str, body: dict) -> int:
        req = urllib.request.Request(
            self.base + path, data=json.dumps(body).encode(),
            headers=self._headers({"Content-Type": "application/json"}), method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                return resp.status
        except urllib.error.HTTPError as exc:
            raise OpikError(f"POST {path}: HTTP {exc.code}: {exc.read(200)!r}") from exc
        except urllib.error.URLError as exc:
            raise OpikError(f"POST {path}: {exc}") from exc

    # --- health ---------------------------------------------------------------

    def ping(self) -> bool:
        self._get("/projects", {"page": 1, "size": 1})
        return True

    def project_exists(self) -> bool:
        # `name` is a substring search; only the exact name is this project.
        data = self._get("/projects", {"name": self.project, "page": 1, "size": 100})
        return any(p.get("name") == self.project for p in data.get("content", []))

    # --- traces / spans -------------------------------------------------------

    def recent_traces(self, size: int = 100) -> list[dict]:
        data = self._get("/traces", {"project_name": self.project, "page": 1, "size": size})
        return data.get("content", [])

    def get_trace(self, trace_id: str) -> dict:
        return self._get(f"/traces/{trace_id}")

    def _read_pages(self, path: str, params: dict, size: int, max_pages: int) -> list[dict]:
        """Bound each response and refuse partial or inconsistent pagination."""
        rows, seen = [], set()
        for page in range(1, max_pages + 1):
            data = self._get(path, {**params, "page": page, "size": size})
            content = data.get("content")
            if not isinstance(content, list):
                raise OpikError(f"{path}: page {page} has no content list")
            for row in content:
                row_id = row.get("id") if isinstance(row, dict) else None
                if not isinstance(row_id, str) or not row_id or row_id in seen:
                    raise OpikError(f"{path}: missing or duplicate id on page {page}")
                seen.add(row_id)
            rows.extend(content)
            # Opik counts before selecting; ingestion can make that total stale.
            # Only a short page proves there are no more candidates to inspect.
            if len(content) < size:
                return rows
        raise OpikError(f"{path}: page cap reached ({max_pages} pages of {size}); "
                        "refusing partial evidence")

    def _filtered_traces(self, filters: list[dict], after: datetime | None) -> list[dict]:
        """Narrow the server's trace/span joins before transferring candidate inputs."""
        if after is not None:
            # Opik decodes filter values again; a literal +00:00 becomes a space.
            # Round the server bound down to milliseconds, then compare exactly locally.
            timestamp = after.astimezone(timezone.utc).isoformat(timespec="milliseconds")
            filters = filters + [{"field": "start_time", "operator": ">=",
                                  "value": timestamp.replace("+00:00", "Z")}]
        params = {"project_name": self.project, "filters": json.dumps(filters),
                  "truncate": "false",
                  "exclude": json.dumps(["output", "feedback_scores", "span_feedback_scores",
                                         "comments", "guardrails_validations", "experiment"])}
        try:
            return self._read_pages("/traces", params, size=10, max_pages=10)
        except OpikError as exc:
            if exc.status != 404:
                raise
        # Opik creates a project with its first trace and 404s it until then, so a fresh
        # project polled the moment its first turn ends has no candidates yet. The
        # project list tells that apart from any other 404. A project created between
        # the two requests gets one more read, and a 404 from that read raises.
        if not self.project_exists():
            return []
        return self._read_pages("/traces", params, size=10, max_pages=10)

    def get_spans(self, trace_id: str, size: int = 200) -> list[dict]:
        """Keep full tool evidence; omit unused repeated LLM/general input and output.

        Each disjoint group is bounded to 20 pages of at most 200 spans. Exceeding
        that cap is an explicit evidence error, never a partially graded trace.
        """
        if not isinstance(trace_id, str) or not trace_id:
            raise ValueError("trace_id must be a non-empty string")
        if type(size) is not int or not 1 <= size <= 200:
            raise ValueError("span page size must be between 1 and 200")
        spans = []
        for operator in ("=", "!="):
            excluded = ["feedback_scores", "comments"]
            if operator == "!=":
                excluded += ["input", "output"]
            params = {"project_name": self.project, "trace_id": trace_id,
                      "filters": json.dumps([{"field": "type", "operator": operator,
                                              "value": "tool"}]),
                      "truncate": "false", "exclude": json.dumps(excluded)}
            spans.extend(self._read_pages("/spans", params, size=size, max_pages=20))
        if len({span["id"] for span in spans}) != len(spans):
            raise OpikError("/spans: duplicate id across type groups; refusing inconsistent evidence")
        return spans

    # --- the TraceStore primitives --------------------------------------------

    def list_candidates(self, after: datetime | None, *, name: str | None = None,
                        thread: tuple[str, str] | None = None) -> list[dict]:
        check_thread(thread)
        filters = []
        if thread is not None:
            filters.append({"field": "thread_id",
                            "operator": _OPIK_THREAD_OPERATORS[thread[0]], "value": thread[1]})
        if name is not None:
            filters.append({"field": "name", "operator": "=", "value": name})
        return self._filtered_traces(filters, after)

    def trace_url(self, trace_id: str) -> str:
        if self.ui_base is None:
            raise ValueError("OpikClient needs ui_base to link a trace")
        return f"{self.ui_base}/api/v1/private/traces/{trace_id}"

    # --- cleanup --------------------------------------------------------------

    def list_traces(self, page_size: int = 100, max_pages: int = 500) -> list[dict]:
        """The project's traces, newest first, at most `max_pages` pages of `page_size`."""
        rows: list[dict] = []
        for page in range(1, max_pages + 1):
            data = self._get("/traces", {"project_name": self.project,
                                         "page": page, "size": page_size})
            content = data.get("content", [])
            rows.extend(content)
            if len(content) < page_size:
                break
        return rows

    def delete_traces(self, ids: list[str]) -> int:
        """Batch-delete traces (Opik caps a batch at 1000). Returns count deleted."""
        for start in range(0, len(ids), 1000):
            self._post("/traces/delete", {"ids": ids[start:start + 1000]})
        return len(ids)
