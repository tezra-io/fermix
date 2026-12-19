#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8", "pyyaml>=6,<7"]
# ///
"""Specs for choosing the trace store: the config's `traces` section and the store
sections (evallib/config.py), and `traces.open_store`. Pure: each spec sets the
environment it reads and loads the repo's own config files or one it writes to a temp
dir. Run: `uv run bin/test_trace_store.py`.
"""
from __future__ import annotations

import os
import re
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SKILL_DIR = os.path.dirname(HERE)
sys.path.insert(0, HERE)

from evallib import aggregate, config, run_record  # noqa: E402
from evallib import traces  # noqa: E402
from evallib.arize_phoenix import ArizePhoenixClient, ArizePhoenixError  # noqa: E402
from evallib.opik import OpikClient, OpikError  # noqa: E402

REPO_ROOT = os.path.dirname(SKILL_DIR)
DAEMON_SCRIPT = os.path.join(HERE, "capability-daemon.sh")
ENGINE_SWITCHES = os.path.join(REPO_ROOT, "apps", "fermix_opik", "lib", "fermix_opik.ex")

TRACE_ENV = ("EVAL_TRACE_BACKEND", "OPIK_BASE_URL", "OPIK_PROJECT", "OPIK_UI_BASE",
             "OPIK_API_KEY", "OPIK_WORKSPACE", "ARIZE_PHOENIX_BASE_URL",
             "ARIZE_PHOENIX_PROJECT")
CONFIGS = ("config.yaml", "behavioral_config.yaml")


@pytest.fixture(autouse=True)
def no_trace_env(monkeypatch):
    for name in TRACE_ENV:
        monkeypatch.delenv(name, raising=False)


def _load(name: str = "config.yaml"):
    return config.load(SKILL_DIR, os.path.join(SKILL_DIR, name))


def _written(tmp_path, text: str):
    """A config of `text` and no judge (`judge.model` is required otherwise)."""
    path = tmp_path / "config.yaml"
    path.write_text("judge:\n  backend: none\n" + ("" if text == "{}\n" else text))
    return config.load(SKILL_DIR, str(path))


@pytest.mark.parametrize("name", CONFIGS)
def test_runs_read_opik_by_default(name):
    cfg = _load(name)
    assert cfg.traces == config.TracesCfg(
        backend="opik", base_url="http://localhost:5173/api/v1/private",
        project="fermix-dev", ui_base="http://localhost:5173", poll_timeout_s=90,
        poll_interval_s=2.0, api_key=None, workspace=None)


@pytest.mark.parametrize("name", CONFIGS)
def test_the_runners_see_only_the_active_store(name):
    assert not hasattr(_load(name), "opik")


@pytest.mark.parametrize("name", CONFIGS)
def test_arize_phoenix_is_chosen_by_its_backend_setting(monkeypatch, name):
    monkeypatch.setenv("EVAL_TRACE_BACKEND", "arize_phoenix")
    monkeypatch.setenv("OPIK_API_KEY", "an-opik-key")
    assert _load(name).traces == config.TracesCfg(
        backend="arize_phoenix", base_url="http://localhost:6006", project="fermix-dev",
        ui_base="http://localhost:6006", poll_timeout_s=90, poll_interval_s=2.0,
        api_key=None, workspace=None)


def test_each_store_takes_its_own_environment(monkeypatch):
    monkeypatch.setenv("OPIK_BASE_URL", "https://opik.example/api/v1/private/")
    monkeypatch.setenv("OPIK_PROJECT", "fermix-eval-ci")
    monkeypatch.setenv("OPIK_UI_BASE", "https://opik.example/")
    monkeypatch.setenv("OPIK_API_KEY", "k-123")
    monkeypatch.setenv("OPIK_WORKSPACE", "ws-x")
    monkeypatch.setenv("ARIZE_PHOENIX_PROJECT", "unread-while-opik-is-active")
    opik = _load().traces
    assert (opik.base_url, opik.project, opik.ui_base, opik.api_key, opik.workspace) == (
        "https://opik.example/api/v1/private", "fermix-eval-ci", "https://opik.example",
        "k-123", "ws-x")
    monkeypatch.setenv("EVAL_TRACE_BACKEND", "arize_phoenix")
    monkeypatch.setenv("ARIZE_PHOENIX_BASE_URL", "http://127.0.0.1:6116/")
    monkeypatch.setenv("ARIZE_PHOENIX_PROJECT", "fermix-capability-eval")
    phoenix = _load().traces
    assert (phoenix.base_url, phoenix.project, phoenix.ui_base) == (
        "http://127.0.0.1:6116", "fermix-capability-eval", "http://127.0.0.1:6116")


@pytest.mark.parametrize("value", ["phoenix", "Opik", "", "both"])
def test_a_backend_that_is_not_a_store_is_refused(monkeypatch, value):
    monkeypatch.setenv("EVAL_TRACE_BACKEND", value)
    with pytest.raises(ValueError, match="`traces.backend` must be opik or arize_phoenix"):
        _load()


def test_a_backend_in_the_file_is_refused_the_same(tmp_path):
    with pytest.raises(ValueError, match="`traces.backend` must be opik or arize_phoenix"):
        _written(tmp_path, "traces:\n  backend: zipkin\n")


def test_an_empty_backend_variable_is_refused_not_read_as_unset(tmp_path, monkeypatch):
    monkeypatch.setenv("EVAL_TRACE_BACKEND", "")
    with pytest.raises(ValueError, match=r"got '' \(from EVAL_TRACE_BACKEND\)"):
        _written(tmp_path, "traces:\n  backend: arize_phoenix\n")


@pytest.mark.parametrize("text, variable, chosen", [
    ("traces:\n  backend: arize_phoenix\n", None, "arize_phoenix"),
    ("traces:\n  backend: arize_phoenix\n", "opik", "opik"),
    ("{}\n", None, "opik"),
])
def test_the_backend_alone_resolves_as_the_whole_config_does(tmp_path, monkeypatch, text,
                                                              variable, chosen):
    # What capability-daemon.sh and run_arms.py read: the same rule, the same answer.
    if variable is not None:
        monkeypatch.setenv("EVAL_TRACE_BACKEND", variable)
    assert _written(tmp_path, text).traces.backend == chosen
    assert config.load_trace_backend(str(tmp_path / "config.yaml")) == chosen


@pytest.mark.parametrize("variable, text", [
    ("", "traces:\n  backend: opik\n"), ("phoenix", "{}\n"), (None, "traces:\n  backend: ''\n")])
def test_the_backend_alone_is_refused_as_the_whole_config_is(tmp_path, monkeypatch,
                                                             variable, text):
    if variable is not None:
        monkeypatch.setenv("EVAL_TRACE_BACKEND", variable)
    with pytest.raises(ValueError) as whole:
        _written(tmp_path, text)
    with pytest.raises(ValueError) as alone:
        config.load_trace_backend(str(tmp_path / "config.yaml"))
    assert str(alone.value) == str(whole.value)
    assert "`traces.backend` must be opik or arize_phoenix" in str(alone.value)


def test_the_poll_settings_are_the_traces_sections(tmp_path, monkeypatch):
    text = "traces:\n  poll_timeout_s: 7\n  poll_interval_s: 0.5\n"
    assert (_written(tmp_path, text).traces.poll_timeout_s,
            _written(tmp_path, text).traces.poll_interval_s) == (7, 0.5)
    monkeypatch.setenv("EVAL_TRACE_BACKEND", "arize_phoenix")
    assert _written(tmp_path, text).traces.poll_timeout_s == 7


@pytest.mark.parametrize("key", ["poll_timeout_s", "poll_interval_s"])
def test_a_poll_setting_left_in_the_opik_section_is_refused(tmp_path, key):
    with pytest.raises(ValueError, match=f"`opik.{key}` moved to `traces.{key}`"):
        _written(tmp_path, f"opik:\n  {key}: 5\n")


def test_a_file_without_the_sections_takes_each_stores_defaults(tmp_path, monkeypatch):
    opik = _written(tmp_path, "{}\n").traces
    assert (opik.backend, opik.base_url, opik.project) == (
        "opik", "http://localhost:5173/api/v1/private", "fermix")
    monkeypatch.setenv("EVAL_TRACE_BACKEND", "arize_phoenix")
    phoenix = _written(tmp_path, "{}\n").traces
    assert (phoenix.base_url, phoenix.project) == ("http://localhost:6006", "fermix")


def test_an_empty_phoenix_project_is_refused(monkeypatch):
    monkeypatch.setenv("EVAL_TRACE_BACKEND", "arize_phoenix")
    monkeypatch.setenv("ARIZE_PHOENIX_PROJECT", " ")
    with pytest.raises(ValueError, match="arize_phoenix.project"):
        _load()


def test_the_store_opened_is_the_active_one(monkeypatch):
    monkeypatch.setenv("OPIK_API_KEY", "k-123")
    opik = traces.open_store(_load().traces)
    assert isinstance(opik, OpikClient) and opik.backend == "opik"
    assert (opik.base, opik.project, opik.api_key) == (
        "http://localhost:5173/api/v1/private", "fermix-dev", "k-123")
    assert opik.trace_url("t1") == "http://localhost:5173/api/v1/private/traces/t1"
    assert (opik.label, opik.daemon_switch) == ("Opik", "FERMIX_OPIK_ENABLED")
    monkeypatch.setenv("EVAL_TRACE_BACKEND", "arize_phoenix")
    phoenix = traces.open_store(_load().traces)
    assert isinstance(phoenix, ArizePhoenixClient) and phoenix.backend == "arize_phoenix"
    assert (phoenix.base, phoenix.project) == ("http://localhost:6006", "fermix-dev")
    assert (phoenix.label, phoenix.daemon_switch) == (
        "Arize Phoenix", "FERMIX_ARIZE_PHOENIX_ENABLED")


def test_every_store_error_is_a_trace_store_error_that_names_its_store():
    assert issubclass(OpikError, traces.TraceStoreError)
    assert issubclass(ArizePhoenixError, traces.TraceStoreError)
    assert (OpikError("x").store, ArizePhoenixError("x").store) == ("Opik", "Arize Phoenix")


# --- one table of what each store is called ------------------------------------

def test_every_store_refusal_has_its_row_in_the_aggregate_and_the_run_record():
    for store in traces.BACKENDS.values():
        assert store.refusal in aggregate.RUNNER_REFUSALS
        assert store.refusal in run_record._INVOCATION_DETAILS
        assert store.label in run_record._INVOCATION_DETAILS[store.refusal]


def test_each_store_reads_its_project_from_the_tables_variable(monkeypatch):
    for backend, store in traces.BACKENDS.items():
        monkeypatch.setenv("EVAL_TRACE_BACKEND", backend)
        monkeypatch.setenv(store.harness_project, f"{backend}-from-the-table")
        assert _load().traces.project == f"{backend}-from-the-table"


def test_each_client_takes_its_name_and_switch_from_the_table():
    for client in (OpikClient("http://opik.invalid", "p"),
                   ArizePhoenixClient("http://phoenix.invalid", "p")):
        store = traces.BACKENDS[client.backend]
        assert (client.label, client.error.store, client.daemon_switch) == (
            store.label, store.label, store.daemon_switch)


def _backend_arms(source: str, function: str) -> dict[str, str]:
    """The arms of the `case "$BACKEND"` in a shell function's body, by backend."""
    body = source[source.index(f"\n{function}() {{\n"):]
    body = body[:body.index("\n}\n")]
    block = body[body.index('case "$BACKEND" in\n'):]
    block = block[:block.index("esac")]
    return dict(re.findall(r"^\s*([a-z_]+)\)(.*?);;", block, re.S | re.M))


def test_the_wrapper_and_the_engine_name_each_stores_variables_as_the_table_does():
    # The shell keeps its own case statements; this holds them, and the engine's own
    # reads, in step with the table.
    with open(DAEMON_SCRIPT, encoding="utf-8") as fh:
        script = fh.read()
    with open(ENGINE_SWITCHES, encoding="utf-8") as fh:
        engine = fh.read()
    exports = _backend_arms(script, "start_keeper")
    projects = _backend_arms(script, "tier_as_swept")
    assert set(exports) == set(projects) == set(traces.BACKENDS)
    keeper_start = script[script.index("\nstart_keeper() {\n"):]
    for backend, store in traces.BACKENDS.items():
        assert re.findall(r"\b([A-Z][A-Z0-9_]*)=", exports[backend]) == [
            store.daemon_switch, store.daemon_project]
        assert re.findall(r"\bproject_env=([A-Z][A-Z0-9_]*)", projects[backend]) == [
            store.harness_project]
        for name in (store.daemon_switch, store.daemon_project):
            assert f"-u {name}" in keeper_start       # a caller's own never reaches it
            assert f'"{name}"' in engine


@pytest.mark.parametrize("thread", [("contains", "s"), ("ends_with", ""), ["equals", "s"]])
def test_a_candidate_filter_with_an_unknown_thread_test_is_refused(thread):
    for store in (OpikClient("http://opik.invalid", "p"),
                  ArizePhoenixClient("http://phoenix.invalid", "p")):
        with pytest.raises(ValueError, match="thread must be"):
            store.list_candidates(None, thread=thread)


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-q"]))
