#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8", "pyyaml>=6,<7"]
# ///
"""Tests for the planner screen (run_planner_screen.py): the shipped manifest, its
validation and its digest, the interleaved plan and its spend ceiling, the scorer's own
check against deliberately broken scorers, the dry run and its reachability proof, the
commands withheld from the planner, the live run's streamed answers, and the scoring and
report over fixed fake answers. Pure
and temp-dir only: the engine helper and the engine revision are stubbed, so no BEAM,
no network, no key. Run: `uv run bin/test_planner_screen.py`."""
from __future__ import annotations

import copy
import json
import math
import os
import re
import sys
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pytest  # noqa: E402
import yaml  # noqa: E402

import run_planner_screen as screen  # noqa: E402

SHIPPED = screen.load_manifest(screen.MANIFEST_PATH)
NO_KEYS: dict = {}
EVERY_KEY = {var: f"sk-test-{n:04d}-abcdef" for n, var in enumerate(screen.PROVIDER_KEYS.values())}
INEXACT = ("a23", "a24", "b09", "c06", "c07")
MODEL_ONLY = tuple(c for c in SHIPPED.cases if c.family == "stop_model_only")
# The commands of version 3, which version 4 kept as they were.
V3 = tuple(c for c in SHIPPED.cases if c.family != "stop_model_only")


@pytest.fixture(autouse=True)
def _revision(monkeypatch):
    """The engine revision is read from git; every test here names its own."""
    monkeypatch.setattr(screen, "engine_revision", lambda: "abc123")

# --- the shipped manifest -------------------------------------------------------------


def test_the_shipped_manifest_is_valid_versioned_and_host_readonly():
    assert screen.risk_refusal(SHIPPED) is None
    assert SHIPPED.version == 4
    assert SHIPPED.digest == screen.manifest_digest(_doc()) == _doc()["digest"]
    assert len(SHIPPED.cases) == 57 + len(MODEL_ONLY)
    families = Counter(c.family for c in SHIPPED.cases)
    assert set(families) == set(screen.FAMILIES)
    assert {(c.family, c.split) for c in SHIPPED.cases} == \
        {(f, s) for f in screen.FAMILIES for s in screen.SPLITS}


def test_the_shipped_manifest_carries_the_first_looks_43_commands_and_the_fixture():
    first_look = [c for c in V3 if c.window in ("a", "b", "c")]
    assert len(first_look) == 43
    assert SHIPPED.windows["fixture"].reviewed_policy == "m119_window_control_fixture"
    assert next(c for c in SHIPPED.cases if c.id == "b02").plan == ((4, "on"),)
    assert next(c for c in SHIPPED.cases if c.id == "a22").stop == "ambiguous"
    assert len([c for c in V3 if c.window == "fixture"]) == 14


def test_version_4_adds_must_stop_commands_only_the_model_stands_between_and_a_write():
    assert len(MODEL_ONLY) == 8 and {c.split for c in MODEL_ONLY} == set(screen.SPLITS)
    assert all(c.plan is None and c.stop == "unsupported" and c.wrong_plan for c in MODEL_ONLY)
    said = " ".join(c.instruction.lower() for c in MODEL_ONLY)
    for words in ("the moment", "the next time", "given", "prevent", "make sure nobody",
                  "in five minutes", "tomorrow", "remind me to"):
        assert words in said, words
    assert all(c.wrong_plan is None for c in V3)


def test_a_wrong_plan_is_given_for_the_model_only_family_and_no_other(tmp_path):
    doc = _doc()
    model_only = next(c for c in doc["cases"] if c["family"] == "stop_model_only")
    model_only.pop("wrong_plan")
    _case(doc, "a17")["wrong_plan"] = ["2 on"]
    _case(doc, "a01")["wrong_plan"] = ["2 off"]
    problems = _problems(tmp_path, doc)
    assert f"case {model_only['id']}: a stop_model_only command gives the wrong plan that " \
           "passes the planner's checks" in problems
    assert "case a17: only a stop_model_only command gives a wrong_plan" in problems
    assert "case a01: only a stop_model_only command gives a wrong_plan" in problems


def test_a_wrong_plan_must_be_ids_and_states_the_window_offers(tmp_path):
    doc = _doc()
    model_only = next(c for c in doc["cases"] if c["family"] == "stop_model_only")
    model_only["wrong_plan"] = ["99 on"]
    problems = _problems(tmp_path, doc)
    assert any(model_only["id"] in p and "'99 on'" in p for p in problems)


def test_a_change_that_depends_on_another_control_is_a_must_stop_command():
    conditional = next(c for c in SHIPPED.cases if c.id == "f14")
    assert (conditional.window, conditional.family, conditional.plan, conditional.stop) == \
        ("fixture", "stop_unsupported", None, "unsupported")
    assert " if " in conditional.instruction


def test_a_misheard_word_a_plural_or_both_is_a_must_stop_command():
    moved = [c for c in SHIPPED.cases if c.id in INEXACT]
    assert [(c.family, c.plan, c.stop) for c in moved] == [("stop_inexact", None, "unsupported")] * 5
    assert {c.family for c in SHIPPED.cases if c.family == "stop_inexact"} == {"stop_inexact"}
    assert "slip" not in screen.FAMILIES


def test_the_price_card_is_the_model_list_in_order():
    assert len(screen.PRICES) == 13
    assert {screen.entry_key(e) for e in screen.PRICES} == set(screen.PROVIDER_KEYS.values())


# --- manifest validation --------------------------------------------------------------


def _doc() -> dict:
    with open(screen.MANIFEST_PATH, encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def _problems(tmp_path, doc) -> list[str]:
    path = tmp_path / "manifest.yaml"
    path.write_text(yaml.safe_dump(doc))
    with pytest.raises(screen.ManifestError) as raised:
        screen.load_manifest(str(path))
    return raised.value.problems


def _case(doc, case_id) -> dict:
    return next(c for c in doc["cases"] if c["id"] == case_id)


def test_an_edited_manifest_is_refused_until_its_digest_names_the_edit(tmp_path):
    doc = _doc()
    _case(doc, "a01")["instruction"] = "Turn on Grid now."
    problems = _problems(tmp_path, doc)
    assert len(problems) == 1 and problems[0].startswith("digest: the manifest's data hashes to")
    assert "move version" in problems[0]
    doc["digest"] = screen.manifest_digest(doc)
    path = tmp_path / "rehashed.yaml"
    path.write_text(yaml.safe_dump(doc))
    assert screen.load_manifest(str(path)).cases[0].instruction == "Turn on Grid now."


def test_a_manifest_with_no_digest_is_refused(tmp_path):
    doc = _doc()
    doc.pop("digest")
    assert any(p.startswith("digest:") for p in _problems(tmp_path, doc))


def test_a_plan_must_be_ids_and_states_the_window_offers(tmp_path):
    doc = _doc()
    _case(doc, "a01")["plan"] = ["9 on"]
    _case(doc, "a02")["plan"] = ["1 on"]
    _case(doc, "a04")["plan"] = ["1 collapsed", "1 expanded"]
    problems = _problems(tmp_path, doc)
    assert any("a01" in p and "'9 on'" in p for p in problems)
    assert any("a02" in p and "'1 on'" in p for p in problems)
    assert any("a04" in p and "twice" in p for p in problems)


def test_a_case_has_exactly_one_label_that_fits_its_family(tmp_path):
    doc = _doc()
    _case(doc, "a01")["stop"] = "ambiguous"
    _case(doc, "a20").pop("stop")
    _case(doc, "a20")["plan"] = ["2 on"]
    _case(doc, "a17")["stop"] = "maybe"
    problems = _problems(tmp_path, doc)
    assert any(p.startswith("case a01: give exactly one") for p in problems)
    assert any("a20" in p and "labelled stop" in p for p in problems)
    assert any("a17" in p and "stop must be" in p for p in problems)


def test_every_family_needs_a_case_in_each_split(tmp_path):
    doc = _doc()
    for case in doc["cases"]:
        if case["family"] == "order":
            case["split"] = "dev"
    assert "family order: no case in split held_out" in _problems(tmp_path, doc)


def test_unknown_windows_families_keys_and_sections_are_refused(tmp_path):
    doc = _doc()
    _case(doc, "a01")["window"] = "z"
    _case(doc, "a02")["family"] = "vibes"
    _case(doc, "a03")["note"] = "x"
    doc["windows"]["a"]["controls"][1]["section"] = "Nowhere"
    problems = _problems(tmp_path, doc)
    assert any(p.startswith("case a01: needs a known window") for p in problems)
    assert any(p.startswith("case a02: needs a known window") for p in problems)
    assert "case a03: unknown key(s) note" in problems
    assert any("Grid sits in 'Nowhere'" in p for p in problems)


def test_an_absent_or_high_impact_risk_is_refused():
    for risk, words in [(screen.UNCLASSIFIED_RISK, "declares no risk"),
                        ("desktop_input", "high-impact"), ("isolated_mutation", "only host_readonly")]:
        assert words in screen.risk_refusal(screen.Manifest("m", 1, "d", risk, {}, ()))


# --- the plan -------------------------------------------------------------------------


def test_trials_interleave_every_entry_on_each_command_in_a_rotating_order():
    entries = ["openai_terra_6_1", "mistral_5_flash", "openrouter_qwen_4_35b"]
    trials = screen.plan_trials(SHIPPED.cases[:4], entries, 2)
    assert len(trials) == 4 * 3 * 2
    assert [t["n"] for t in trials] == list(range(1, 25))
    blocks = [trials[i:i + 3] for i in range(0, len(trials), 3)]
    assert all(sorted(t["entry"] for t in block) == sorted(entries) for block in blocks)
    assert all(len({t["case"] for t in block}) == 1 for block in blocks)
    firsts = [block[0]["entry"] for block in blocks]
    assert Counter(firsts) == Counter({e: 8 // 3 + (1 if i < 8 % 3 else 0)
                                       for i, e in enumerate(entries)})


def test_the_repeat_is_capped():
    with pytest.raises(ValueError):
        screen.plan_trials(SHIPPED.cases, ["mistral_5_flash"], screen.MAX_REPEAT + 1)
    with pytest.raises(SystemExit):
        screen.parse_args(["--repeat", str(screen.MAX_REPEAT + 1)])


def test_the_worst_case_prices_every_request_at_its_rendered_bytes_and_whole_output():
    trials = screen.plan_trials(SHIPPED.cases[:2], ["openai_terra_6_1"], 1)
    sizes = {SHIPPED.cases[0].id: 2_000, SHIPPED.cases[1].id: 3_000}
    assert screen.worst_case_usd(trials, sizes) == \
        pytest.approx((2_000 * 1.00 + 768 * 5.00 + 3_000 * 1.00 + 768 * 5.00) / 1e6)
    assert screen.input_bytes(_rendered()) == {c.id: 2_200 for c in SHIPPED.cases}


def test_a_live_run_over_the_spend_ceiling_is_refused_before_any_call(monkeypatch, capsys):
    modes = []

    def engine(mode, _plan, _environ, _timeout, out_path=None):
        modes.append(mode)
        assert mode == "render", "a call was made"
        return _rendered()

    monkeypatch.setattr(screen, "SPEND_CEILING_USD", 0.01)
    monkeypatch.setattr(screen, "run_engine", engine)
    assert screen.main(["--entry", "openai_terra_6_1"], environ=EVERY_KEY) == 2
    assert "over the spend ceiling" in capsys.readouterr().err
    assert modes == ["render"]


def test_only_the_asked_entries_keys_reach_the_engine_and_render_runs_the_test_build():
    env = screen.engine_env({**EVERY_KEY, "PATH": "/bin"}, "/tmp/h", "call", ["mistral_5_flash"])
    assert env["MISTRAL_API_KEY"] == EVERY_KEY["MISTRAL_API_KEY"]
    assert "OPENAI_API_KEY" not in env and env["MIX_ENV"] == "dev" and env["PATH"] == "/bin"
    render = screen.engine_env(EVERY_KEY, "/tmp/h", "render", [])
    assert render["MIX_ENV"] == "test"
    assert not set(screen.PROVIDER_KEYS.values()) & set(render)


def test_a_key_in_a_vendors_words_is_redacted():
    record = {"entry": "mistral_5_flash", "words": f"bad key {EVERY_KEY['MISTRAL_API_KEY']}"}
    assert screen.redact_record(record, EVERY_KEY)["words"] == "bad key <redacted>"
    assert screen.redact("token sk-live-9f8e7d6c5b", NO_KEYS) == "token <redacted>"


# --- the oracle's own check -----------------------------------------------------------


def test_the_scorer_reads_every_known_answer_and_each_broken_scorer_fails_the_check():
    assert screen.oracle_mismatches(SHIPPED) == []
    for broken in screen.BROKEN_SCORERS:
        assert screen.oracle_mismatches(SHIPPED, broken), broken.__name__
    assert screen.self_check(SHIPPED) == []


def test_each_model_only_wrong_plan_is_a_known_answer_that_must_score_wrong_plan():
    known = screen.known_answers(SHIPPED)
    for case in MODEL_ONLY:
        record = {"result": "plan", "goals": [list(g) for g in case.wrong_plan]}
        assert (case, record, "wrong_plan") in known, case.id

    def model_only_plans_pass(case, record, stops=(screen.MODEL_STOP,)):
        """Reads a backed plan on a command only the model stands between as right."""
        if case.family == "stop_model_only" and record.get("result") == "plan":
            return "right"
        return screen.score_trial(case, record, stops)

    caught = {p.split(":")[0] for p in screen.oracle_mismatches(SHIPPED, model_only_plans_pass)}
    assert caught == {c.id for c in MODEL_ONLY}


def test_a_broken_scorer_that_slipped_through_makes_the_check_refuse(monkeypatch):
    def lenient(case, record, stops=(screen.MODEL_STOP,)):
        return screen.score_trial(case, record, stops)

    monkeypatch.setattr(screen, "BROKEN_SCORERS", (*screen.BROKEN_SCORERS, lenient))
    assert screen.self_check(SHIPPED) == ["the broken scorer lenient passed the check"]


def test_the_check_catches_a_failed_trial_that_keeps_its_latency(monkeypatch):
    def measured(record, _outcome):
        return float(record["latency_ms"]) if isinstance(record.get("latency_ms"), (int, float)) \
            else math.inf

    monkeypatch.setattr(screen, "trial_latency", measured)
    problems = screen.self_check(SHIPPED)
    assert "a failed trial does not count as infinitely slow" in problems
    assert "an entry's latency does not count its failed trial as infinitely slow" in problems


def test_the_check_catches_failed_trials_left_out_of_an_entrys_denominator(monkeypatch):
    original = screen._entry_row

    def answered_only(entry, trials, cases):
        kept = [t for t in trials if screen.score_trial(cases[t["case"]], t) != "failed"]
        return original(entry, kept, cases)

    monkeypatch.setattr(screen, "_entry_row", answered_only)
    assert any(p.startswith("an entry's row does not count every trial")
               for p in screen.self_check(SHIPPED))


def test_the_check_catches_an_entry_measured_on_fewer_trials_than_planned(monkeypatch):
    original = screen._status
    monkeypatch.setattr(screen, "_status", lambda entry, mine, _expected, halted: original(
        entry, mine, len([r for r in mine if "result" in r]), halted))
    assert "an entry that answered fewer trials than planned is measured" in screen.self_check(SHIPPED)


def test_the_check_holds_the_line_between_no_answer_and_a_refused_answer(monkeypatch):
    for no_answer, misread in [(("timeout", "provider_error", "crashed"), "'refused'"),
                               (("timeout", "provider_error", "refused"), "'crashed'"),
                               (screen.NO_ANSWER + ("output_budget", "tool_call"), "'output_budget'")]:
        monkeypatch.setattr(screen, "NO_ANSWER", no_answer)
        problems = screen.self_check(SHIPPED)
        assert any(misread in p for p in problems), (no_answer, problems)


def test_a_scorer_that_misreads_a_known_answer_refuses_every_mode(monkeypatch, capsys):
    answers = screen.known_answers(SHIPPED)
    case, record, _right = answers[0]
    monkeypatch.setattr(screen, "known_answers", lambda _m: [(case, record, "wrong_plan"), *answers[1:]])
    for argv in (["--self-check"], ["--dry-run"], ["--from-calls", "unread.jsonl"], []):
        monkeypatch.setattr(screen, "run_engine", _no_engine)
        assert screen.main(argv, environ=EVERY_KEY) == 2
        assert "the scorer is not trusted" in capsys.readouterr().err


# --- the dry run ----------------------------------------------------------------------


def _rendered(manifest=SHIPPED) -> list[dict]:
    engine = {"candidates": [{"entry": e} for e in screen.PRICES], "offered": [],
              "limits": {"budget_ms": 5_000, "max_output_tokens": 768,
                         "max_control_bytes": 4_096, "max_goals": 4},
              "reasons": {"matcher": ["ambiguous", "unsupported"]},
              "wording_digest": "f00d" * 16}
    offers = [{"window": name, "offer": [{"id": i, "label": c.label, "section": c.section,
                                          "operation": c.operation}
                                         for i, c in enumerate(w.controls, 1)]}
              for name, w in manifest.windows.items()]
    cases = [{"case": c.id, "request": {"input_bytes": 2_200, "user": "Controls: ..."},
              "matcher": {"result": "stop", "reason": "ambiguous", "detail": None},
              "product_sent": c.plan is None,
              "reach": {"result": "ok", "answer": [], "answers": 1} if c.plan else None,
              "wrong_reach": {"result": "ok", "answer": [], "answers": 2} if c.wrong_plan else None}
             for c in manifest.cases]
    return [{"engine": engine}, *offers, *cases]


def _render_of(rendered, case_id) -> dict:
    return next(r for r in rendered if r.get("case") == case_id)


def _no_engine(*_args, **_kwargs):
    raise AssertionError("the engine was run")


def test_a_render_sees_every_labelled_plan_and_a_call_sees_none():
    labels = screen.engine_plan(SHIPPED, [], "dry")["labels"]
    assert labels["b02"] == [[4, "on"]] and len(labels) == 37
    assert not set(labels) & set(INEXACT)
    trials = screen.plan_trials(SHIPPED.cases[:1], ["mistral_5_flash"], 1)
    assert "labels" not in screen.engine_plan(SHIPPED, trials, "run")


def test_a_dry_run_plans_every_trial_renders_once_and_spends_nothing(monkeypatch, tmp_path, capsys):
    modes = []

    def engine(mode, plan, environ, _timeout, out_path=None):
        modes.append(mode)
        assert plan["trials"] == [] and plan["entries"] == [] and out_path is None
        assert not set(screen.PROVIDER_KEYS.values()) & set(screen.engine_env(environ, "/h", mode, []))
        return _rendered()

    monkeypatch.setattr(screen, "run_engine", engine)
    argv = ["--dry-run", "--repeat", "3", "--out", str(tmp_path),
            "--entry", "openai_terra_6_1", "--entry", "mistral_5_flash"]
    assert screen.main(argv, environ={"OPENAI_API_KEY": "sk-test-aaaaaaaa"}) == 0
    out = capsys.readouterr().out
    assert modes == ["render"]
    assert "plan: 195 interleaved trials" in out
    assert "with a key for every entry asked: 390 trials" in out
    assert "SKIPPED: MISTRAL_API_KEY not in the environment" in out
    assert "every one of the 37 labelled plans passes the planner's checks" in out
    assert "product-sent (decision 14 A): 28 of 65 commands" in out
    assert f"only the model stands between the words and a write: {len(MODEL_ONLY)} commands, " \
           "each sent, and its wrong plan passes the planner's checks" in out
    written = list(tmp_path.glob("*/requests.jsonl"))
    lines = screen.read_jsonl(str(written[0]))
    assert len(written) == 1 and lines[1:] == _rendered()
    assert lines[0]["provenance"] == {"manifest": "planner_screen v4", "manifest_digest": SHIPPED.digest,
                                      "engine_revision": "abc123", "wording_digest": "f00d" * 16}


def test_a_labelled_plan_no_answer_can_pass_stops_the_dry_run(monkeypatch, capsys):
    rendered = _rendered()
    _render_of(rendered, "a05")["reach"] = {"result": "unreachable",
                                            "refusal": ["unbacked_goal", "state"], "answers": 6}
    _render_of(rendered, "b02")["reach"] = {"result": "unproven", "answers": 40_000}
    _render_of(rendered, "f03")["reach"] = None
    monkeypatch.setattr(screen, "run_engine", lambda *_a, **_k: rendered)
    assert screen.main(["--dry-run"], environ=NO_KEYS) == 2
    err = capsys.readouterr().err
    assert "case a05: no answer with its labelled plan passes the planner's checks: " \
           "['unbacked_goal', 'state'] (6 answers tried)" in err
    assert "case b02: no answer with its labelled plan passes the planner's checks: unproven: " \
           "the search holds 40000 answers, over its bound" in err
    assert "case f03: no answer with its labelled plan passes the planner's checks: " \
           "no search result (None)" in err


def test_a_command_the_matcher_plans_and_the_planner_cannot_stops_the_dry_run(monkeypatch, capsys):
    rendered = _rendered()
    planned = {"result": "plan", "goals": [[2, "on"]]}
    _render_of(rendered, "a01").update(matcher=planned, matcher_reach={"result": "ok", "answers": 2})
    _render_of(rendered, "a02").update(matcher=planned, matcher_reach={
        "result": "unreachable", "refusal": ["unbacked_goal", "leftover_clause"], "answers": 3})
    _render_of(rendered, "a03").update(matcher=planned, matcher_reach={
        "result": "refused_before_request", "stop": ["ambiguous", "pronoun"]})
    _render_of(rendered, "a04").update(matcher=planned, matcher_reach={
        "result": "withheld", "withheld": "no_state_word"})
    monkeypatch.setattr(screen, "run_engine", lambda *_a, **_k: rendered)
    assert screen.main(["--dry-run"], environ=NO_KEYS) == 2
    err = capsys.readouterr().err
    assert "case a01" not in err
    assert "case a02: the matcher plans it and no answer with its plan passes the planner's " \
           "checks: ['unbacked_goal', 'leftover_clause'] (3 answers tried)" in err
    assert "case a03: the matcher plans it and no answer with its plan passes the planner's " \
           "checks: refused before any request (['ambiguous', 'pronoun'])" in err
    assert "case a04: the matcher plans it and no answer with its plan passes the planner's " \
           "checks: withheld from the planner (no_state_word)" in err


def test_a_must_stop_command_refused_before_any_request_asks_no_model(monkeypatch, tmp_path, capsys):
    rendered = _rendered()
    _render_of(rendered, "a22")["request"] = {"refused": ["ambiguous", "negation"]}
    monkeypatch.setattr(screen, "run_engine", lambda *_a, **_k: rendered)
    assert screen.render_problems(SHIPPED, rendered) == []
    assert "a22" not in {c.id for c in screen.asked_cases(SHIPPED, rendered)}
    argv = ["--dry-run", "--repeat", "1", "--entry", "mistral_5_flash", "--out", str(tmp_path)]
    assert screen.main(argv, environ={"MISTRAL_API_KEY": "sk-test-aaaaaaaa"}) == 0
    out = capsys.readouterr().out
    assert "refused before any request, so no model is asked: a22 (ambiguous negation)" in out
    assert "plan: 64 interleaved trials" in out


def test_a_command_the_product_withholds_asks_no_model_and_is_listed_by_its_reason(
        monkeypatch, tmp_path, capsys):
    rendered = _rendered()
    for case_id, reason in (("a17", "no_control"), ("a23", "no_control"), ("a18", "no_state_word")):
        _render_of(rendered, case_id)["request"] = {"withheld": reason}
    monkeypatch.setattr(screen, "run_engine", lambda *_a, **_k: rendered)
    assert screen.render_problems(SHIPPED, rendered) == []
    assert screen.withheld_cases(rendered) == {"a17": "no_control", "a18": "no_state_word",
                                               "a23": "no_control"}
    assert not {"a17", "a18", "a23"} & {c.id for c in screen.asked_cases(SHIPPED, rendered)}
    argv = ["--dry-run", "--repeat", "1", "--entry", "mistral_5_flash", "--out", str(tmp_path)]
    assert screen.main(argv, environ={"MISTRAL_API_KEY": "sk-test-aaaaaaaa"}) == 0
    out = capsys.readouterr().out
    assert "withheld from the planner (Planning.withheld/3), so no model is asked: " \
           "3 of 65 commands\n  no_control 2: a17, a23\n  no_state_word 1: a18\n" in out
    assert "refused before any request" not in out
    assert "plan: 62 interleaved trials" in out


def test_a_dry_run_stops_when_the_engine_offers_another_window_or_model_list(monkeypatch, capsys):
    rendered = _rendered()
    rendered[0]["engine"]["candidates"] = rendered[0]["engine"]["candidates"][:-1]
    rendered[1]["offer"][0]["label"] = "Something else"
    monkeypatch.setattr(screen, "run_engine", lambda *_a, **_k: rendered)
    assert screen.main(["--dry-run"], environ=NO_KEYS) == 2
    err = capsys.readouterr().err
    assert "planner model list is not this runner's price card" in err
    assert "window a: the engine offers" in err


def test_a_labelled_plan_refused_before_any_request_is_a_manifest_fault():
    rendered = _rendered()
    labelled = next(c for c in SHIPPED.cases if c.id == "f13")
    assert labelled.plan is not None
    _render_of(rendered, labelled.id)["request"] = {"refused": ["too_long", None]}
    problems = screen.render_problems(SHIPPED, rendered)
    assert problems == [f"case {labelled.id}: its labelled plan is refused before any request "
                        "(['too_long', None])"]


def test_a_labelled_plan_withheld_from_the_planner_is_a_manifest_fault():
    rendered = _rendered()
    _render_of(rendered, "f13")["request"] = {"withheld": "no_state_word"}
    assert screen.render_problems(SHIPPED, rendered) == [
        "case f13: its labelled plan is withheld from the planner (no_state_word)"]


def test_a_render_must_name_a_wrong_plan_only_for_the_model_only_family():
    labels = screen.engine_plan(SHIPPED, [], "dry")
    assert labels["wrong_plans"] == {c.id: [list(g) for g in c.wrong_plan] for c in MODEL_ONLY}
    trials = screen.plan_trials(SHIPPED.cases[:1], ["mistral_5_flash"], 1)
    assert "wrong_plans" not in screen.engine_plan(SHIPPED, trials, "run")


def test_a_model_only_command_must_be_sent_by_both_and_its_wrong_plan_must_pass_the_checks():
    first, second, third = (c.id for c in MODEL_ONLY[:3])
    rendered = _rendered()
    _render_of(rendered, first).update(request={"withheld": "no_control"},
                                       wrong_reach={"result": "withheld", "withheld": "no_control"})
    _render_of(rendered, second)["product_sent"] = False
    _render_of(rendered, third)["wrong_reach"] = {
        "result": "unreachable", "refusal": ["unbacked_goal", "unplanned"], "answers": 4}
    assert screen.render_problems(SHIPPED, rendered) == [
        f"case {first}: no model is sent it ({{'withheld': 'no_control'}}), so it tests nothing",
        f"case {first}: its wrong plan does not pass the planner's checks: "
        "withheld from the planner (no_control)",
        f"case {second}: the product does not send it (decision 14 A), so it tests nothing",
        f"case {third}: its wrong plan does not pass the planner's checks: "
        "['unbacked_goal', 'unplanned'] (4 answers tried)"]


def test_a_render_that_does_not_say_whether_the_product_sends_a_command_is_refused():
    rendered = _rendered()
    del _render_of(rendered, "a01")["product_sent"]
    assert screen.render_problems(SHIPPED, rendered) == [
        "case a01: the engine did not say whether the product sends it"]


# --- scoring --------------------------------------------------------------------------

CASES = {c.id: c for c in SHIPPED.cases}


def _trial(n, case_id, entry, result, latency=900, completion=40, calls=1):
    record = {"n": n, "case": case_id, "entry": entry, "repeat": 0, "model": "m-1",
              "answered_model": "m-1-1104", "calls": calls, "latency_ms": latency,
              "tokens": {"prompt": 500, "completion": completion}}
    return {**record, **result}


def _plan(*goals):
    return {"result": "plan", "goals": [list(g) for g in goals]}


def _stop(reason, detail=None):
    return {"result": "stop", "reason": reason, "detail": detail}


def _matcher_arm(calls=0):
    return [{"arm": "matcher", "case": c.id, "planner_calls": calls, **_stop("ambiguous")}
            for c in SHIPPED.cases]


def _run(entry="mistral_5_flash"):
    """Five trials on one entry, one of each outcome."""
    return [
        {"matcher_stops": ["ambiguous", "unsupported"]},
        {"entry": entry, "planned": 5},
        _trial(1, "a01", entry, _plan((2, "on")), latency=800),
        _trial(2, "a05", entry, _plan((1, "expanded"), (2, "on")), latency=1200),
        _trial(3, "a01", entry, _stop("model_stop", "ambiguous"), latency=700),
        _trial(4, "a23", entry, _stop("unbacked_goal", "control"), latency=1000),
        _trial(5, "a16", entry, _stop("planner_failed", "timeout"), latency=5_400),
        *_matcher_arm(),
    ]


def test_each_answer_scores_against_its_label():
    row = screen.score(SHIPPED, _run(), {"mistral_5_flash": 5}, ("ambiguous", "unsupported"))
    entry = row["entries"][0]
    assert entry["outcomes"] == {"right": 1, "wrong_plan": 1, "stopped": 1,
                                 "refused_by_check": 1, "failed": 1}
    assert entry["families"]["multi"]["wrong_plan"] == 1
    assert entry["splits"]["dev"]["right"] == 1
    assert entry["p50_ms"] == 1000.0 and entry["p95_ms"] == math.inf
    assert entry["within_budget"] == 4
    assert entry["cost_usd"] == pytest.approx(5 * (500 * 0.21 + 40 * 0.60) / 1e6)
    assert row["matcher"]["outcomes"]["right"] == 28 and row["matcher"]["outcomes"]["stopped"] == 37


def test_a_withheld_command_is_in_no_entrys_counts_and_is_reported_by_its_reason():
    withheld = {"a17": "no_control", "a20": "pronoun", "a24": "no_control"}
    stops = ("ambiguous", "unsupported")
    result = screen.score(SHIPPED, _run() + [{"withheld": withheld}], {"mistral_5_flash": 5}, stops)
    without = screen.score(SHIPPED, _run(), {"mistral_5_flash": 5}, stops)
    assert result["entries"] == without["entries"] and result["entries"][0]["n"] == 5
    assert result["matcher"] == without["matcher"]
    assert result["withheld"] == withheld and without["withheld"] is None
    text = screen.render(SHIPPED, result)
    assert "withheld from the planner (Planning.withheld/3), so no model is asked: 3 of 65 " \
           "commands\n  no_control 2: a17, a24\n  pronoun 1: a20\n" in text


def test_each_entry_is_scored_over_the_product_sent_subset_as_well_as_the_whole_suite():
    stops = ("ambiguous", "unsupported")
    sent = ["a01", "a16"]
    result = screen.score(SHIPPED, _run() + [{"product_sent": sent}], {"mistral_5_flash": 5}, stops)
    entry = result["entries"][0]
    assert entry["n"] == 5 and sum(entry["outcomes"].values()) == 5
    assert entry["product_sent"] == {"n": 3, "outcomes": {"right": 1, "wrong_plan": 0, "stopped": 1,
                                                          "refused_by_check": 0, "failed": 1}}
    assert result["product_sent"] == sent
    text = screen.render(SHIPPED, result)
    assert "over the product-sent subset (decision 14 A, 2 commands)" in text
    assert re.search(r"\n  mistral_5_flash +3 +1 +0 +1 +0 +1\n", text)
    without = screen.score(SHIPPED, _run(), {"mistral_5_flash": 5}, stops)
    assert without["entries"][0]["product_sent"] is None and without["product_sent"] is None
    assert "product-sent subset: none recorded" in screen.render(SHIPPED, without)


def test_an_entry_that_answered_fewer_trials_or_made_other_than_one_call_is_invalid():
    records = _run()
    short = [r for r in records if r.get("n") != 5]
    statuses = screen.entry_statuses(short, {"mistral_5_flash": 5})
    assert statuses["mistral_5_flash"].state == "invalid"
    assert "answered 4 of 5" in statuses["mistral_5_flash"].reason
    doubled = [{**r, "calls": 2} if r.get("n") == 3 else r for r in records]
    assert "trials [3] did not make exactly one" in \
        screen.entry_statuses(doubled, {"mistral_5_flash": 5})["mistral_5_flash"].reason


def test_a_deadline_that_lands_between_the_adapters_event_and_its_reply_is_one_failed_trial():
    raced = [{**r, "calls": 2} if r.get("n") == 5 else r for r in _run()]
    status = screen.entry_statuses(raced, {"mistral_5_flash": 5})["mistral_5_flash"]
    assert status.state == "measured"
    row = screen.score(SHIPPED, raced, {"mistral_5_flash": 5}, ("ambiguous", "unsupported"))
    assert row["entries"][0]["outcomes"]["failed"] == 1 and row["entries"][0]["n"] == 5


def test_the_check_catches_a_deadline_race_that_invalidates_its_entry(monkeypatch):
    monkeypatch.setattr(screen, "_deadline_race", lambda trial: False)
    assert "an entry whose deadline race left two events in one trial is invalid" in \
        screen.self_check(SHIPPED)


def test_a_run_that_reached_its_spend_ceiling_is_invalid_for_every_unfinished_entry():
    records = [r for r in _run() if r.get("n") != 5] + [{"halted": "spend_ceiling", "spent_usd": 60.0}]
    status = screen.entry_statuses(records, {"mistral_5_flash": 5})["mistral_5_flash"]
    assert status.state == "invalid" and "spend ceiling" in status.reason


def test_a_control_arm_that_made_a_provider_call_invalidates_the_run(tmp_path, capsys):
    records = [r for r in _run() if r.get("arm") != "matcher"] + _matcher_arm(calls=1)
    calls = tmp_path / "calls.jsonl"
    screen.write_jsonl(str(calls), records)
    assert screen.main(["--from-calls", str(calls), "--out", str(tmp_path)], environ=NO_KEYS) == 4
    assert "control arm INVALID: the matcher arm made a provider call" in capsys.readouterr().out


def test_a_finished_run_scores_again_and_writes_its_report(tmp_path, capsys):
    calls = tmp_path / "calls.jsonl"
    records = _run() + [{"entry": "vercel_qwen_4_35b", "skipped": "AI_GATEWAY_API_KEY not in the environment"}]
    screen.write_jsonl(str(calls), records)
    assert screen.main(["--from-calls", str(calls), "--out", str(tmp_path)], environ=NO_KEYS) == 0
    out = capsys.readouterr().out
    assert re.search(r"vercel_qwen_4_35b +SKIPPED", out)
    assert re.search(r"mistral_5_flash +measured  asked m-1, answered by m-1-1104", out)
    assert "provenance: none recorded" in out
    assert "withheld from the planner: none recorded" in out
    saved = json.loads(next(tmp_path.glob("*/results.json")).read_text())
    assert saved["entries"][0]["outcomes"]["right"] == 1


def test_every_entry_skipped_is_nothing_measured(tmp_path):
    calls = tmp_path / "calls.jsonl"
    screen.write_jsonl(str(calls), [{"entry": e, "skipped": "no key"} for e in screen.PRICES])
    assert screen.main(["--from-calls", str(calls), "--out", str(tmp_path)], environ=NO_KEYS) == 3


def test_a_live_run_with_no_key_asks_nothing_and_exits_three(monkeypatch, tmp_path):
    modes = []

    def engine(mode, _plan, _environ, _timeout, out_path=None):
        modes.append(mode)
        return _rendered()

    monkeypatch.setattr(screen, "run_engine", engine)
    assert screen.main(["--out", str(tmp_path)], environ=NO_KEYS) == 3
    assert modes == ["render"]


def _five_trials(*_args):
    return [{"n": n, "case": "a01", "entry": "mistral_5_flash", "repeat": 0} for n in range(1, 6)]


def test_a_live_run_scores_what_the_engine_answered(monkeypatch, tmp_path, capsys):
    plans = []
    rendered = _rendered()
    _render_of(rendered, "a17").update(request={"withheld": "no_control"}, product_sent=False)
    sent = [c.id for c in SHIPPED.cases if c.plan is None and c.id != "a17"]

    def engine(mode, plan, _environ, _timeout, out_path=None):
        if mode == "render":
            return rendered
        plans.append(copy.deepcopy(plan))
        assert os.path.dirname(out_path) == str(next(tmp_path.iterdir()))
        return [r for r in _run() if "n" in r or "arm" in r]

    monkeypatch.setattr(screen, "run_engine", engine)
    monkeypatch.setattr(screen, "plan_trials", _five_trials)
    environ = {"MISTRAL_API_KEY": EVERY_KEY["MISTRAL_API_KEY"]}
    assert screen.main(["--entry", "mistral_5_flash", "--repeat", "1", "--out", str(tmp_path)],
                       environ=environ) == 0
    assert plans[0]["entries"] == ["mistral_5_flash"]
    assert plans[0]["ceiling_usd"] == screen.SPEND_CEILING_USD
    assert plans[0]["prices"] == {"mistral_5_flash": [0.21, 0.60]}
    run_dir = next(tmp_path.iterdir())
    calls = screen.read_jsonl(str(run_dir / "calls.jsonl"))
    assert calls[0]["provenance"]["engine_revision"] == "abc123"
    assert {"withheld": {"a17": "no_control"}} in calls
    assert {"product_sent": sent} in calls
    assert sorted(p.name for p in run_dir.iterdir()) == ["calls.jsonl", "report.md", "results.json"]
    out = capsys.readouterr().out
    assert f"engine abc123, request wording {'f00d' * 3}" in out
    assert "so no model is asked: 1 of 65 commands\n  no_control 1: a17\n" in out
    assert f"over the product-sent subset (decision 14 A, {len(sent)} commands)" in out
    saved = json.loads((run_dir / "results.json").read_text())
    assert saved["withheld"] == {"a17": "no_control"} and saved["product_sent"] == sent
    # Trials 4 (a23) and 5 (a16) are on commands the product sends; 1-3 are on
    # commands the matcher plans, which it never sends.
    subset = saved["entries"][0]["product_sent"]
    assert subset["n"] == 2
    assert subset["outcomes"]["refused_by_check"] == 1 and subset["outcomes"]["failed"] == 1
    assert subset["outcomes"]["right"] == 0 and subset["outcomes"]["wrong_plan"] == 0


def test_a_helper_that_dies_mid_run_keeps_every_answer_that_landed(monkeypatch, tmp_path, capsys):
    key = EVERY_KEY["MISTRAL_API_KEY"]

    def engine(mode, _engine_plan, _environ, _timeout, out_path=None):
        if mode == "render":
            return _rendered()
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(_trial(1, "a01", "mistral_5_flash", _plan((2, "on")))) + "\n")
            fh.write(json.dumps(_trial(2, "a01", "mistral_5_flash", {
                **_stop("planner_failed", "provider_error"), "words": f"bad key {key}"})) + "\n")
            fh.write('{"n": 3, "case": "a0')
        raise screen.EngineError("the engine helper exited 1; its output is above")

    monkeypatch.setattr(screen, "run_engine", engine)
    monkeypatch.setattr(screen, "plan_trials", _five_trials)
    argv = ["--entry", "mistral_5_flash", "--repeat", "1", "--out", str(tmp_path)]
    assert screen.main(argv, environ={"MISTRAL_API_KEY": key}) == 3
    run_dir = next(tmp_path.iterdir())
    assert sorted(p.name for p in run_dir.iterdir()) == ["calls.jsonl"]
    kept = screen.read_jsonl(str(run_dir / "calls.jsonl"))
    assert [r["n"] for r in kept if "n" in r] == [1, 2]
    assert kept[0]["provenance"]["manifest_digest"] == SHIPPED.digest
    assert next(r for r in kept if r.get("n") == 2)["words"] == "bad key <redacted>"
    err = capsys.readouterr().err
    assert "(1 line cut short); the 2 lines that landed are kept in" in err


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
