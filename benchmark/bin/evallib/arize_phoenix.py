"""Read-only client for an Arize Phoenix project: the eval's Phoenix trace store.

Phoenix stores spans; a trace is the set of spans that share a trace id. The exporter
(apps/fermix_opik/lib/fermix_opik/arize_phoenix/spans.ex) sends a closed trace as a
root span (no parent) carrying the trace's own fields, and one child span per Opik
span; apps/fermix_opik/test/fixtures/arize_phoenix_contract.json holds that contract.
This client reads them back into Opik's layout (evallib/opik.py), so the graders read
a Phoenix trace exactly as an Opik one. Endpoints used (Phoenix 23, no auth):

    GET    {base}/v1/projects?limit=1                 -> {data: [project]}
    GET    {base}/v1/projects/{project}               -> {data: {id, name}}, or 404
    GET    {base}/v1/projects/{project}/spans?...     -> {data: [span], next_cursor}
    POST   {base}/graphql                             cost summaries of a trace
    DELETE {base}/v1/traces/{trace_id}                -> 204

Ids are hex: a trace's 32 digits, a span's 16. Phoenix inserts the spans it accepts
from a queue, so a root can be readable before its children; the root's
`fermix.span_count` says how many children the trace holds, and a trace read with fewer
says so (`_store_issues`), so `TraceStore.await_complete` keeps waiting.
"""

from __future__ import annotations

import json
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from datetime import datetime, timedelta, timezone

from .traces import (BACKENDS, TraceStore, TraceStoreError, check_thread, parse_ts,
                     read_json)


class ArizePhoenixError(TraceStoreError):
    store = BACKENDS["arize_phoenix"].label


# Phoenix's OpenInference token counts, under the names Opik's usage carries.
_USAGE = {
    "llm.token_count.prompt": "prompt_tokens",
    "llm.token_count.completion": "completion_tokens",
    "llm.token_count.total": "total_tokens",
    "llm.token_count.prompt_details.cache_read": "cached_input_tokens",
    "llm.token_count.prompt_details.cache_write": "cache_creation_input_tokens",
}
# The token sums Opik computes for a trace from its spans.
_TRACE_USAGE = ("prompt_tokens", "completion_tokens", "total_tokens")
_TYPES = {"LLM": "llm", "TOOL": "tool"}

# Every read is bounded and refuses partial evidence at its cap.
_CANDIDATE_PAGE, _CANDIDATE_PAGES = 100, 10
_TRACE_PAGE, _TRACE_PAGES = 1000, 4
_PROJECT_PAGE, _PROJECT_PAGES = 1000, 50
_COST_PAGE, _COST_PAGES = 200, 20

_COST_QUERY = """
query TraceCosts($project: ID!, $trace: ID!, $first: Int!, $after: String) {
  node(id: $project) {
    ... on Project {
      trace(traceId: $trace) {
        costSummary { total { cost } }
        spans(first: $first, after: $after) {
          pageInfo { hasNextPage endCursor }
          edges { node { spanId costSummary { total { cost } } } }
        }
      }
    }
  }
}
"""


class ArizePhoenixClient(TraceStore):
    backend = "arize_phoenix"
    error = ArizePhoenixError

    def __init__(self, base_url: str, project: str, timeout_s: float = 8.0):
        if not isinstance(base_url, str) or not base_url.strip():
            raise ValueError("Arize Phoenix base_url must be a non-empty string")
        if not isinstance(project, str) or not project.strip():
            raise ValueError("Arize Phoenix project must be a non-empty name")
        self.base = base_url.rstrip("/")
        self.project = project
        self.timeout = timeout_s
        # The project's GlobalID, once read: it names the project in GraphQL and in the
        # UI's trace links, and never changes for the project's life.
        self._project_gid: str | None = None

    def _url(self, path: str, params: dict | None = None) -> str:
        url = self.base + path
        if params:
            url += "?" + urllib.parse.urlencode(params, doseq=True)
        return url

    def _get(self, path: str, params: dict | None = None) -> dict:
        return read_json(self._url(path, params), {"Accept": "application/json"},
                         self.timeout, ArizePhoenixError)

    def _project_path(self) -> str:
        return "/v1/projects/" + urllib.parse.quote(self.project, safe="")

    # --- health ---------------------------------------------------------------

    def ping(self) -> bool:
        data = self._get("/v1/projects", {"limit": 1})
        if not isinstance(data.get("data"), list):
            raise ArizePhoenixError(f"{self.base}/v1/projects answered without a project list")
        return True

    def project_exists(self) -> bool:
        try:
            data = self._get(self._project_path())
        except ArizePhoenixError as exc:
            if exc.status == 404:
                return False
            raise
        project = data.get("data") or {}
        if project.get("name") != self.project or not project.get("id"):
            raise ArizePhoenixError(f"{self._project_path()}: answered {project!r}, not the "
                                    f"project {self.project!r}")
        self._project_gid = project["id"]
        return True

    def _gid(self) -> str:
        if self._project_gid is None and not self.project_exists():
            raise ArizePhoenixError(f"Arize Phoenix holds no project {self.project!r}",
                                    status=404)
        return self._project_gid

    def trace_url(self, trace_id: str) -> str:
        return f"{self.base}/projects/{self._gid()}/traces/{trace_id}"

    # --- spans ----------------------------------------------------------------

    def _read_spans(self, params: dict, limit: int, max_pages: int) -> list[dict]:
        """Every span the filter matches, page by page; never a partial list."""
        path = self._project_path() + "/spans"
        rows, seen, cursor = [], set(), None
        for page in range(1, max_pages + 1):
            query = {**params, "limit": limit, **({"cursor": cursor} if cursor else {})}
            data = self._get(path, query)
            spans = data.get("data")
            if not isinstance(spans, list):
                raise ArizePhoenixError(f"{path}: page {page} has no data list")
            for span in spans:
                key = _span_key(span)
                if key is None or key in seen:
                    raise ArizePhoenixError(f"{path}: missing or duplicate span id on page {page}")
                seen.add(key)
            rows.extend(spans)
            cursor = data.get("next_cursor")
            if not cursor:
                return rows
        raise ArizePhoenixError(f"{path}: page cap reached ({max_pages} pages of {limit}); "
                                "refusing partial evidence")

    def _root_spans(self, params: dict, limit: int, max_pages: int) -> list[dict]:
        """Root spans (one per trace). Phoenix creates a project with its first span,
        so before that the project is missing and holds no candidate; a project created
        between the read and the check is read once more."""
        params = {**params, "parent_id": "null"}
        try:
            return self._read_spans(params, limit, max_pages)
        except ArizePhoenixError as exc:
            if exc.status != 404:
                raise
        if not self.project_exists():
            return []
        return self._read_spans(params, limit, max_pages)

    def _trace_spans(self, trace_id: str) -> tuple[dict, list[dict]]:
        """The trace's root span and its other spans."""
        if not isinstance(trace_id, str) or not trace_id:
            raise ValueError("trace_id must be a non-empty string")
        spans = self._read_spans({"trace_id": trace_id}, _TRACE_PAGE, _TRACE_PAGES)
        roots = [span for span in spans if span.get("parent_id") is None]
        if len(roots) != 1:
            raise ArizePhoenixError(f"trace {trace_id}: {len(roots)} root spans readable, "
                                    "expected exactly one")
        return roots[0], [span for span in spans if span.get("parent_id") is not None]

    def _costs(self, trace_id: str) -> tuple[float | None, dict[str, float | None]]:
        """The trace's cost and each span's, None where Phoenix has no price."""
        gid, after, costs, trace_cost = self._gid(), None, {}, None
        for _page in range(_COST_PAGES):
            trace = self._cost_page(gid, trace_id, after)
            trace_cost = _cost(trace.get("costSummary"))
            connection = trace.get("spans") or {}
            for edge in connection.get("edges") or []:
                node = edge.get("node") or {}
                costs[node.get("spanId")] = _cost(node.get("costSummary"))
            info = connection.get("pageInfo") or {}
            if not info.get("hasNextPage"):
                return trace_cost, costs
            after = info.get("endCursor")
        raise ArizePhoenixError(f"trace {trace_id}: cost page cap reached ({_COST_PAGES} pages "
                                f"of {_COST_PAGE}); refusing partial evidence")

    def _cost_page(self, gid: str, trace_id: str, after: str | None) -> dict:
        body = {"query": _COST_QUERY, "variables": {"project": gid, "trace": trace_id,
                                                     "first": _COST_PAGE, "after": after}}
        data = read_json(self.base + "/graphql", {"Accept": "application/json"},
                         self.timeout, ArizePhoenixError, body=body)
        if data.get("errors"):
            raise ArizePhoenixError(f"POST {self.base}/graphql: {data['errors']!r:.300}")
        trace = ((data.get("data") or {}).get("node") or {}).get("trace")
        if not isinstance(trace, dict):
            raise ArizePhoenixError(f"POST {self.base}/graphql: no trace {trace_id} in project "
                                    f"{self.project!r}")
        return trace

    # --- the TraceStore primitives --------------------------------------------

    def list_candidates(self, after: datetime | None, *, name: str | None = None,
                        thread: tuple[str, str] | None = None) -> list[dict]:
        # Phoenix filters a session id only exactly, so the thread is matched by the
        # shared code alone: every root since `after`, of that name when one is given.
        check_thread(thread)
        params = {}
        if after is not None:
            params["start_time"] = after.astimezone(timezone.utc).isoformat()
        if name is not None:
            params["name"] = [name]
        roots = self._root_spans(params, _CANDIDATE_PAGE, _CANDIDATE_PAGES)
        return [_root_fields(root) for root in roots]

    def get_trace(self, trace_id: str) -> dict:
        return self._read_trace(trace_id)[0]

    def get_spans(self, trace_id: str) -> list[dict]:
        return self._read_trace(trace_id)[1]

    def get_trace_and_spans(self, trace_id: str,
                            spans_wanted: Callable[[dict], bool]) -> tuple[dict, list[dict]]:
        # The trace's own fields are computed from its spans and their costs, so its
        # one read holds the spans too: they are never read a second time.
        trace, spans = self._read_trace(trace_id)
        return trace, (spans if spans_wanted(trace) else [])

    def _read_trace(self, trace_id: str) -> tuple[dict, list[dict]]:
        """The trace and its spans in Opik's layout, from one spans read and one cost
        read, so the trace's fields and its spans always describe the same spans."""
        root, children = self._trace_spans(trace_id)
        trace_cost, span_costs = self._costs(trace_id)
        root_id = root["context"]["span_id"]
        spans = [_span_dict(span, root_id, span_costs.get(span["context"]["span_id"]))
                 for span in children]
        return _trace_dict(root, children, trace_cost), spans

    def list_traces(self) -> list[dict]:
        return [_root_fields(root) for root in
                self._root_spans({}, _PROJECT_PAGE, _PROJECT_PAGES)]

    def delete_traces(self, ids: list[str]) -> int:
        """Delete each trace by id. A delete is never repeated: one that fails raises,
        and what went before it stays deleted."""
        for trace_id in ids:
            self._delete(f"/v1/traces/{urllib.parse.quote(trace_id, safe='')}")
        return len(ids)

    def _delete(self, path: str) -> None:
        req = urllib.request.Request(self.base + path, method="DELETE",
                                     headers={"Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                status = resp.status
        except urllib.error.HTTPError as exc:
            raise ArizePhoenixError(f"DELETE {path}: HTTP {exc.code}: {exc.read(200)!r}",
                                    status=exc.code) from exc
        except (urllib.error.URLError, OSError) as exc:
            raise ArizePhoenixError(f"DELETE {path}: {exc}") from exc
        if status != 204:
            raise ArizePhoenixError(f"DELETE {path}: HTTP {status}, expected 204", status=status)


# --- Phoenix spans -> Opik's layout (pure) ----------------------------------------

def _span_key(span) -> tuple[str, str] | None:
    context = span.get("context") if isinstance(span, dict) else None
    if not isinstance(context, dict):
        return None
    trace_id, span_id = context.get("trace_id"), context.get("span_id")
    if not (isinstance(trace_id, str) and trace_id and isinstance(span_id, str) and span_id):
        return None
    return trace_id, span_id


def _cost(summary) -> float | None:
    total = (summary or {}).get("total") or {}
    cost = total.get("cost")
    return float(cost) if isinstance(cost, (int, float)) and not isinstance(cost, bool) else None


def _io(attributes: dict, prefix: str, where: str):
    """`{text}` for text/plain, `{value}` for application/json, None when absent."""
    value = attributes.get(prefix + ".value")
    if value is None:
        return None
    if attributes.get(prefix + ".mime_type") != "application/json":
        return {"text": value}
    try:
        return {"value": json.loads(value)}
    except (TypeError, json.JSONDecodeError) as exc:
        raise ArizePhoenixError(f"{where}: {prefix}.value is not the JSON its mime type "
                                f"says: {exc}") from exc


def _metadata(attributes: dict, where: str) -> dict:
    raw = attributes.get("metadata")
    if raw is None:
        return {}
    try:
        metadata = json.loads(raw) if isinstance(raw, str) else raw
    except json.JSONDecodeError as exc:
        raise ArizePhoenixError(f"{where}: metadata is not JSON: {exc}") from exc
    if not isinstance(metadata, dict):
        raise ArizePhoenixError(f"{where}: metadata is not a JSON object")
    return metadata


def _error_info(span: dict) -> dict | None:
    if span.get("status_code") != "ERROR":
        return None
    for event in span.get("events") or []:
        if event.get("name") == "exception":
            attrs = event.get("attributes") or {}
            return {"exception_type": attrs.get("exception.type"),
                    "message": attrs.get("exception.message")}
    return {"message": span.get("status_message") or ""}


def _common(span: dict, where: str) -> dict:
    """The fields a trace and a span read alike: name, times, input, output,
    metadata and error."""
    attributes = span.get("attributes") or {}
    row = {"name": span.get("name"), "start_time": span.get("start_time"),
           "end_time": span.get("end_time"), "metadata": _metadata(attributes, where)}
    for prefix in ("input", "output"):
        value = _io(attributes, prefix, where)
        if value is not None:
            row[prefix] = value
    error = _error_info(span)
    if error is not None:
        row["error_info"] = error
    return row


def _declared_count(attributes: dict) -> int | None:
    count = attributes.get("fermix.span_count")
    return count if type(count) is int else None


def _root_fields(root: dict) -> dict:
    """A trace's own fields, from its root span alone: what matching reads."""
    trace_id = root["context"]["trace_id"]
    attributes = root.get("attributes") or {}
    return {"id": trace_id, **_common(root, f"trace {trace_id}"),
            "thread_id": attributes.get("session.id"),
            "tags": list(attributes.get("tag.tags") or []),
            "span_count": _declared_count(attributes)}


def _usage(attributes: dict) -> dict:
    return {name: attributes[key] for key, name in _USAGE.items()
            if type(attributes.get(key)) is int}


def _trace_dict(root: dict, children: list[dict], cost: float | None) -> dict:
    """The trace with the fields Opik computes on its server, computed from the spans
    this one read held, and what that read lacked."""
    trace = _root_fields(root)
    usages = [_usage(span.get("attributes") or {}) for span in children]
    usage = {key: sum(u[key] for u in usages if key in u)
             for key in _TRACE_USAGE if any(key in u for u in usages)}
    started, ended = parse_ts(trace["start_time"]), parse_ts(trace["end_time"])
    trace.update({
        "llm_span_count": sum(1 for span in children if span.get("span_kind") == "LLM"),
        "has_tool_spans": any(span.get("span_kind") == "TOOL" for span in children),
        "usage": usage,
        "duration": ((ended - started) / timedelta(milliseconds=1)
                     if started is not None and ended is not None else None),
        "total_estimated_cost": cost,
    })
    issues = _read_issues(trace["span_count"], len(children))
    if issues:
        trace["_store_issues"] = issues
    return trace


def _read_issues(declared: int | None, read: int) -> list[str]:
    if declared is None:
        return ["root span has no integer fermix.span_count, so whether every span "
                "arrived cannot be told"]
    if read < declared:
        return [f"the trace's own fields were read from {read} of its {declared} spans"]
    return []


def _span_dict(span: dict, root_id: str, cost: float | None) -> dict:
    context = span["context"]
    attributes = span.get("attributes") or {}
    parent = span.get("parent_id")
    row = {"id": context["span_id"], "trace_id": context["trace_id"],
           "parent_span_id": None if parent == root_id else parent,
           "type": _TYPES.get(span.get("span_kind"), "general"),
           **_common(span, f"span {context['span_id']}"),
           "total_estimated_cost": cost}
    for key, name in (("llm.model_name", "model"), ("llm.provider", "provider")):
        if attributes.get(key) is not None:
            row[name] = attributes[key]
    usage = _usage(attributes)
    if usage:
        row["usage"] = usage
    return row
