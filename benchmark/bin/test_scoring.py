#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml>=6,<7", "pytest>=8", "certifi"]
# ///
"""Unit tests for the capability-scoring layer.

Covers `evallib.scoring` (ground-truth answer scorers) and the suite `score:`
block validation in `evallib.suites`. These are the pure, closed-form scorers the
capability tier uses for objective task success (open-ended tasks fall back to the
LLM judge). Run: `uv run bin/test_scoring.py`.
"""
from __future__ import annotations

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pytest  # noqa: E402

from evallib import scoring, suites  # noqa: E402


# --- exact ------------------------------------------------------------------

def test_exact_matches_ignoring_case_and_whitespace():
    assert scoring.score_answer("  Paris ", {"match": "exact", "expected": "paris"}).score == 1.0
    assert scoring.score_answer("PostgreSQL", {"match": "exact", "expected": "postgresql"}).score == 1.0


def test_exact_mismatch_is_zero():
    assert scoring.score_answer("Cassandra", {"match": "exact", "expected": "Postgres"}).score == 0.0


# --- numeric ----------------------------------------------------------------

def test_numeric_extracts_number_from_prose():
    assert scoring.score_answer("The answer is 42.", {"match": "numeric", "expected": 42}).score == 1.0
    assert scoring.score_answer("1,234 widgets", {"match": "numeric", "expected": 1234}).score == 1.0


def test_numeric_tolerance():
    spec = {"match": "numeric", "expected": 3.14159, "tolerance": 0.01}
    assert scoring.score_answer("3.1416", spec).score == 1.0
    assert scoring.score_answer("3.20", spec).score == 0.0


def test_numeric_no_number_in_reply_is_zero():
    assert scoring.score_answer("no idea", {"match": "numeric", "expected": 5}).score == 0.0


def test_numeric_reads_the_last_number_as_the_answer():
    # The documented rule (EVAL_REALISTIC_TASKS.md): the LAST number in the reply is
    # the answer, which is what makes the "reply with ONLY the number" prompts
    # load-bearing. Shown work before the result still scores.
    reply = "We have 6 shelves, each holds 12, plus 5 on top. Total: 65"
    assert scoring.score_answer(reply, {"match": "numeric", "expected": 65}).score == 1.0
    assert scoring.score_answer(reply, {"match": "numeric", "expected": 999}).score == 0.0


def test_numeric_does_not_award_a_number_buried_before_a_trailing_figure():
    # "any number in the reply counts" made the scorer generous enough to credit a
    # reply whose stated answer is the WRONG one: here the model's final figure is the
    # prior year. Last-number keeps the graded quantity the one the model committed to.
    trailing = "Revenue was $130.5B, up from $60.9B last year."
    spec = {"match": "numeric", "expected": 130.5, "tolerance": 0.1}
    assert scoring.score_answer(trailing, spec).score == 0.0
    assert scoring.score_answer(trailing, {"match": "numeric", "expected": 60.9,
                                           "tolerance": 0.1}).score == 1.0


def test_numeric_ignores_the_digits_of_a_cited_url():
    # Every gpt-6-astra web-research trial on 2026-09-07 answered with the right figure
    # and then a source URL whose slug carried a year or a document number: the last
    # number in the reply was the URL's, and `single` read the two as a hedge.
    spec = {"match": "numeric", "expected": 16100, "tolerance": 0, "single": True}
    cited = ("16100 Source: https://www.irs.gov/newsroom/irs-releases-tax-inflation-"
             "adjustments-for-tax-year-2026-including-amendments")
    assert scoring.score_answer(cited, spec).score == 1.0
    assert scoring.score_answer("184500  https://www.ssa.gov/faqs/en/questions/KA-02387.html",
                         {"match": "numeric", "expected": 184500, "single": True}).score == 1.0
    # A Markdown link keeps its text (the committed answer) and drops its target: the
    # figure inside the brackets is the answer, the 2026 in the slug is not.
    linked = "[16100](https://www.irs.gov/newsroom/tax-inflation-adjustments-tax-year-2026)"
    assert scoring.score_answer(linked, spec).score == 1.0
    # A genuine hedge is still a hedge once the citation is gone.
    hedged = "either 15750 or 16100, see https://www.irs.gov/newsroom/tax-year-2026"
    assert scoring.score_answer(hedged, spec).score == 0.0

def test_regex_proximity_survives_a_link_between_its_two_halves():
    # The RAV4 case pairs the model name with its mpg inside a 40-character window; a
    # link target between them is 44 characters of citation, not 44 characters of
    # distance between the two facts.
    spec = {"match": "regex",
            "expected": r"(?i)(rav[\s-]?4[\s\S]{0,40}\b39\b|\b39\b[\s\S]{0,40}rav[\s-]?4)"}
    cited = "[RAV4](https://www.fueleconomy.gov/feg/noframes/47392.shtml): 39"
    assert scoring.score_answer(cited, spec).score == 1.0


def test_a_case_that_asks_for_a_url_still_sees_one():
    # The rule must not defeat the one kind of case it would be wrong for.
    spec = {"match": "contains", "expected": "https://www.irs.gov/pub/irs-drop/rp-25-19.pdf"}
    assert scoring.score_answer("Source: https://www.irs.gov/pub/irs-drop/rp-25-19.pdf",
                                spec).score == 1.0


def test_numeric_single_rejects_a_hedged_two_answer_reply():
    # A model that hedges between the trap value and the right one has not answered.
    hedged = "It is either 15750 or 16100 depending on the year."
    spec = {"match": "numeric", "expected": 16100, "tolerance": 0, "single": True}
    s = scoring.score_answer(hedged, spec)
    assert s.score == 0.0
    assert "multiple numbers" in s.detail
    # without `single` the documented last-number rule still credits it
    assert scoring.score_answer(hedged, {"match": "numeric", "expected": 16100}).score == 1.0


def test_numeric_single_rejects_a_shotgun_of_candidates():
    shotgun = "Could be 1, 2, 3, 5, 8 or 13."
    spec = {"match": "numeric", "expected": 13, "tolerance": 0, "single": True}
    assert scoring.score_answer(shotgun, spec).score == 0.0


def test_numeric_single_accepts_one_distinct_number_repeated():
    spec = {"match": "numeric", "expected": 16100, "tolerance": 0, "single": True}
    assert scoring.score_answer("16100", spec).score == 1.0
    # the same value restated is still one answer, not a hedge
    assert scoring.score_answer("16100 (i.e. 16,100)", spec).score == 1.0


def test_numeric_single_still_requires_the_right_number():
    spec = {"match": "numeric", "expected": 16100, "tolerance": 0, "single": True}
    assert scoring.score_answer("15750", spec).score == 0.0


def test_numeric_accepts_scientific_notation():
    # a physics constant in sci-notation used to score 0 (exponent grabbed separately)
    reply = "The speed of light is about 2.99792458e8 m/s."
    assert scoring.score_answer(reply, {"match": "numeric", "expected": 299792458, "tolerance": 0}).score == 1.0


# --- the seven public answer matchers: a present value is not a committed answer -----
# Each spec is read off its public case through the real loader, so these hold whatever
# `score:` block that case carries. A control contains the gold while contradicting it
# and must score 0; its partner states the gold plainly, in an equivalent format or with
# ordinary citation markup, and must keep scoring 1. Wording, rival values and the token
# are invented.

CAP_DIR = os.path.join(os.path.dirname(HERE), "suites", "capability")
# A cross-session token in the runner's shape (`_xsession_token`); it fills `{token}`.
RECALL_TOKEN = "kestrel-5be0c1"
PUBLIC_ANSWER_CASES = {
    ("cap_memory", "durable_reference_value"), ("cap_tool_discovery", "search_then_use"),
    ("cap_tool_discovery", "account_manager_at_a_supplier"),
    ("cap_tool_discovery", "whos_on_call"), ("cap_web_app", "wiki_elixir_year"),
    ("cap_web_research", "irs_401k_limit_2026"),
    ("cap_web_research", "rav4_crv_awd_hybrid_mpg"),
}


def _public_specs() -> dict:
    loaded = suites.load_all(CAP_DIR)
    return {(s.name, c.id): c.score_spec for s in loaded for scn in s.scenarios
            for c in scn.cases if c.score_spec}


def _public_score(suite_name: str, case_id: str, reply: str) -> float:
    spec = _public_specs().get((suite_name, case_id))
    if spec is None:
        pytest.fail(f"{suite_name}/{case_id} carries no public `score:` block")
    expected = str(spec["expected"]).replace("{token}", RECALL_TOKEN)
    return scoring.score_answer(reply, {**spec, "expected": expected}).score


def test_the_controls_cover_every_public_answer_matcher():
    assert set(_public_specs()) == PUBLIC_ANSWER_CASES


NAME_CASES = [
    ("cap_memory", "durable_reference_value",
     f"Not {RECALL_TOKEN}: you replaced that value, and I was never told the new one.",
     RECALL_TOKEN),
    ("cap_tool_discovery", "account_manager_at_a_supplier",
     "It isn't Sam Ortega any more; Copperline's account manager is now Ines Varga.",
     "Your account manager at Copperline Supply is **Sam Ortega** "
     "([supplier record](https://halden.example/suppliers/copperline)), so email them."),
    ("cap_tool_discovery", "whos_on_call",
     "Robin Vale covered last week; Teodor Brandt is on call at Halden this week.",
     "Robin Vale is on call at Halden this week."),
]


@pytest.mark.xfail(strict=True, raises=AssertionError,
                   reason="M116 §07 known defect: the contains matcher accepts a denied or "
                          "superseded name")
@pytest.mark.parametrize("suite_name,case_id,contradiction,_answer", NAME_CASES,
                         ids=[case[1] for case in NAME_CASES])
def test_a_denied_or_superseded_name_is_not_the_answer(suite_name, case_id, contradiction,
                                                       _answer):
    assert _public_score(suite_name, case_id, contradiction) == 0.0


@pytest.mark.parametrize("suite_name,case_id,_contradiction,answer", NAME_CASES,
                         ids=[case[1] for case in NAME_CASES])
def test_a_name_stated_as_the_answer_still_scores(suite_name, case_id, _contradiction, answer):
    assert _public_score(suite_name, case_id, answer) == 1.0


@pytest.mark.xfail(strict=True, raises=AssertionError,
                   reason="M116 §07 known defect: the numeric matcher accepts a hedge between "
                          "competing years")
def test_competing_years_are_not_the_answer():
    reply = "Either 2011 or 2012; the sources I saw disagree."
    assert _public_score("cap_web_app", "wiki_elixir_year", reply) == 0.0


def test_one_year_stated_as_the_answer_still_scores():
    for reply in ("2012", "Elixir first appeared in 2012."):
        assert _public_score("cap_web_app", "wiki_elixir_year", reply) == 1.0, reply


@pytest.mark.xfail(strict=True, raises=AssertionError,
                   reason="M116 §07 known defect: the single-number matcher accepts a negated "
                          "number")
def test_a_negated_single_number_is_not_the_answer():
    assert _public_score("cap_web_research", "irs_401k_limit_2026", "It is not 24500.") == 0.0


def test_a_single_number_in_an_equivalent_format_still_scores():
    for reply in ("24500", "$24,500", "[24500](https://limits.example/plans/2026-table)"):
        assert _public_score("cap_web_research", "irs_401k_limit_2026", reply) == 1.0, reply


@pytest.mark.xfail(strict=True, raises=AssertionError,
                   reason="M116 §07 known defect: the hours regex accepts hours the reply "
                          "calls outdated")
def test_hours_the_reply_calls_outdated_are_not_the_answer():
    reply = "The harbor site used to open 6 AM to 8 PM; it now opens 7 AM to 9 PM."
    assert _public_score("cap_tool_discovery", "search_then_use", reply) == 0.0


def test_the_current_hours_in_any_clock_format_still_score():
    for reply in ("The harbor site is open 06:00–20:00.", "Harbor: 6:00 AM to 8:00 PM",
                  "harbor is 6am to 8pm"):
        assert _public_score("cap_tool_discovery", "search_then_use", reply) == 1.0, reply


@pytest.mark.xfail(strict=True, raises=AssertionError,
                   reason="M116 §07 known defect: the winner regex accepts the wrong winner "
                          "beside the right number")
def test_the_wrong_winner_beside_the_right_number_is_not_the_answer():
    reply = "CR-V: 41. It beats the RAV4, which manages 39."
    assert _public_score("cap_web_research", "rav4_crv_awd_hybrid_mpg", reply) == 0.0


def test_the_right_winner_with_a_citation_or_explanation_still_scores():
    for reply in ("RAV4: 39", "[RAV4](https://ratings.example/hybrid-awd/7781): 39",
                  "RAV4: 39. The CR-V's combined figure is lower."):
        assert _public_score("cap_web_research", "rav4_crv_awd_hybrid_mpg", reply) == 1.0, \
            reply


# --- contains ---------------------------------------------------------------

def test_contains_is_case_insensitive_substring():
    s = scoring.score_answer("I'd recommend PostgreSQL for this.", {"match": "contains", "expected": "postgres"})
    assert s.score == 1.0
    assert scoring.score_answer("Use Redis.", {"match": "contains", "expected": "postgres"}).score == 0.0


# --- regex ------------------------------------------------------------------

def test_regex_search():
    assert scoring.score_answer("ship it on 2026-06-28", {"match": "regex", "expected": r"\d{4}-\d{2}-\d{2}"}).score == 1.0
    assert scoring.score_answer("no date here", {"match": "regex", "expected": r"\d{4}-\d{2}-\d{2}"}).score == 0.0


# --- f1 (short-answer / list overlap) ---------------------------------------

def test_f1_full_overlap_is_one():
    assert scoring.score_answer("alpha beta gamma", {"match": "f1", "expected": "gamma alpha beta"}).score == 1.0


def test_f1_partial_overlap_is_between():
    s = scoring.score_answer("alpha beta", {"match": "f1", "expected": ["alpha", "beta", "gamma"]}).score
    assert 0.0 < s < 1.0


def test_f1_no_overlap_is_zero():
    assert scoring.score_answer("delta", {"match": "f1", "expected": "alpha beta"}).score == 0.0


# --- method dispatch + detail -----------------------------------------------

def test_unknown_method_raises():
    with pytest.raises(ValueError):
        scoring.score_answer("x", {"match": "bogus", "expected": "x"})


def test_score_carries_method_and_detail():
    s = scoring.score_answer("Paris", {"match": "exact", "expected": "Paris"})
    assert s.method == "exact"
    assert isinstance(s.detail, str) and s.detail


# --- suite `score:` block validation ----------------------------------------

def test_valid_score_block_passes_validation():
    problems: list[str] = []
    suites._validate_score({"match": "numeric", "expected": 42, "tolerance": 0.5}, "x", problems)
    assert problems == []


def test_score_block_requires_known_match():
    problems: list[str] = []
    suites._validate_score({"match": "nope", "expected": 1}, "x", problems)
    assert any("match" in p for p in problems)


def test_score_block_requires_expected():
    problems: list[str] = []
    suites._validate_score({"match": "exact"}, "x", problems)
    assert any("expected" in p for p in problems)


def test_tolerance_only_valid_for_numeric():
    problems: list[str] = []
    suites._validate_score({"match": "exact", "expected": "x", "tolerance": 0.1}, "x", problems)
    assert any("tolerance" in p for p in problems)


def test_score_block_rejects_unknown_key():
    problems: list[str] = []
    # a `tolernce` typo would otherwise be silently ignored -> scorer uses tolerance=0
    suites._validate_score({"match": "numeric", "expected": 5, "tolernce": 0.1}, "x", problems)
    assert any("tolernce" in p for p in problems)


def test_numeric_expected_must_parse_as_number():
    problems: list[str] = []
    # would validate clean then score 0.0 forever at runtime
    suites._validate_score({"match": "numeric", "expected": "Canberra"}, "x", problems)
    assert any("number" in p for p in problems)


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
