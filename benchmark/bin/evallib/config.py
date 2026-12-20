"""Runner configuration: load config.yaml, expand paths, apply env overrides."""

from __future__ import annotations

import math
import os
from dataclasses import dataclass, field

import yaml

from .traces import BACKENDS as TRACE_BACKENDS


def _expand(path: str) -> str:
    if not isinstance(path, str) or not path.strip():
        raise ValueError("configuration path must be a non-empty string")
    return os.path.expanduser(os.path.expandvars(path))


def _section(raw: dict, key: str) -> dict:
    value = raw.get(key, {})
    if not isinstance(value, dict):
        raise ValueError(f"config `{key}` must be a map")
    return value


def _positive_int(value, where: str) -> int:
    if isinstance(value, bool):
        raise ValueError(f"config `{where}` must be a positive integer")
    if isinstance(value, int):
        parsed = value
    elif isinstance(value, str) and value.strip().isdigit():
        parsed = int(value.strip())
    else:
        raise ValueError(f"config `{where}` must be a positive integer")
    if parsed <= 0:
        raise ValueError(f"config `{where}` must be a positive integer")
    return parsed


def _positive_float(value, where: str) -> float:
    if isinstance(value, bool):
        raise ValueError(f"config `{where}` must be a positive number")
    try:
        parsed = float(value)
    except (TypeError, ValueError, OverflowError) as exc:
        raise ValueError(f"config `{where}` must be a positive finite number") from exc
    if not math.isfinite(parsed) or parsed <= 0:
        raise ValueError(f"config `{where}` must be a positive number")
    return parsed


def _nonempty_string(value, where: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"config `{where}` must be a non-empty string")
    return value


def _backoff_minutes(raw_value, default: list[int]) -> list[int]:
    """Resolve the usage-limit retry schedule. `EVAL_USAGE_RETRY_BACKOFF_MIN` (a
    comma list like "30,60,120,180", or empty to disable) overrides the yaml list.
    A malformed value raises at load — fail loud rather than silently mis-scheduling."""
    env = os.environ.get("EVAL_USAGE_RETRY_BACKOFF_MIN")
    src = env if env is not None else raw_value
    if src is None:
        return list(default)
    if isinstance(src, str):
        parts = src.split(",")
    elif isinstance(src, (list, tuple)):
        parts = src
    else:
        raise ValueError("usage-limit retry minutes must be a list or comma string")
    return [
        _positive_int(part, "usage_limit.retry_backoff_min[]")
        for part in parts if str(part).strip()
    ]


@dataclass
class DaemonCfg:
    fermix_home: str
    fermix_bin: str
    default_timeout_ms: int


@dataclass
class TracesCfg:
    """The trace store a run reads (`traces.backend`) and that store's settings, the
    only ones a runner sees."""
    backend: str          # opik | arize_phoenix
    base_url: str
    project: str
    ui_base: str          # where report links point; Phoenix's is its base_url
    poll_timeout_s: int
    poll_interval_s: float
    # Hosted (Comet cloud) Opik auth — env-only (OPIK_API_KEY / OPIK_WORKSPACE),
    # never from config.yaml; None for a local unauthenticated Opik, and for Phoenix.
    api_key: str | None = None
    workspace: str | None = None


@dataclass
class JudgeCfg:
    backend: str          # anthropic | openai | none
    enabled: bool
    model: str | None


@dataclass
class BudgetCfg:
    max_duration_ms: int


@dataclass
class UsageLimitCfg:
    # Minutes to wait (in order) before each retry after a usage/rate/quota limit,
    # then give up (abort at the pointer). Escalating backoff rides out a
    # subscription session-limit window (hours long, with an unreliable self-report).
    # Empty list = fail-fast: abort on the first limit without waiting.
    retry_backoff_min: list[int] = field(default_factory=lambda: [30, 60, 120, 180])


@dataclass
class PrivateSuitesCfg:
    """The private holdout: scored tasks whose answers must stay off the public repo.
    `dir` is the local clone (None = not configured), `remote` where it is cloned from."""
    dir: str | None
    remote: str | None


@dataclass
class Config:
    daemon: DaemonCfg
    traces: TracesCfg
    judge: JudgeCfg
    budgets: BudgetCfg
    usage_limit: UsageLimitCfg
    report_dir: str
    rubric_failures: str  # warn | fail
    skill_dir: str
    private_suites: PrivateSuitesCfg | None = None

    @property
    def env(self) -> dict:
        """Environment for driving `fermix ask` against the trace-exporting daemon."""
        e = dict(os.environ)
        e["FERMIX_HOME"] = self.daemon.fermix_home
        return e


def _store_section(raw: dict, key: str, defaults: dict[str, str],
                   env: dict[str, str]) -> dict[str, str]:
    """A store's address settings: each from its env var, else the file, else the
    default, with no trailing slash on a URL."""
    section = _section(raw, key)
    out = {}
    for name, default in defaults.items():
        value = _nonempty_string(os.environ.get(env[name], section.get(name, default)),
                                 f"{key}.{name}")
        out[name] = value if name == "project" else value.rstrip("/")
    return out


def trace_backend(raw: dict) -> str:
    """The trace store a run reads: EVAL_TRACE_BACKEND when it is set, else the file's
    `traces.backend`, else opik. A value that names no store is refused from either
    source, an empty one included: empty is a value, not unset."""
    variable = os.environ.get("EVAL_TRACE_BACKEND")
    backend = variable if variable is not None else _section(raw, "traces").get("backend",
                                                                                "opik")
    if backend not in TRACE_BACKENDS:
        source = "EVAL_TRACE_BACKEND" if variable is not None else "the config file"
        raise ValueError(f"config `traces.backend` must be {' or '.join(TRACE_BACKENDS)}, "
                         f"got {backend!r} (from {source})")
    return backend


def _traces(raw: dict) -> TracesCfg:
    """The active trace store's settings. Only that store's section is resolved: a run
    never reads the other one."""
    t = _section(raw, "traces")
    for key in ("opik", "arize_phoenix"):
        for moved in ("poll_timeout_s", "poll_interval_s"):
            if moved in _section(raw, key):
                raise ValueError(f"config `{key}.{moved}` moved to `traces.{moved}`")
    backend = trace_backend(raw)
    poll = {"poll_timeout_s": _positive_int(t.get("poll_timeout_s", 90),
                                            "traces.poll_timeout_s"),
            "poll_interval_s": _positive_float(t.get("poll_interval_s", 2),
                                               "traces.poll_interval_s")}
    if backend == "arize_phoenix":
        store = _store_section(
            raw, "arize_phoenix",
            {"base_url": "http://localhost:6006", "project": "fermix"},
            {"base_url": "ARIZE_PHOENIX_BASE_URL",
             "project": TRACE_BACKENDS["arize_phoenix"].harness_project})
        return TracesCfg(backend=backend, ui_base=store["base_url"], **store, **poll)
    store = _store_section(
        raw, "opik",
        {"base_url": "http://localhost:5173/api/v1/private", "project": "fermix",
         "ui_base": "http://localhost:5173"},
        {"base_url": "OPIK_BASE_URL", "project": TRACE_BACKENDS["opik"].harness_project,
         "ui_base": "OPIK_UI_BASE"})
    return TracesCfg(backend=backend, **store, **poll,
                     api_key=os.environ.get("OPIK_API_KEY") or None,
                     workspace=os.environ.get("OPIK_WORKSPACE") or None)


def _read(cfg_path: str) -> dict:
    try:
        with open(cfg_path, "r", encoding="utf-8") as fh:
            raw = yaml.safe_load(fh) or {}
    except yaml.YAMLError as exc:
        raise ValueError(f"invalid YAML in {cfg_path}: {exc}") from exc
    if not isinstance(raw, dict):
        raise ValueError("config top level must be a map")
    return raw


def load_trace_backend(cfg_path: str) -> str:
    """The trace store a run loading `cfg_path` reads, and nothing else of it: for a
    caller that starts or drives the daemon the run reads (capability-daemon.sh, through
    bin/trace_backend.py, and run_arms.py)."""
    return trace_backend(_read(cfg_path))


def load(skill_dir: str, path: str | None = None) -> Config:
    raw = _read(path or os.path.join(skill_dir, "config.yaml"))

    d = _section(raw, "daemon")
    j = _section(raw, "judge")
    b = _section(raw, "budgets")
    if "max_cost_usd" in b:
        raise ValueError("config `budgets.max_cost_usd` was removed: cost is reported, "
                         "never gated")
    r = _section(raw, "report")
    p = _section(raw, "policy")

    fermix_bin = _expand(os.environ.get("FERMIX_EVAL_BIN", d.get("fermix_bin", "fermix")))
    # A relative fermix_bin (e.g. the bundled shim "bin/fermix-shim") resolves
    # against the skill dir, so runs work regardless of the caller's CWD.
    if os.sep in fermix_bin and not os.path.isabs(fermix_bin):
        fermix_bin = os.path.join(skill_dir, fermix_bin)
    daemon = DaemonCfg(
        fermix_home=_expand(os.environ.get("FERMIX_EVAL_HOME", d.get("fermix_home", "~/.fermix-dev"))),
        fermix_bin=fermix_bin,
        default_timeout_ms=_positive_int(
            os.environ.get("FERMIX_EVAL_TIMEOUT_MS", d.get("default_timeout_ms", 300000)),
            "daemon.default_timeout_ms"),
    )
    traces = _traces(raw)
    backend = os.environ.get("EVAL_JUDGE_BACKEND", j.get("backend", "anthropic"))
    if backend not in ("anthropic", "openai", "none"):
        raise ValueError("config `judge.backend` must be anthropic, openai or none")
    enabled = j.get("enabled", False)
    if not isinstance(enabled, bool):
        raise ValueError("config `judge.enabled` must be a boolean")
    model = None
    if backend != "none":
        model = os.environ.get("EVAL_JUDGE_MODEL", j.get("model"))
        if not isinstance(model, str) or not model.strip():
            raise ValueError(
                f"config `judge.model` must be a non-empty string for {backend} judging")
        model = model.strip()
    judge = JudgeCfg(backend=backend, enabled=enabled, model=model)
    budgets = BudgetCfg(
        max_duration_ms=_positive_int(b.get("max_duration_ms", 300000),
                                      "budgets.max_duration_ms"),
    )
    ps = _section(raw, "private_suites")
    private_suites = PrivateSuitesCfg(
        dir=_expand(_nonempty_string(ps["dir"], "private_suites.dir")) if "dir" in ps else None,
        remote=_nonempty_string(ps["remote"], "private_suites.remote") if "remote" in ps else None)
    u = _section(raw, "usage_limit")
    usage_limit = UsageLimitCfg(
        retry_backoff_min=_backoff_minutes(u.get("retry_backoff_min"), [30, 60, 120, 180]),
    )
    report_dir = _nonempty_string(r.get("dir", "reports"), "report.dir")
    rubric_failures = p.get("rubric_failures", "fail")
    if rubric_failures not in ("fail", "warn"):
        raise ValueError("config `policy.rubric_failures` must be fail or warn")
    return Config(
        daemon=daemon,
        traces=traces,
        judge=judge,
        budgets=budgets,
        usage_limit=usage_limit,
        report_dir=os.path.join(skill_dir, report_dir),
        rubric_failures=rubric_failures,
        skill_dir=skill_dir,
        private_suites=private_suites,
    )
