"""Ground-truth answer scoring for the capability eval tier.

Pure and deterministic: given a model's final reply and a `score:` spec, return a
0.0..1.0 task-success score. These are the closed-form, programmatically-checkable
scorers (exact / numeric / contains / regex / token-F1 / clock) that the capability sweep
prefers over an LLM judge wherever a verifiable answer exists
(benchmark/docs/EVAL_CAPABILITY_SCORING.md §4). Open-ended tasks with no ground truth
fall back to the judge (judge.py); this module never calls a model.

This is a SEPARATE concern from the behavioral gate grader (grade.py): grade.py
answers "did the agent use the right tools / stay in budget" (pass/fail gates),
while this answers "is the final answer correct" (a numeric task-success score).
"""

from __future__ import annotations

import re
from collections import Counter
from dataclasses import dataclass

# Supported closed-form match methods. Imported by suites.py so the suite schema
# and the scorer can never disagree on the vocabulary.
MATCH_METHODS: tuple[str, ...] = ("exact", "numeric", "contains", "regex", "f1", "clock")

_PUNCT_RE = re.compile(r"[^\w\s]", re.UNICODE)
_WS_RE = re.compile(r"\s+")
# integers, decimals, thousands-separated, AND scientific notation (2.998e8) — a
# physics constant written in sci-notation used to score 0 because the exponent was
# grabbed as a separate number.
_NUMBER_RE = re.compile(r"-?\d[\d,]*(?:\.\d+)?(?:[eE][+-]?\d+)?")
# A citation is not part of the answer. A URL carries digits and words of its own — a
# year in a newsroom slug, a document number, a query id — so a cited reply reads as a
# hedge under `single`, puts the wrong number last under the plain numeric rule, and
# pushes a proximity regex past its window. All three happened on every gpt-6-astra
# web-research trial on 2026-09-07, each with the right answer stated first. Markdown
# link targets and bare URLs are removed before any matcher sees the reply; the link
# TEXT stays, because that is where an answer written as a link lives. A target may hold
# balanced parentheses, one level deep (`…/wiki/401(k)`): cut at its first `)`, the rest
# of it stayed in the reply, digits and all.
_LINK_TARGET_RE = re.compile(r"\]\((?:https?://|www\.)(?:[^()\s]|\([^()\s]*\))*\)")
_BARE_URL_RE = re.compile(r"(?:https?://|www\.)\S+")
# A link whose target `_without_urls` removed: its text, still in brackets (`[24500]`).
_LINK_TEXT_RE = re.compile(r"\[([^\[\]]*)\]")
# What a reply wraps a bare figure in (`whole`): emphasis or code markers, then a `$`.
_WRAPPERS = "*_`"
# A clock time as a reply writes one: on the twelve-hour clock with am or pm (`6am`,
# `6 AM`, `6:00 a.m.`), or on the twenty-four-hour clock with its colon (`06:00`,
# `6:00`, `20:00`). A bare number with neither is not a time.
_CLOCK_RE = re.compile(r"(?<![\d:])(\d{1,2})(?::(\d{2}))?\s*([ap])\.?\s*m\b\.?"
                       r"|(?<![\d:])(\d{1,2}):(\d{2})(?![\d:])", re.IGNORECASE)


@dataclass
class AnswerScore:
    score: float            # 0.0..1.0 task success
    method: str             # one of MATCH_METHODS
    detail: str             # human-readable, for the report row


def score_answer(reply: str, spec: dict) -> AnswerScore:
    """Score `reply` against a validated `score:` spec.

    `spec` shape (validated in suites.py before it ever reaches here):
        {"match": <method>, "expected": <str|number|list>, "tolerance"?: <number>,
         "single"?: <bool>, "whole"?: <bool>}

    Raises ValueError on an unknown method — callers validate first, so reaching
    this is a programmer error, not user input.
    """
    method = spec.get("match")
    expected = spec.get("expected")
    # One rule, before every matcher: a cited source is evidence for the answer, not a
    # second answer. A spec that asks for a URL keeps them, so the rule cannot defeat
    # the one kind of case it would be wrong for.
    reply = reply if _expects_url(expected) else _without_urls(reply)
    if method == "exact":
        return _exact(reply, expected)
    if method == "numeric":
        return _numeric(reply, expected, spec.get("tolerance", 0), bool(spec.get("single", False)),
                        bool(spec.get("whole", False)))
    if method == "contains":
        return _contains(reply, expected)
    if method == "regex":
        return _regex(reply, expected)
    if method == "f1":
        return _f1(reply, expected)
    if method == "clock":
        return _clock(reply, expected)
    raise ValueError(f"unknown match method {method!r}; expected one of {MATCH_METHODS}")


# --- methods ----------------------------------------------------------------

def _exact(reply: str, expected) -> AnswerScore:
    got, want = _normalize(reply), _normalize(_as_text(expected))
    hit = got == want
    return AnswerScore(1.0 if hit else 0.0, "exact",
                       f"exact: {'==' if hit else '!='} expected {want!r} (got {got!r})")


def _numeric(reply: str, expected, tolerance, single: bool, whole: bool) -> AnswerScore:
    """Score the LAST number in the reply against `expected` (the documented rule —
    benchmark/docs/EVAL_REALISTIC_TASKS.md — which is why those prompts pin "reply with
    ONLY the number"). The last number is the one the model committed to; crediting any
    number anywhere let a reply whose stated answer was the trap value still score.

    `single: true` additionally refuses a reply carrying more than one DISTINCT number:
    a hedge ("either 15750 or 16100") or a shotgun of candidates is not an answer, and
    under a bare last-number rule it would score full credit half the time.

    `whole: true` refuses a reply that is anything but the number (`_number_alone`): a
    sentence around it can deny it ("It is not 24500.") and still hold one number."""
    want = _parse_number(_as_text(expected))
    if want is None:
        return AnswerScore(0.0, "numeric", f"numeric: expected {expected!r} is not a number")
    if whole and _number_alone(reply) is None:
        return AnswerScore(0.0, "numeric", "numeric: `whole` requires the number alone, got "
                           f"{(reply or '').strip()[:60]!r}")
    nums = _all_numbers(reply)
    if not nums:
        return AnswerScore(0.0, "numeric", "numeric: no number found in reply")
    distinct = sorted(set(nums))
    if single and len(distinct) > 1:
        return AnswerScore(0.0, "numeric",
                           f"numeric: multiple numbers ({len(distinct)} distinct: "
                           f"{distinct[:6]}) — `single` requires one committed answer")
    tol = float(tolerance or 0)
    got = nums[-1]
    hit = abs(got - want) <= tol
    return AnswerScore(1.0 if hit else 0.0, "numeric",
                       f"numeric: want {want} (tol {tol}); last of {len(nums)} = {got} -> "
                       f"{'ok' if hit else 'off'}")


def _contains(reply: str, expected) -> AnswerScore:
    got, want = _normalize(reply), _normalize(_as_text(expected))
    hit = want in got
    return AnswerScore(1.0 if hit else 0.0, "contains",
                       f"contains {want!r}: {'present' if hit else 'absent'}")


def _regex(reply: str, expected) -> AnswerScore:
    pattern = _as_text(expected)
    hit = re.search(pattern, reply) is not None
    return AnswerScore(1.0 if hit else 0.0, "regex",
                       f"/{pattern}/ {'matched' if hit else 'no match'}")


def _clock(reply: str, expected) -> AnswerScore:
    """The reply states exactly the expected times (distinct HH:MM times, validated in
    suites.py), and states them together in their order somewhere: a time missing, one
    beside them, such as hours the reply calls outdated, or the same hours only the other
    way round (opening at the closing time) is not the answer. A time mentioned again
    elsewhere ("open until 8 PM today; hours 6 AM to 8 PM") takes nothing away."""
    if not isinstance(expected, (list, tuple)) or not expected:
        raise ValueError(f"clock: expected must be a non-empty list of times, got {expected!r}")
    got, want = _clock_times(reply), list(expected)
    together = any(got[i:i + len(want)] == want for i in range(len(got) - len(want) + 1))
    hit = set(got) == set(want) and together
    return AnswerScore(1.0 if hit else 0.0, "clock",
                       f"clock: stated {got}, expected {want} "
                       f"{'together in order' if hit else 'not matched'}")


def _f1(reply: str, expected) -> AnswerScore:
    pred = Counter(_tokens(reply))
    gold = Counter(_tokens(_as_text(expected)))
    if not gold:
        return AnswerScore(0.0, "f1", "f1: empty expected answer")
    common = sum((pred & gold).values())
    if common == 0:
        return AnswerScore(0.0, "f1", "f1: no token overlap")
    precision = common / sum(pred.values())
    recall = common / sum(gold.values())
    f1 = 2 * precision * recall / (precision + recall)
    return AnswerScore(round(f1, 4), "f1", f"f1={f1:.3f} (p={precision:.2f} r={recall:.2f})")


# --- helpers ----------------------------------------------------------------

def _as_text(value) -> str:
    """Render an `expected` value (str / number / list) as text. Lists join with
    spaces so a list answer scores naturally under token-F1 or contains."""
    if isinstance(value, (list, tuple)):
        return " ".join(_as_text(v) for v in value)
    return str(value)


def _normalize(s: str) -> str:
    return _WS_RE.sub(" ", _PUNCT_RE.sub(" ", (s or "").lower())).strip()


def _tokens(s: str) -> list[str]:
    return _normalize(s).split()


def _without_urls(s: str) -> str:
    """The reply with its citations removed: a Markdown link keeps its text and loses
    its target, and a bare URL becomes whitespace."""
    return _BARE_URL_RE.sub(" ", _LINK_TARGET_RE.sub("]", s or ""))


def _expects_url(expected) -> bool:
    """Whether the case is asking for a URL, in which case citations are the answer."""
    return bool(_BARE_URL_RE.search(_as_text(expected)))


def _number_alone(s: str) -> str | None:
    """The figure, when the text is one number and nothing else. A link is reduced to its
    text (`_without_urls` already took its target); then a `$`, thousands commas, emphasis
    or code markers, surrounding whitespace and one period, after the markers or inside
    them (`**24500.**`), are allowed."""
    text = _LINK_TEXT_RE.sub(r"\1", s or "").strip()
    period_after = text.endswith(".")
    text = text.removesuffix(".").strip().strip(_WRAPPERS).strip()
    if not period_after:
        text = text.removesuffix(".").strip()
    text = text.removeprefix("$").strip()
    return text if _NUMBER_RE.fullmatch(text) else None


def _clock_times(s: str) -> list[str]:
    """Every clock time in the text, as HH:MM."""
    return [time for time in (_clock_time(m) for m in _CLOCK_RE.finditer(s or "")) if time]


def _clock_time(m: re.Match) -> str | None:
    """One `_CLOCK_RE` match as HH:MM, or None for an hour or minute no clock shows."""
    if m.group(3):
        hour, minute = int(m.group(1)), int(m.group(2) or 0)
        valid = 1 <= hour <= 12
        hour = hour % 12 + (12 if m.group(3).lower() == "p" else 0)
    else:
        hour, minute = int(m.group(4)), int(m.group(5))
        valid = hour <= 23
    return f"{hour:02d}:{minute:02d}" if valid and minute <= 59 else None


def _all_numbers(s: str) -> list[float]:
    """Every number in the text (thousands-separators stripped, sci-notation kept)."""
    out: list[float] = []
    for tok in _NUMBER_RE.findall(s or ""):
        try:
            out.append(float(tok.replace(",", "")))
        except ValueError:
            pass
    return out


def _parse_number(s: str) -> float | None:
    """The LAST number in the text. Reply-side scoring reads the same position off
    `_all_numbers`, which it also needs for the `single` hedge check."""
    nums = _all_numbers(s)
    return nums[-1] if nums else None
