#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8.4", "pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2"]
# ///
"""Specs for `drive: voice`: the suite keys and fixture checks, the simulated
speaker's acknowledgement cadence, the wire gates on recorded frame lists (each
one failing on the broken list it exists for), the call client against a
scripted stand-in daemon, selection behind --voice, and the runner's grading.
Pure: a local Unix socket in a temp dir, generated WAVs, no daemon, no Opik,
no spend. Run: `uv run bin/test_voice.py`."""
from __future__ import annotations

import base64
import hashlib
import json
import os
import random
import shutil
import socket
import sys
import tempfile
import threading
import time
import wave
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pytest  # noqa: E402
import yaml  # noqa: E402

import make_voice_fixtures  # noqa: E402
import run_eval  # noqa: E402
from evallib import suites, voice  # noqa: E402

BENCH = os.path.dirname(HERE)
SUITES_DIR = os.path.join(BENCH, "suites")
REPO = os.path.dirname(BENCH)
CLIENT_FIXTURES = os.path.join(REPO, "apps", "fermix_core", "priv", "realtime", "fixtures",
                               "client_events.jsonl")


# --- fixtures in a temp suites dir ---------------------------------------------

def _wav(path, seconds=0.2, rate=voice.SAMPLE_RATE, channels=1):
    frames = int(rate * seconds)
    with wave.open(str(path), "wb") as out:
        out.setnchannels(channels)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(b"\x01\x00" * frames * channels)


def _fixtures(tmp_path, clips=None):
    """`<tmp>/fixtures/voice/` with a manifest over generated WAVs."""
    clips = clips or {"ask": "Who is on intake?", "more": "And the van?"}
    root = tmp_path / "fixtures" / "voice"
    root.mkdir(parents=True, exist_ok=True)
    manifest = {}
    for key, text in clips.items():
        _wav(root / f"{key}.wav")
        digest = hashlib.sha256((root / f"{key}.wav").read_bytes()).hexdigest()
        manifest[key] = {"file": f"{key}.wav", "text": text, "sha256": digest,
                         "duration_ms": 200}
    (root / "manifest.json").write_text(json.dumps({"clips": manifest}))
    return root


def _still(root, name="shown.jpg", width=64, height=32, pad=0):
    """A minimal JPEG beside the manifest: its start-of-image, one baseline
    start-of-frame carrying its sides, `pad` bytes of comment, its end."""
    sof = (b"\xff\xc0\x00\x11\x08" + height.to_bytes(2, "big") + width.to_bytes(2, "big")
           + b"\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01")
    comments = b""
    while pad > 0:
        chunk = min(pad, 60_000)
        comments += b"\xff\xfe" + (chunk + 2).to_bytes(2, "big") + b"x" * chunk
        pad -= chunk
    data = b"\xff\xd8" + comments + sof + b"\xff\xd9"
    (root / name).write_bytes(data)
    return data


_SHOW = {"source": "screen", "still": "shown.jpg"}
_WIRE = {"engine": "xai_realtime", "task_statuses_all": ["completed"]}


def _case(cid, **extra):
    case = {"id": cid, "drive": "voice", "voice": {"clips": [{"say": "ask"}]},
            "expect": {"wire": dict(_WIRE)}}
    case.update(extra)
    return case


def _load(tmp_path, cases, risk="host_readonly"):
    doc = {"suite": "spec_voice", "title": "Spec", "risk": risk,
           "scenarios": [{"id": "scn", "title": "Scenario", "cases": cases}]}
    (tmp_path / "spec.yaml").write_text(yaml.safe_dump(doc))
    return suites.load_all(str(tmp_path))


def _problems(tmp_path, cases):
    with pytest.raises(suites.SuiteError) as exc:
        _load(tmp_path, cases)
    return exc.value.problems


# --- the suite keys -------------------------------------------------------------

def test_a_voice_case_loads_with_its_clips_as_its_one_turn(tmp_path):
    _fixtures(tmp_path)
    cases = [_case("a", voice={"clips": [{"say": "ask"},
                                         {"say": "more", "after": "task_running",
                                          "gap_ms": 2500}], "quiet_ms": 3000}),
             _case("b")]

    case = _load(tmp_path, cases)[0].scenarios[0].cases[0]

    assert case.drive == "voice" and case.needs_voice and not case.needs_operator
    assert [turn.query for turn in case.turns] == ["Who is on intake?\nAnd the van?"]
    assert case.voice["quiet_ms"] == 3000
    assert case.expect["wire"] == _WIRE



def test_an_ignore_list_without_a_cap_is_refused_on_a_voice_case_too(tmp_path):
    # A voice case has no turns until its clips become one, and the runner grades
    # the case's own expect, so that is where the loader looks for the cap.
    _fixtures(tmp_path)
    case = _case("a", expect={"wire": dict(_WIRE),
                              "max_tool_calls_ignores": ["open_loop_note"]})
    problems = _problems(tmp_path, [case, _case("b")])
    assert any("`max_tool_calls_ignores` narrows the `max_tool_calls` cap" in p
               for p in problems), problems

@pytest.mark.parametrize("override, fragment", [
    ({"query": "hello"}, "drop `query` and `turns`"),
    ({"turns": [{"query": "hello"}]}, "drop `query` and `turns`"),
    ({"voice": None}, "`voice` must be a map"),
    ({"voice": {"clips": []}}, "`voice.clips` must be a list of 1..4"),
    ({"voice": {"clips": [{"say": "ask"}] * 5}}, "`voice.clips` must be a list of 1..4"),
    ({"voice": {"clips": [{"say": "ask"}], "loud": True}}, "unknown `voice` key `loud`"),
    ({"voice": {"clips": [{"say": "ask"}], "quiet_ms": 50}}, "`voice.quiet_ms` must be"),
    ({"voice": {"clips": [{"say": "nobody"}]}}, "`say` must name a clip"),
    ({"voice": {"clips": ["ask"]}}, "must be a map with `say`"),
    ({"voice": {"clips": [{"say": "ask", "after": "task_running"}]}},
     "the first clip opens the call"),
    ({"voice": {"clips": [{"say": "ask"}, {"say": "more", "after": "later"}]}},
     "`after` must be one of"),
    ({"voice": {"clips": [{"say": "ask", "gap_ms": -1}]}}, "`gap_ms` must be an integer"),
    ({"voice": {"clips": [{"say": "ask", "volume": 3}]}}, "unknown clip key `volume`"),
    ({"expect": {"status": "ok"}}, "needs an expect `wire` map"),
    ({"image": "x.png"}, "attachments do not travel on the voice socket"),
])
def test_a_malformed_voice_case_is_named(tmp_path, override, fragment):
    _fixtures(tmp_path)
    problems = _problems(tmp_path, [_case("a", **override), _case("b")])
    assert any(fragment in p for p in problems), problems


def test_a_case_that_shows_a_still_loads_and_plans_it(tmp_path):
    root = _fixtures(tmp_path)
    jpeg = _still(root, width=640, height=320)
    cases = [_case("a", voice={"clips": [{"say": "ask"}], "show": dict(_SHOW)}), _case("b")]

    case = _load(tmp_path, cases)[0].scenarios[0].cases[0]
    plan = voice.plan_for(case.voice, str(tmp_path / "fixtures"))

    assert plan.show == voice.Show("screen", "shown.jpg", jpeg, 640, 320)
    assert voice.plan_for(_case("b")["voice"], str(tmp_path / "fixtures")).show is None


@pytest.mark.parametrize("show, still, fragment", [
    ("screen", {}, "`voice.show` must be a map"),
    ({"source": "screen", "still": "shown.jpg", "loud": 1}, {},
     "unknown `voice.show` key `loud`"),
    ({"source": "window", "still": "shown.jpg"}, {}, "`voice.show.source` must be one of"),
    ({"source": "camera"}, {}, "`voice.show.still` must name a .jpg beside the manifest"),
    ({"source": "camera", "still": "../shown.jpg"}, {},
     "`voice.show.still` must name a .jpg beside the manifest"),
    ({"source": "camera", "still": "absent.jpg"}, {}, "voice still `absent.jpg` cannot be read"),
    ({"source": "camera", "still": "shown.jpg"}, {"pad": 61_440},
     "a frame carries at most 61440"),
    ({"source": "camera", "still": "shown.jpg"}, {"width": 4_097},
     "a frame's sides are 1..4096"),
    ({"source": "camera", "still": "shown.jpg"}, {"height": 0}, "a frame's sides are 1..4096"),
])
def test_a_malformed_show_map_is_named(tmp_path, show, still, fragment):
    root = _fixtures(tmp_path)
    _still(root, **still)
    voice_map = {"clips": [{"say": "ask"}], "show": show}

    problems = _problems(tmp_path, [_case("a", voice=voice_map), _case("b")])

    assert any(fragment in p for p in problems), problems


def test_a_case_that_controls_a_window_loads_and_plans_its_app(tmp_path):
    _fixtures(tmp_path)
    window = {"app": "WindowControlFixture"}
    cases = [_case("a", voice={"clips": [{"say": "ask"}], "window": window}), _case("b")]

    case = _load(tmp_path, cases)[0].scenarios[0].cases[0]

    assert voice.plan_for(case.voice, str(tmp_path / "fixtures")).window_app == \
        "WindowControlFixture"
    assert voice.plan_for(_case("b")["voice"], str(tmp_path / "fixtures")).window_app is None


@pytest.mark.parametrize("window, fragment", [
    ("WindowControlFixture", "`voice.window` must be a map"),
    ({}, "`voice.window.app` must name the app"),
    ({"app": "  "}, "`voice.window.app` must name the app"),
    ({"app": "WindowControlFixture", "title": "Order 4417"}, "unknown `voice.window` key `title`"),
])
def test_a_malformed_window_map_is_named(tmp_path, window, fragment):
    _fixtures(tmp_path)
    voice_map = {"clips": [{"say": "ask"}], "window": window}

    problems = _problems(tmp_path, [_case("a", voice=voice_map), _case("b")])

    assert any(fragment in p for p in problems), problems


def test_a_still_that_is_not_a_jpeg_is_named(tmp_path):
    root = _fixtures(tmp_path)
    (root / "shown.jpg").write_bytes(b"\x89PNG\r\n\x1a\n" + bytes(32))
    voice_map = {"clips": [{"say": "ask"}], "show": dict(_SHOW)}

    problems = _problems(tmp_path, [_case("a", voice=voice_map), _case("b")])

    assert any("is not a JPEG whose sides can be read" in p for p in problems), problems


def test_the_shipped_stills_are_frames_the_daemon_takes():
    fixtures = os.path.join(SUITES_DIR, "fixtures")
    for name in ("text_alpha.jpg", "text_bravo.jpg"):
        assert voice.still_problem(fixtures, name) is None
        jpeg, width, height = voice.read_still(fixtures, name)
        assert (width, height) == (640, 320) and len(jpeg) <= voice.STILL_MAX_BYTES


def test_a_voice_case_without_its_voice_map_is_named(tmp_path):
    _fixtures(tmp_path)
    broken = _case("a")
    del broken["voice"]
    problems = _problems(tmp_path, [broken, _case("b")])
    assert any("needs a `voice` map" in p for p in problems), problems


@pytest.mark.parametrize("wire, fragment", [
    ({"loudness": 1}, "unknown `wire` key `loudness`"),
    ({"engine": ""}, "`wire.engine` must be an engine, or a non-empty list"),
    ({"engine": "grok"}, "`wire.engine` must be an engine, or a non-empty list"),
    ({"engine": []}, "`wire.engine` must be an engine, or a non-empty list"),
    ({"engine": ["xai_realtime", "grok"]}, "`wire.engine` must be an engine, or a non-empty list"),
    ({"spoke_first_on": "xai_realtime"}, "`wire.spoke_first_on` must be a non-empty list"),
    ({"spoke_first_on": ["xai"]}, "`wire.spoke_first_on` must be a non-empty list"),
    ({"call_ended": ""}, "`wire.call_ended` must be the non-empty reason"),
    ({"call_ended": True}, "`wire.call_ended` must be the non-empty reason"),
    ({"call_stop_sent": "no"}, "`wire.call_stop_sent` must be true or false"),
    ({"events_none": ["hangup"]}, "`wire.events_none` must be a non-empty list"),
    ({"events_all": ["transcript"]}, "`wire.events_all` must be a non-empty list"),
    ({"events_none": []}, "`wire.events_none` must be a non-empty list"),
    ({"task_statuses_all": ["done"]}, "`wire.task_statuses_all` must be a non-empty list"),
    ({"task_statuses_none": "failed"}, "`wire.task_statuses_none` must be a non-empty list"),
    ({"caption_not_matches": "("}, "`wire.caption_not_matches` is not a valid regex"),
    ({"caption_not_matches": ""}, "`wire.caption_not_matches` must be a non-empty regex"),
    ({"max_tasks": -1}, "`wire.max_tasks` must be a non-negative integer"),
    ({"max_tasks": True}, "`wire.max_tasks` must be a non-negative integer"),
    ({"seen_by": "pet"}, "`wire.seen_by` must be `agent` or `voice`"),
    ({"task_terminal_once": False}, "`wire.task_terminal_once` must be true"),
    ({"spoke_while_task_running": "yes"}, "`wire.spoke_while_task_running` must be true"),
])
def test_a_malformed_voice_wire_map_is_named(tmp_path, wire, fragment):
    _fixtures(tmp_path)
    problems = _problems(tmp_path, [_case("a", expect={"wire": wire}), _case("b")])
    assert any(fragment in p for p in problems), problems


def test_voice_keys_are_refused_off_the_voice_drive(tmp_path):
    _fixtures(tmp_path)
    cases = [{"id": "a", "query": "hello", "voice": {"clips": [{"say": "ask"}]},
              "expect": {"wire": {"engine": "xai_realtime"}}},
             {"id": "b", "query": "hello"}]

    problems = _problems(tmp_path, cases)

    assert any("`voice` needs `drive: voice`" in p for p in problems)
    assert any("expect `wire` needs `drive: companion` or `drive: voice`" in p
               for p in problems)


def test_a_wav_edited_after_its_manifest_fails_validation(tmp_path):
    root = _fixtures(tmp_path)
    _wav(root / "ask.wav", seconds=0.3)

    problems = _problems(tmp_path, [_case("a"), _case("b")])

    assert any("does not match its manifest sha256" in p for p in problems), problems


def test_a_wav_the_socket_cannot_carry_fails_validation(tmp_path):
    root = _fixtures(tmp_path)
    _wav(root / "ask.wav", rate=16_000)
    manifest = json.loads((root / "manifest.json").read_text())
    manifest["clips"]["ask"]["sha256"] = hashlib.sha256(
        (root / "ask.wav").read_bytes()).hexdigest()
    (root / "manifest.json").write_text(json.dumps(manifest))

    problems = _problems(tmp_path, [_case("a"), _case("b")])

    assert any("the socket carries 24000 Hz mono 16-bit" in p for p in problems), problems


def test_a_missing_manifest_fails_validation(tmp_path):
    problems = _problems(tmp_path, [_case("a"), _case("b")])
    assert any("cannot read the voice fixture manifest" in p for p in problems), problems


def test_a_manifest_file_outside_its_folder_is_refused(tmp_path):
    root = _fixtures(tmp_path)
    manifest = json.loads((root / "manifest.json").read_text())
    manifest["clips"]["ask"]["file"] = "../ask.wav"
    (root / "manifest.json").write_text(json.dumps(manifest))

    problems = _problems(tmp_path, [_case("a"), _case("b")])

    assert any("must name a .wav beside the manifest" in p for p in problems), problems


# --- the shipped suite and fixtures --------------------------------------------

def _shipped(name="grok_voice"):
    return next(s for s in suites.load_all(SUITES_DIR) if s.name == name)


def test_the_shipped_voice_suite_loads_with_explicit_risks_and_one_sanity_route():
    suite = _shipped()
    with open(suite.path, encoding="utf-8") as handle:
        raw = yaml.safe_load(handle)
    # Every scenario states its risk, and only the two the design allows.
    assert all(scenario.get("risk") in ("host_readonly", "isolated_mutation")
               for scenario in raw["scenarios"])
    every = [case for scenario in suite.scenarios for case in scenario.cases]
    cases = [case for case in every if case.drive == "voice"]
    # The camera hand-off's cases (M87) drive what reaches the model, no call.
    assert len(cases) == 8 and {case.id for case in every if case.drive != "voice"} == {
        case.id for scenario in suite.scenarios if scenario.id == "camera_hand_off"
        for case in scenario.cases}
    assert all(case.expect["wire"]["engine"] == "xai_realtime" for case in cases)
    # Every call now starts on a v5 client, with the goodbye end armed: none may
    # end itself.
    assert all("call_ended" in case.expect["wire"]["events_none"]
               for case in cases if "events_none" in case.expect["wire"])
    assert all(case.rubric for case in every)
    # Route assertions: exactly one labelled sanity case asserts the bridge call.
    routed = [case.id for case in cases if case.expect.get("tools_any")]
    assert routed == ["intake_on_the_thirteenth"]
    assert _shipped().scenarios[0].cases[0].expect["tools_any"] == ["fermix_task"]
    assert all(not scenario.sticky_gates for scenario in suite.scenarios)


def test_the_shipped_manifest_says_what_the_generator_says():
    manifest, error = voice.load_manifest(os.path.join(SUITES_DIR, "fixtures"))
    assert error is None
    assert {key: entry["text"] for key, entry in manifest.items()} == make_voice_fixtures.CLIPS
    for key, entry in manifest.items():
        assert voice.clip_problem(os.path.join(SUITES_DIR, "fixtures"), key, entry) is None


def test_the_greeting_and_goodbye_suite_runs_on_either_task_engine():
    suite = _shipped("voice_greeting_goodbye")
    with open(suite.path, encoding="utf-8") as handle:
        raw = yaml.safe_load(handle)
    # A missing risk would skip silently: every scenario states it, read-only.
    assert all(scenario.get("risk") == "host_readonly" for scenario in raw["scenarios"])
    by_scenario = {scenario.id: scenario.cases for scenario in suite.scenarios}
    cases = [case for scenario_cases in by_scenario.values() for case in scenario_cases]
    assert len(cases) == 6 and all(case.drive == "voice" and case.rubric for case in cases)
    # One suite, run once per engine: every case takes either task engine.
    assert all(case.expect["wire"]["engine"] == ["xai_realtime", "openai_live"]
               for case in cases)
    # No route assertion: GPT-Live hands off by id, with no fermix_task call.
    assert not any(case.expect.get("tools_any") for case in cases)
    for case in by_scenario["voice_greets_first"]:
        # A gate on Grok; on GPT-Live, and for the owner's name, a watch.
        assert case.expect["wire"]["spoke_first_on"] == ["xai_realtime"]
        assert {n for n, _reason in case.watch} == {1, 2}
        assert "call_ended" in case.expect["wire"]["events_none"]
    for case in by_scenario["spoken_goodbye_ends_the_call"]:
        wire = case.expect["wire"]
        assert (wire["call_ended"], wire["call_stop_sent"], wire["max_tasks"]) == (
            "goodbye", False, 0)
        assert "error" in wire["events_none"] and "reply_matches" not in case.expect
    for case in by_scenario["goodbye_word_inside_a_request"]:
        wire = case.expect["wire"]
        assert {"error", "call_ended"} <= set(wire["events_none"])
        assert wire["task_statuses_all"] == ["completed"]
        assert "spoke_first_on" not in wire


def test_the_camera_and_screen_suite_shows_each_source_on_either_task_engine():
    suite = _shipped("voice_camera_and_screen")
    with open(suite.path, encoding="utf-8") as handle:
        raw = yaml.safe_load(handle)
    # A missing risk would skip silently: every scenario states it, read-only.
    assert all(scenario.get("risk") == "host_readonly" for scenario in raw["scenarios"])
    by_scenario = {scenario.id: {case.id: case for case in scenario.cases}
                   for scenario in suite.scenarios}
    assert set(by_scenario) == {"what_the_mac_shows", "what_the_voice_sees"}
    every = {**by_scenario["what_the_mac_shows"], **by_scenario["what_the_voice_sees"]}
    assert all(case.drive == "voice" and case.rubric for case in every.values())
    # One home runs one scenario: the hand-off cases where the voice is blind,
    # the voice's own where it sees (GPT-Live 1.2 over WebRTC, M117 Stage 3).
    for scenario, need in (("what_the_mac_shows", "voice_blind"),
                           ("what_the_voice_sees", "voice_sees")):
        cases = by_scenario[scenario]
        assert all(case.requires == (need,) for case in cases.values())
        # A still of each source, the label only that still holds as the floor,
        # and the other still's label never said: a picture from another call.
        shown = {case.voice["show"]["source"]: (case.voice["show"]["still"],
                                                case.expect["reply_matches"],
                                                case.expect["reply_not_matches"])
                 for case in cases.values()}
        assert shown == {"screen": ("text_alpha.jpg", "(?i)alpha", "(?i)bravo"),
                         "camera": ("text_bravo.jpg", "(?i)bravo", "(?i)alpha")}
        for case in cases.values():
            wire = case.expect["wire"]
            # A refused share (camera_off, screen_off) is an error frame.
            assert {"error", "call_ended"} <= set(wire["events_none"])
            assert not case.expect.get("tools_any")
    for case in by_scenario["what_the_mac_shows"].values():
        wire = case.expect["wire"]
        # One suite, run once per engine: every hand-off case takes either.
        assert wire["engine"] == ["xai_realtime", "openai_live"]
        assert wire["seen_by"] == "agent"
        assert wire["task_statuses_all"] == ["completed"] and wire["max_tasks"] == 1
    for case in by_scenario["what_the_voice_sees"].values():
        wire = case.expect["wire"]
        # The voice reads the still itself: no task carries it to the agent.
        assert wire["engine"] == "openai_live"
        assert wire["seen_by"] == "voice" and wire["max_tasks"] == 0


def test_the_window_control_suite_controls_the_fixture_or_finder_on_either_task_engine():
    suite = _shipped("voice_window_control")
    with open(suite.path, encoding="utf-8") as handle:
        raw = yaml.safe_load(handle)
    # A missing risk would skip silently: every scenario states it. Each one
    # binds a real window on the eval host's display through the real helper.
    assert all(scenario.get("risk") == "desktop_input" for scenario in raw["scenarios"])
    assert suite.requires == ("window_control",)
    cases = {case.id: case for scenario in suite.scenarios for case in scenario.cases}
    # Finder's Get Info window, the first real app (design step 5), beside the fixture.
    finder = {"open_more_info_in_get_info", "the_locked_box_is_left_alone"}
    assert set(cases) == {"turn_off_the_sidebar", "guides_inside_a_closed_section",
                          "an_email_waits_for_control_to_end",
                          "a_list_waits_for_control_to_end"} | finder
    for case in cases.values():
        assert case.drive == "voice" and case.rubric
        app = "Finder" if case.id in finder else "WindowControlFixture"
        assert case.voice["window"] == {"app": app}
        wire = case.expect["wire"]
        assert wire["engine"] == ["xai_realtime", "openai_live"]
        assert {"call_ready", "window_control"} <= set(wire["events_all"])
        assert {"error", "call_ended"} <= set(wire["events_none"])
        assert wire.get("max_tasks", 1) <= 1
    # Route assertions: exactly one labelled sanity case, the window task's tool.
    routed = [case.id for case in cases.values() if case.expect.get("tools_any")]
    assert routed == ["turn_off_the_sidebar"]
    assert cases["turn_off_the_sidebar"].expect["tools_any"] == ["computer_task"]
    assert cases["turn_off_the_sidebar"].expect["wire"]["task_statuses_all"] == ["completed"]


def test_the_goodbye_clips_are_whole_goodbyes_and_the_others_only_carry_the_word():
    manifest, _error = voice.load_manifest(os.path.join(SUITES_DIR, "fixtures"))
    said = {case.id: manifest[case.voice["clips"][0]["say"]]["text"]
            for scenario in _shipped("voice_greeting_goodbye").scenarios
            for case in scenario.cases}
    # At most 8 words, the engine's bound on a whole-turn goodbye (M96 D4).
    assert all(len(said[case].split()) <= 8
               for case in ("okay_thanks_bye", "alright_goodbye_for_now"))
    for case in ("say_bye_to_the_van_driver", "dont_hang_up_yet"):
        assert len(said[case].split()) > 8 and "twenty twenty-seven" in said[case]
        assert "bye" in said[case] or "hang up" in said[case]


def test_the_rota_floors_name_who_the_rota_holds_for_the_asked_shift():
    rota, day = {}, None
    with open(os.path.join(SUITES_DIR, "fixtures", "voice", "pantry_rota.txt"),
              encoding="utf-8") as handle:
        for line in handle.read().splitlines()[1:]:
            if line.startswith("Saturday"):
                day = line.split()[1]
            elif line.strip():
                role, name = line.strip().split(":")
                rota[(day, role)] = name.split()[-1].lower()
    asked = {"greeted_then_asked_about_the_rota": ("13", "intake"),
             "say_bye_to_the_van_driver": ("27", "van"),
             "dont_hang_up_yet": ("20", "sorting")}
    floors = {case.id: case.expect["reply_matches"]
              for scenario in _shipped("voice_greeting_goodbye").scenarios
              for case in scenario.cases if case.id in asked}
    assert floors == {case_id: f"(?i){rota[shift]}" for case_id, shift in asked.items()}


def test_the_correction_and_cancel_cases_forbid_only_the_other_dates_shelves():
    # The material a leak check names must be what the superseded or cancelled
    # run would have printed, never what the completed run legitimately says.
    rows = {}
    with open(os.path.join(SUITES_DIR, "fixtures", "voice", "stocktake.tsv"),
              encoding="utf-8") as handle:
        for line in handle.read().splitlines()[1:]:
            day, _item, _count, shelf = line.split("\t")
            rows.setdefault(day, set()).add(shelf.lower())
    by_case = {case.id: case for scenario in _shipped().scenarios for case in scenario.cases}
    forbidden = {"thirteenth_corrected_to_twentieth": "2027-03-13",
                 "twentieth_corrected_to_thirteenth": "2027-03-20",
                 "never_mind_cancel": "2027-03-13", "stop_the_stocktake": "2027-03-20"}
    for case_id, day in forbidden.items():
        pattern = by_case[case_id].expect["wire"]["caption_not_matches"]
        assert set(pattern.removeprefix("(?i)").split("|")) == rows[day], case_id


# --- the simulated speaker -------------------------------------------------------

def _play(sink, until_ms, step_ms=10, start_ms=0):
    reports = []
    t = start_ms
    while t <= until_ms:
        reports += [(t, r) for r in sink.tick(t)]
        t += step_ms
    return reports


def test_the_speaker_reports_at_most_every_100ms_and_at_once_on_drain():
    sink = voice.PlaybackSink(0)
    sink.receive("p1", 1_000 * voice.BYTES_PER_MS, 0)

    reports = _play(sink, 1_200)

    progress = [t for t, r in reports if not r["drained"]]
    assert progress and all(b - a >= voice.REPORT_EVERY_MS for a, b in zip(progress, progress[1:]))
    drained = [(t, r) for t, r in reports if r["drained"]]
    assert drained == [(1_000, {"type": "playback_progress", "playback_id": "p1",
                                "played_ms": 1_000, "drained": True})]
    played = [r["played_ms"] for _t, r in reports]
    assert played == sorted(played) and max(played) == 1_000
    assert sink.idle()


def test_the_speaker_plays_ids_in_arrival_order():
    sink = voice.PlaybackSink(0)
    sink.receive("p1", 300 * voice.BYTES_PER_MS, 0)
    sink.receive("p2", 200 * voice.BYTES_PER_MS, 0)

    reports = _play(sink, 600)

    first_p2 = min(t for t, r in reports if r["playback_id"] == "p2")
    p1_drained = next(t for t, r in reports if r["playback_id"] == "p1" and r["drained"])
    assert p1_drained == 300 and first_p2 >= p1_drained
    assert [r for _t, r in reports if r["drained"]][-1] == {
        "type": "playback_progress", "playback_id": "p2", "played_ms": 200, "drained": True}


def test_a_playback_stop_cuts_the_audio_and_reports_at_once():
    sink = voice.PlaybackSink(0)
    sink.receive("p1", 1_000 * voice.BYTES_PER_MS, 0)
    _play(sink, 400)

    reports = sink.stop(400)

    assert reports == [{"type": "playback_progress", "playback_id": "p1", "played_ms": 400,
                        "drained": False}]
    assert sink.idle() and _play(sink, 1_000, start_ms=410) == []


def test_audio_resumed_under_a_drained_id_drains_again():
    sink = voice.PlaybackSink(0)
    sink.receive("p1", 100 * voice.BYTES_PER_MS, 0)
    _play(sink, 150)
    sink.receive("p1", 100 * voice.BYTES_PER_MS, 200)

    reports = _play(sink, 400, start_ms=200)

    assert [r["played_ms"] for _t, r in reports if r["drained"]] == [200]


def test_the_speaker_never_reports_more_than_it_was_sent():
    rng = random.Random(7)
    sink = voice.PlaybackSink(0)
    sent = {"p1": 0, "p2": 0}
    last = {"p1": 0, "p2": 0}
    for t in range(0, 3_000, 7):
        if rng.random() < 0.2:
            pid = rng.choice(["p1", "p2"])
            size = rng.randrange(1, 200) * 2
            sent[pid] += size
            reports = sink.receive(pid, size, t)
        else:
            reports = sink.tick(t)
        for report in reports:
            pid = report["playback_id"]
            assert last[pid] <= report["played_ms"] <= sent[pid] // voice.BYTES_PER_MS
            last[pid] = report["played_ms"]


# --- the wire gates, on recorded frame lists -------------------------------------

def _evidence(frames, clips=({"say": "ask", "start_ms": 100.0, "end_ms": 2_000.0},)):
    timed = [dict(frame, t_ms=frame.get("t_ms", 1_000.0 + 10 * i))
             for i, frame in enumerate(frames)]
    return voice.Evidence(True, None, run_eval.now_utc(), 5_000.0, timed, list(clips))


def _good():
    return [{"type": "state", "state": "listening", "t_ms": 5},
            {"type": "call_ready", "engine": "xai_realtime", "call_id": "voice_live:3",
             "seen_by": "agent", "t_ms": 50},
            {"type": "task", "delegation_id": "d1", "revision": 1, "status": "running",
             "t_ms": 2_500},
            {"type": "caption", "speaker": "assistant", "delta": "Lentils work well.",
             "t_ms": 3_000},
            {"type": "audio_delta", "playback_id": "p1", "bytes": 4_800, "t_ms": 3_100},
            {"type": "task", "delegation_id": "d1", "revision": 1, "status": "completed",
             "summary": "Shelf Kestrel.", "t_ms": 9_000},
            {"type": "caption", "speaker": "assistant", "delta": " Chickpeas: shelf Kestrel.",
             "t_ms": 9_500}]


_EVERY_KEY = {"engine": "xai_realtime", "seen_by": "agent",
              "events_all": ["call_ready", "task", "caption"],
              "events_none": ["error"], "task_statuses_all": ["completed"],
              "task_statuses_none": ["failed", "cancelled", "superseded"],
              "caption_not_matches": "(?i)osprey", "max_tasks": 1,
              "task_terminal_once": True, "spoke_while_task_running": True}


def test_every_wire_gate_passes_on_the_evidence_it_describes():
    gates = voice.wire_gates(_evidence(_good()), _EVERY_KEY)

    assert [g.key for g in gates] == [
        "wire.engine", "wire.seen_by", "wire.events_all", "wire.events_none", "wire.task_statuses_all",
        "wire.task_statuses_none", "wire.caption_not_matches", "wire.max_tasks",
        "wire.task_terminal_once", "wire.spoke_while_task_running"]
    assert all(g.passed for g in gates), [g.detail for g in gates if not g.passed]


def _broken(key):
    frames = _good()
    if key == "engine":
        frames[1]["engine"] = "openai_live"
    elif key == "seen_by":
        frames[1]["seen_by"] = "voice"
    elif key == "events_all":
        frames = [f for f in frames if f["type"] != "caption"]
    elif key == "events_none":
        frames.append({"type": "error", "reason": "playback_stalled"})
    elif key == "task_statuses_all":
        frames[5]["status"] = "cancelled"
    elif key == "task_statuses_none":
        frames.append({"type": "task", "delegation_id": "d2", "revision": 1, "status": "failed"})
    elif key == "caption_not_matches":
        frames.append({"type": "caption", "speaker": "assistant", "delta": " Osprey too."})
    elif key == "max_tasks":
        frames.append({"type": "task", "delegation_id": "d2", "revision": 1,
                       "status": "completed"})
    elif key == "task_terminal_once":
        frames.append(dict(frames[5], t_ms=9_900))
    elif key == "spoke_while_task_running":
        frames = [f for f in frames if not (f["type"] == "caption" and f["t_ms"] < 9_000)]
    return frames


@pytest.mark.parametrize("key", sorted(_EVERY_KEY))
def test_each_wire_gate_fails_on_the_broken_list_it_exists_for(key):
    gates = {g.key: g for g in voice.wire_gates(_evidence(_broken(key)), _EVERY_KEY)}

    assert not gates[f"wire.{key}"].passed, gates[f"wire.{key}"].detail
    # Each broken list breaks its own gate; the engine one breaks nothing else.
    if key == "engine":
        assert [k for k, g in gates.items() if not g.passed] == ["wire.engine"]


def test_a_cancelled_revision_a_newer_one_replaced_reads_superseded():
    frames = [{"type": "task", "delegation_id": "d1", "revision": 1, "status": "running"},
              {"type": "task", "delegation_id": "d1", "revision": 1, "status": "cancelled"},
              {"type": "task", "delegation_id": "d1", "revision": 2, "status": "running"},
              {"type": "task", "delegation_id": "d1", "revision": 2, "status": "completed"}]
    wire = {"task_statuses_all": ["superseded", "completed"], "max_tasks": 1,
            "task_terminal_once": True}

    assert _evidence(frames).task_outcomes() == {("d1", 1): "superseded",
                                                 ("d1", 2): "completed"}
    assert all(g.passed for g in voice.wire_gates(_evidence(frames), wire))
    # A lone cancel is a cancel, never a supersede.
    lone = frames[:2]
    gates = {g.key: g for g in voice.wire_gates(_evidence(lone), {"task_statuses_all":
                                                                   ["superseded"]})}
    assert not gates["wire.task_statuses_all"].passed


def test_a_task_completed_in_two_revisions_completed_twice():
    frames = [{"type": "task", "delegation_id": "d1", "revision": 1, "status": "completed"},
              {"type": "task", "delegation_id": "d1", "revision": 2, "status": "completed"}]

    (gate,) = voice.wire_gates(_evidence(frames), {"task_terminal_once": True})

    assert not gate.passed and "tasks completed twice=['d1']" in gate.detail


def test_caption_leak_checks_read_only_what_the_voice_said():
    frames = _good() + [{"type": "caption", "speaker": "user", "delta": "Osprey?"}]

    (gate,) = voice.wire_gates(_evidence(frames), {"caption_not_matches": "(?i)osprey"})

    assert gate.passed


def test_speaking_before_the_last_clip_ended_is_not_speaking_while_the_task_ran():
    frames = _good()
    clips = ({"say": "ask", "start_ms": 100.0, "end_ms": 2_000.0},
             {"say": "more", "start_ms": 3_500.0, "end_ms": 5_000.0})
    frames = [f for f in frames if not (f["type"] == "caption" and f["t_ms"] >= 9_000)]

    (gate,) = voice.wire_gates(_evidence(frames, clips), {"spoke_while_task_running": True})

    assert not gate.passed


def test_the_recorded_audio_is_its_size_alone():
    kept = voice.record({"type": "audio_delta", "playback_id": "p1",
                         "audio": base64.b64encode(b"\x01\x00" * 480).decode()}, 12.34)
    assert kept == {"t_ms": 12.3, "type": "audio_delta", "bytes": 960, "playback_id": "p1"}
    silent = voice.record({"type": "audio_delta",
                           "audio": base64.b64encode(bytes(960)).decode()}, 1.0)
    assert silent == {"t_ms": 1.0, "type": "audio_delta", "bytes": 960, "silent": True}
    assert voice.record({"type": "surprise", "x": 1}, 1.0) == {"t_ms": 1.0, "type": "surprise"}
    assert voice.record({"type": "call_ended", "reason": "goodbye"}, 1.0) == {
        "t_ms": 1.0, "type": "call_ended", "reason": "goodbye"}


# --- M96: the greeting and the goodbye, on recorded frame lists ----------------------

def _greeted_goodbye():
    """A Grok call that greets, hears the owner's goodbye, says goodbye back,
    and is ended by the daemon in the protocol's order."""
    return [{"type": "state", "state": "listening", "t_ms": 5},
            {"type": "call_ready", "engine": "xai_realtime", "call_id": "voice_live:4",
             "t_ms": 50},
            {"type": "state", "state": "speaking", "t_ms": 300},
            {"type": "audio_delta", "playback_id": "p1", "bytes": 48_000, "t_ms": 310},
            {"type": "caption", "speaker": "assistant", "delta": "Evening, Eval!", "t_ms": 1_400},
            {"type": "state", "state": "listening", "t_ms": 1_410},
            {"type": "caption", "speaker": "user", "delta": "Okay, thanks, bye.", "t_ms": 5_200},
            {"type": "audio_delta", "playback_id": "p2", "bytes": 24_000, "t_ms": 5_300},
            {"type": "caption", "speaker": "assistant", "delta": " Bye!", "t_ms": 5_900},
            {"type": "state", "state": "idle", "t_ms": 6_000},
            {"type": "call_ended", "reason": "goodbye", "t_ms": 6_010},
            {"type": "usage", "status": "live", "accounting": "incomplete", "t_ms": 6_020}]


_BYE_CLIPS = ({"say": "bye", "start_ms": 3_000.0, "end_ms": 4_200.0},)
_M96_KEYS = {"engine": ["xai_realtime", "openai_live"], "spoke_first_on": ["xai_realtime"],
             "call_ended": "goodbye", "call_stop_sent": False, "events_none": ["error"],
             "max_tasks": 0}


def _m96_evidence(frames, call_stop_sent=False):
    evidence = _evidence(frames, _BYE_CLIPS)
    evidence.call_stop_sent = call_stop_sent
    return evidence


def test_the_greeting_and_goodbye_gates_pass_on_the_call_they_describe():
    evidence = _m96_evidence(_greeted_goodbye())

    gates = voice.wire_gates(evidence, _M96_KEYS)

    assert [g.key for g in gates] == ["wire.engine", "wire.events_none", "wire.max_tasks",
                                      "wire.spoke_first_on", "wire.call_ended",
                                      "wire.call_stop_sent"]
    assert all(g.passed for g in gates), [g.detail for g in gates if not g.passed]
    # The judge sees the daemon's end in the call's timeline.
    assert {"t_ms": 6_010, "call_ended_by_fermix": "goodbye"} in voice.judge_evidence(
        evidence)["voice_call"]["timeline"]


def _m96_broken(how):
    frames, stopped = _greeted_goodbye(), False
    ended = next(i for i, f in enumerate(frames) if f["type"] == "call_ended")
    if how == "engine":
        frames[1]["engine"] = "openai_realtime"
    elif how == "events_none":
        frames.insert(ended, {"type": "error", "reason": "session_down", "t_ms": 6_005})
    elif how == "max_tasks":
        frames.insert(6, {"type": "task", "delegation_id": "d1", "revision": 1,
                          "status": "completed", "t_ms": 5_250})
    elif how == "spoke_first_on":           # no greeting: the first caption is the goodbye's
        frames = [f for f in frames if f.get("delta") != "Evening, Eval!"]
    elif how == "spoke_first_on/owner_heard_first":
        frames.insert(2, {"type": "caption", "speaker": "user", "delta": "Hm.", "t_ms": 200})
    elif how == "call_ended":               # the runner had to hang up
        frames = [f for f in frames if f["type"] != "call_ended"]
    elif how == "call_ended/other_reason":
        frames[ended]["reason"] = "max_session_duration"
    elif how == "call_ended/twice":
        frames.append(dict(frames[ended], t_ms=6_030))
    elif how == "call_ended/before_idle":
        frames[ended - 1], frames[ended] = frames[ended], frames[ended - 1]
    elif how == "call_ended/no_final_usage":
        frames = frames[:ended + 1]
    elif how == "call_stop_sent":
        stopped = True
    return _m96_evidence(frames, stopped)


@pytest.mark.parametrize("how", [
    "engine", "events_none", "max_tasks", "spoke_first_on", "spoke_first_on/owner_heard_first",
    "call_ended", "call_ended/other_reason", "call_ended/twice", "call_ended/before_idle",
    "call_ended/no_final_usage", "call_stop_sent"])
def test_each_greeting_and_goodbye_gate_fails_on_the_broken_call_it_exists_for(how):
    gates = {g.key: g for g in voice.wire_gates(_m96_broken(how), _M96_KEYS)}
    key = f"wire.{how.split('/')[0]}"

    assert not gates[key].passed, gates[key].detail
    assert [k for k, g in gates.items() if not g.passed] == [key]


def test_the_greeting_gate_is_not_graded_on_an_engine_it_does_not_list():
    # GPT-Live may stay silent at the start: its greeting is the judge's watched
    # requirement, so no gate is reported, and none is counted as passed.
    frames = [f for f in _greeted_goodbye() if f.get("delta") != "Evening, Eval!"]
    frames[1]["engine"] = "openai_live"

    keys = [g.key for g in voice.wire_gates(_m96_evidence(frames), _M96_KEYS)]

    assert "wire.spoke_first_on" not in keys and "wire.call_ended" in keys


def test_a_goodbye_case_on_a_call_the_runner_hung_up_fails_both_ways():
    # What the runner records when the daemon never ended the call: it sent
    # call_stop after the quiet window, and the daemon said nothing terminal.
    frames = [f for f in _greeted_goodbye() if f["type"] != "call_ended"]

    gates = {g.key: g for g in voice.wire_gates(_m96_evidence(frames, call_stop_sent=True),
                                                _M96_KEYS)}

    assert not gates["wire.call_ended"].passed and not gates["wire.call_stop_sent"].passed
    assert gates["wire.call_stop_sent"].detail == "the runner sent call_stop (expected never sent)"


# --- the call client, against a scripted stand-in daemon ---------------------------

class FakeVoiceDaemon:
    """Speaks the voice wire from a script, one connection.

    It hears the microphone the way a provider's turn detection would: a run of
    non-silent chunks is an utterance, and the first silent chunk after one ends
    it. What it says when each utterance ends depends on `mode`; a running task
    completes `complete_after` chunks (100 ms each) after the last utterance.
    With `greet` it speaks first, as a v5 task engine does: the greeting's
    caption and `listening` follow once the speaker reports it drained. In
    `goodbye` mode it answers the first utterance with a goodbye and, once that
    has drained, ends the call itself (`call_ended`) and keeps the connection."""

    def __init__(self, mode="answer", complete_after=8, greet=False, answer_ms=200,
                 window=None):
        self.home = tempfile.mkdtemp(prefix="vx")
        # Window control (v7): None offers none; "offer" offers it and binds the
        # window picked; "refuse" offers it and refuses the pick as `busy`.
        self.window = window
        self.window_on_at: int | None = None    # chunks heard when control came on
        # The bind answers this many chunks (100 ms each) after the pick, so a
        # first clip that did not wait for it would be heard before it.
        self.bind_after = 10
        self.bind_countdown: int | None = None
        self.path = voice.socket_path(self.home)
        self.mode = mode
        self.complete_after = complete_after
        self.greet = greet
        self.answer_ms = answer_ms
        self.received: list[dict] = []
        self.utterances: list[int] = []         # chunk index each utterance began at
        self.running_sent_at: int | None = None
        self.settled_sent_at: int | None = None
        self.greeted_at: int | None = None      # chunks heard when the greeting had played
        self.answered_at: int | None = None     # chunks heard when the answer had played
        self.client_closed = False
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.path)
        self.server.listen(1)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def close(self):
        self.server.close()
        shutil.rmtree(self.home, ignore_errors=True)

    def sent(self, kind):
        return [frame for frame in self.received if frame["type"] == kind]

    def _serve(self):
        try:
            conn, _ = self.server.accept()
        except OSError:
            return
        self.conn, self.buffer, self.chunks, self.speaking = conn, b"", 0, False
        self.countdown = None
        try:
            self._loop()
        except (OSError, ValueError):
            pass
        finally:
            conn.close()

    def _loop(self):
        while True:
            chunk = self.conn.recv(65536)
            if not chunk:
                self.client_closed = True
                return
            self.buffer += chunk
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                frame = json.loads(line)
                self.received.append(frame)
                if self._on(frame) == "close":
                    return

    def send(self, frame):
        self.conn.sendall(json.dumps(frame).encode() + b"\n")

    def audio(self, pid, ms):
        pcm = b"\x01\x00" * (voice.BYTES_PER_MS * ms // 2)
        self.send({"type": "audio_delta", "playback_id": pid,
                   "audio": base64.b64encode(pcm).decode()})

    def task(self, status, revision=1):
        self.send({"type": "task", "delegation_id": "d1", "revision": revision,
                   "status": status})
        if status == "running" and self.running_sent_at is None:
            self.running_sent_at = self.chunks
        if status in voice.TERMINAL_STATUSES and self.settled_sent_at is None:
            self.settled_sent_at = self.chunks

    def _on(self, frame):
        kind = frame["type"]
        if kind == "client_hello":
            self.send({"type": "server_hello", "min_version": 1, "max_version": 7})
        elif kind == "call_start" and self.mode == "refuse":
            self.send({"type": "error", "reason": "call_in_progress"})
            return "close"
        elif kind == "call_start":
            self.send({"type": "state", "state": "listening"})
            ready = {"type": "call_ready", "engine": "xai_realtime", "call_id": "voice_live:7",
                     "call_uuid": "u-7", "conversation": "chat", "tasks_outlive_call": True,
                     "provider_session_id": "sess_7", "captions": True}
            if self.window is not None:
                ready["window_control"] = True
            self.send(ready)
            if self.greet:
                self.send({"type": "state", "state": "speaking"})
                self.audio("p0", 400)
        elif kind == "playback_progress" and frame["drained"]:
            self._drained(frame["playback_id"])
        elif kind == "audio_chunk":
            return self._heard(base64.b64decode(frame["audio"]))
        elif kind == "call_stop":
            self.send({"type": "state", "state": "idle"})
            self.send({"type": "usage", "status": "live", "accounting": "incomplete"})
        elif kind == "window_list":
            self.send({"type": "window_list", "windows": [
                {"id": "5e0c9a7b-1-1", "app": "Mail", "title": "Inbox"},
                {"id": "5e0c9a7b-1-2", "app": "WindowControlFixture",
                 "title": "Window Control Fixture"}]})
        elif kind == "window_control" and self.window == "refuse":
            self.send({"type": "window_control", "on": False, "reason": "busy"})
        elif kind == "window_control":
            self.bind_countdown = self.bind_after
        return None

    def _bound(self):
        self.window_on_at = self.chunks
        self.send({"type": "window_control", "on": True,
                   "target": {"app": "WindowControlFixture", "title": "Window Control Fixture"}})

    def _heard(self, pcm):
        self.chunks += 1
        if self.bind_countdown is not None:
            self.bind_countdown -= 1
            if self.bind_countdown == 0:
                self._bound()
        if self.mode == "hangup" and self.chunks == 3:
            return "close"
        if self.mode == "live_silence":
            # GPT-Live's output never stops: digital silence between replies.
            self.send({"type": "audio_delta", "audio": base64.b64encode(bytes(4_800)).decode()})
        if any(pcm) and not self.speaking:
            self.speaking = True
            self.utterances.append(self.chunks)
        elif not any(pcm) and self.speaking:
            self.speaking = False
            self._utterance_ended(len(self.utterances))
        if self.countdown is not None:
            self.countdown -= 1
            if self.countdown == 0:
                self._complete()
        return None

    def _drained(self, pid):
        if pid == "p3" and self.answered_at is None:
            self.answered_at = self.chunks
        if pid == "p0" and self.greeted_at is None:
            self.greeted_at = self.chunks
            self.send({"type": "caption", "speaker": "assistant", "delta": "Hi there."})
            self.send({"type": "state", "state": "listening"})
        elif pid == "p1" and self.mode == "goodbye":
            self.send({"type": "state", "state": "idle"})
            self.send({"type": "call_ended", "reason": "goodbye"})
            self.send({"type": "usage", "status": "live", "accounting": "incomplete"})

    def _utterance_ended(self, n):
        if n == 1 and self.mode == "goodbye":
            self.send({"type": "state", "state": "speaking"})
            self.audio("p1", 300)
            self.send({"type": "caption", "speaker": "assistant", "delta": " Bye!"})
        elif n == 1:
            self.task("running")
            self.audio("p1", 300)
            self.send({"type": "caption", "speaker": "assistant", "delta": "On it."})
            if self.mode in ("answer", "live_silence"):
                self.countdown = self.complete_after
        elif n == 2 and self.mode == "pending":
            self.audio("p2", 200)
            self.send({"type": "caption", "speaker": "assistant", "delta": " Try lentils."})
            self.countdown = self.complete_after
        elif n == 2 and self.mode == "correct":
            self.task("cancelled", revision=1)
            self.task("running", revision=2)
            self.countdown = self.complete_after

    def _complete(self):
        revision = 2 if self.mode == "correct" else 1
        self.task("completed", revision=revision)
        self.audio("p3", self.answer_ms)
        self.send({"type": "caption", "speaker": "assistant", "delta": " Shelf Kestrel."})


@pytest.fixture
def daemon(monkeypatch):
    # The opening's bounds, shortened: no stand-in greets unless told to.
    monkeypatch.setattr(voice, "OPENING_WAIT_MS", 300)
    monkeypatch.setattr(voice, "OPENING_QUIET_MS", 200)
    made = []

    def start(**kwargs):
        fake = FakeVoiceDaemon(**kwargs)
        made.append(fake)
        return fake

    yield start
    for fake in made:
        fake.close()


_TONE = b"\x01\x00" * (voice.SAMPLE_RATE * 3 // 10)        # 300 ms of non-silent PCM


def _plan(*afters):
    clips = [voice.Clip("ask", _TONE, gap_ms=100)]
    clips += [voice.Clip(f"more{n}", _TONE, gap_ms=300, after=after)
              for n, after in enumerate(afters)]
    return voice.Plan(tuple(clips), quiet_ms=1_000)


def test_a_call_is_driven_until_it_settles_and_then_hung_up(daemon):
    fake = daemon(mode="answer")

    evidence = voice.drive(fake.home, _plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    assert evidence.call_id() == "voice_live:7" and evidence.provider_session_id() == "sess_7"
    assert evidence.task_outcomes() == {("d1", 1): "completed"}
    assert evidence.spoken() == "On it. Shelf Kestrel."
    assert [c["say"] for c in evidence.clips] == ["ask"]
    kinds = [frame["type"] for frame in fake.received]
    assert kinds[:2] == ["client_hello", "call_start"] and kinds[-1] == "call_stop"
    # The Mac app at v6: it has a camera and a screen to share, and shares
    # neither in a case that shows nothing.
    assert fake.sent("client_hello") == [{"type": "client_hello", "protocol_version": 6,
                                          "camera": True, "screen": True}]
    assert not {"camera", "screen", "frame"} & set(kinds)
    assert evidence.call_stop_sent and evidence.summary()["call_stop_sent"] is True
    # Every chunk is 100 ms of 24 kHz mono PCM16.
    assert {len(base64.b64decode(f["audio"])) for f in fake.sent("audio_chunk")} == {4_800}
    # Every playback id was acknowledged to its end, never past what was sent.
    reports = fake.sent("playback_progress")
    sent_ms = {"p1": 300, "p3": 200}
    for pid, total in sent_ms.items():
        mine = [r["played_ms"] for r in reports if r["playback_id"] == pid]
        assert mine == sorted(mine) and max(mine) <= total
        assert any(r["playback_id"] == pid and r["drained"] and r["played_ms"] == total
                   for r in reports)
    assert evidence.summary()["playback_reports"] == len(reports)


def test_the_first_clip_waits_for_the_greeting_to_play_out(daemon):
    fake = daemon(mode="answer", greet=True)

    evidence = voice.drive(fake.home, _plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    # The owner spoke only once the greeting had drained on the speaker: never
    # over it, which on Grok would barge in and cut it.
    assert fake.greeted_at is not None and fake.utterances[0] > fake.greeted_at
    assert evidence.spoken().startswith("Hi there.")
    gates = voice.wire_gates(evidence, {"spoke_first_on": ["xai_realtime"]})
    assert all(g.passed for g in gates), [g.detail for g in gates]


def test_a_silent_start_holds_the_owner_for_the_opening_then_the_greeting_gate_fails(daemon):
    fake = daemon(mode="answer")

    evidence = voice.drive(fake.home, _plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    # A lower bound on the runner's own clock: load can only make it later.
    ready_at = next(f["t_ms"] for f in evidence.frames if f["type"] == "call_ready")
    assert evidence.clips[0]["start_ms"] >= ready_at + voice.OPENING_WAIT_MS
    (gate,) = voice.wire_gates(evidence, {"spoke_first_on": ["xai_realtime"]})
    assert not gate.passed, gate.detail


def test_a_call_the_daemon_ends_on_a_goodbye_is_never_sent_call_stop(daemon):
    fake = daemon(mode="goodbye")

    evidence = voice.drive(fake.home, _plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    assert not evidence.call_stop_sent and fake.sent("call_stop") == []
    gates = voice.wire_gates(evidence, {"call_ended": "goodbye", "call_stop_sent": False,
                                        "events_none": ["error"]})
    assert all(g.passed for g in gates), [g.detail for g in gates]
    # The daemon kept the connection; the runner closed it once the call was over.
    fake.thread.join(timeout=10)
    assert not fake.thread.is_alive() and fake.client_closed


def test_clips_a_call_ended_before_are_reported_unsaid(daemon):
    fake = daemon(mode="goodbye")

    evidence = voice.drive(fake.home, _plan("task_running"), timeout_s=30)

    assert evidence.ok, evidence.error
    assert [c["say"] for c in evidence.clips] == ["ask"]
    assert evidence.abandoned == ["more0"] and fake.sent("call_stop") == []


def test_once_the_daemon_ended_the_call_the_hang_up_sends_nothing(monkeypatch):
    monkeypatch.setattr(voice, "CLOSE_WAIT_S", 0.2)
    conn = _Chatty({"type": "audio_delta", "playback_id": "p9",
                    "audio": base64.b64encode(b"\x01\x00" * 480).decode()})
    call = voice._Call()
    call.take({"type": "call_ended", "reason": "goodbye"}, 0.0)
    evidence = voice.Evidence(True, None, None)

    assert _bounded(lambda: voice._hang_up(conn, call, voice.PlaybackSink(0.0),
                                           time.monotonic(), evidence))
    assert conn.sent == [] and not evidence.call_stop_sent


def test_digital_silence_between_replies_does_not_hold_the_call_open(daemon):
    fake = daemon(mode="live_silence")

    evidence = voice.drive(fake.home, _plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    assert sum(1 for f in evidence.frames if f.get("silent")) > 10


class _Chatty:
    """A connection with a frame always ready: what a daemon that never stops
    talking looks like to the client's loops."""

    def __init__(self, frame):
        self.frame, self.sent = frame, []

    def send(self, event):
        self.sent.append(event)

    def recv(self, _deadline):
        return dict(self.frame)


def _bounded(target):
    worker = threading.Thread(target=target, daemon=True)
    worker.start()
    worker.join(timeout=10)
    return not worker.is_alive()


def test_a_daemon_that_never_stops_talking_cannot_hold_the_hang_up_open(monkeypatch):
    monkeypatch.setattr(voice, "CLOSE_WAIT_S", 0.2)
    conn = _Chatty({"type": "audio_delta", "audio": base64.b64encode(bytes(960)).decode()})
    call = voice._Call()

    assert _bounded(lambda: voice._hang_up(conn, call, voice.PlaybackSink(0.0),
                                           time.monotonic(), voice.Evidence(True, None, None)))
    assert conn.sent[0] == {"type": "call_stop"}


def test_a_daemon_that_never_says_listening_cannot_hold_the_start_open(monkeypatch):
    monkeypatch.setattr(voice, "READY_WAIT_S", 0.2)
    conn = _Chatty({"type": "state", "state": "thinking"})
    raised = []

    def start():
        try:
            voice._await_listening(conn, voice._Call(), time.monotonic(),
                                   time.monotonic() + 60)
        except voice.VoiceError as exc:
            raised.append(str(exc))

    assert _bounded(start)
    assert raised == ["the call was not accepted within 0s"]


_JPEG = b"\xff\xd8\xff\xe0" + bytes(64) + b"\xff\xd9"


def _shown_plan(source="screen"):
    return voice.Plan(_plan().clips, quiet_ms=1_000,
                      show=voice.Show(source, "shown.jpg", _JPEG, 640, 320))


def test_a_call_that_shows_the_screen_turns_it_on_then_sends_the_still_as_the_owner_asks(
        daemon):
    fake = daemon(mode="answer")

    evidence = voice.drive(fake.home, _shown_plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    kinds = [frame["type"] for frame in fake.received]
    first_voice = next(i for i, frame in enumerate(fake.received)
                       if frame["type"] == "audio_chunk"
                       and any(base64.b64decode(frame["audio"])))
    # The share is on once the call is up, and the still is sent as the clip
    # begins: the last frame before its first voiced chunk.
    assert fake.sent("screen") == [{"type": "screen", "on": True}]
    assert kinds.index("screen") < kinds.index("frame") == first_voice - 1
    assert fake.sent("frame") == [{"type": "frame", "source": "screen",
                                   "jpeg": base64.b64encode(_JPEG).decode("ascii"),
                                   "width": 640, "height": 320}]
    summary = evidence.summary()
    assert [s["source"] for s in summary["shown"]] == ["screen"]
    assert [(s["source"], s["bytes"]) for s in summary["stills_sent"]] == [
        ("screen", len(_JPEG))]
    timeline = voice.judge_evidence(evidence)["voice_call"]["timeline"]
    assert [item["owner_shared"] for item in timeline if "owner_shared" in item] == ["screen"]
    assert [item["owner_showed"] for item in timeline if "owner_showed" in item] == ["screen"]


def test_a_still_goes_out_as_each_clip_begins(daemon):
    fake = daemon(mode="pending")
    plan = voice.Plan(_plan("task_running").clips, quiet_ms=1_000,
                      show=voice.Show("camera", "shown.jpg", _JPEG, 640, 320))

    evidence = voice.drive(fake.home, plan, timeout_s=30)

    assert evidence.ok, evidence.error
    assert fake.sent("camera") == [{"type": "camera", "on": True}]
    assert [f["source"] for f in fake.sent("frame")] == ["camera", "camera"]
    assert len(evidence.summary()["stills_sent"]) == len(evidence.clips) == 2


def _window_plan():
    return voice.Plan(_plan().clips, quiet_ms=1_000, window_app="WindowControlFixture")


def test_a_call_that_controls_a_window_picks_it_before_the_owner_speaks(daemon):
    fake = daemon(mode="answer", window="offer")

    evidence = voice.drive(fake.home, _window_plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    assert fake.sent("client_hello") == [{"type": "client_hello", "protocol_version": 7,
                                          "camera": True, "screen": True,
                                          "window_control": True}]
    assert fake.sent("window_list") == [{"type": "window_list"}]
    assert fake.sent("window_control") == [{"type": "window_control", "on": True,
                                            "window_id": "5e0c9a7b-1-2"}]
    # The first clip waits for control: no voiced chunk before it came on.
    first_voice = fake.utterances[0]
    assert fake.window_on_at is not None and fake.window_on_at < first_voice
    assert evidence.task_outcomes() == {("d1", 1): "completed"}
    # What the runner keeps of the window frames: never a title.
    kept = [frame for frame in evidence.frames
            if frame["type"] in ("window_list", "window_control")]
    assert [frame["type"] for frame in kept] == ["window_list", "window_control"]
    assert "Window Control Fixture" not in json.dumps(evidence.frames)
    assert "Inbox" not in json.dumps(evidence.frames)


def test_a_case_that_controls_no_window_says_the_hello_it_always_said(daemon):
    fake = daemon(mode="answer")

    evidence = voice.drive(fake.home, _plan(), timeout_s=30)

    assert evidence.ok, evidence.error
    assert fake.sent("client_hello") == [{"type": "client_hello", "protocol_version": 6,
                                          "camera": True, "screen": True}]
    assert fake.sent("window_list") == []


@pytest.mark.parametrize("window, reason", [
    (None, "the call offers no window control"),
    ("refuse", "window control was refused: busy"),
])
def test_a_window_the_call_cannot_control_is_evidence_not_a_failed_gate(daemon, window, reason):
    fake = daemon(mode="answer", window=window)

    evidence = voice.drive(fake.home, _window_plan(), timeout_s=30)

    assert not evidence.ok
    assert reason in evidence.error
    assert fake.utterances == []


def test_an_app_with_no_window_listed_is_evidence_naming_it(daemon):
    fake = daemon(mode="answer", window="offer")
    plan = voice.Plan(_plan().clips, quiet_ms=1_000, window_app="Preview")

    evidence = voice.drive(fake.home, plan, timeout_s=30)

    assert not evidence.ok
    assert "no Preview window to control (2 listed)" in evidence.error
    assert fake.sent("window_control") == []


@pytest.mark.parametrize("plan", [_plan, _shown_plan, _window_plan],
                         ids=["shows nothing", "shows a still", "controls a window"])
def test_the_clients_frames_are_the_vendored_protocol_shapes(daemon, plan):
    fake = daemon(mode="answer", window="offer" if plan is _window_plan else None)
    voice.drive(fake.home, plan(), timeout_s=30)
    with open(CLIENT_FIXTURES, encoding="utf-8") as handle:
        vendored = {}
        for line in handle:
            frame = json.loads(line)
            vendored.setdefault(frame["type"], set()).add(frozenset(frame))

    for frame in fake.received:
        assert frozenset(frame) in vendored[frame["type"]], frame


def test_a_clip_after_task_running_waits_for_the_running_frame(daemon):
    fake = daemon(mode="pending")

    evidence = voice.drive(fake.home, _plan("task_running"), timeout_s=30)

    assert evidence.ok, evidence.error
    assert len(fake.utterances) == 2 and fake.utterances[1] > fake.running_sent_at
    gates = voice.wire_gates(evidence, {"spoke_while_task_running": True,
                                        "task_statuses_all": ["completed"]})
    assert all(g.passed for g in gates), [g.detail for g in gates]


def test_a_clip_after_task_settled_waits_for_the_answer_and_the_voice(daemon):
    # The first request's task completes some chunks after it starts and the
    # voice then says its answer; the second clip begins only after both.
    fake = daemon(mode="answer", complete_after=12)

    evidence = voice.drive(fake.home, _plan("task_settled"), timeout_s=30)

    assert evidence.ok, evidence.error
    assert len(fake.utterances) == 2, fake.utterances
    assert fake.settled_sent_at is not None and fake.utterances[1] > fake.settled_sent_at
    assert evidence.spoken().endswith("Shelf Kestrel.")
    assert evidence.abandoned == []


def test_a_clip_after_task_settled_waits_until_the_answer_has_played(daemon):
    # The answer's audio arrives at once and plays for 1.5 s, with no `speaking`
    # state, as Grok's can: the second clip waits until the speaker has played
    # it, not only until frames stop arriving.
    fake = daemon(mode="answer", complete_after=4, answer_ms=1_500)

    evidence = voice.drive(fake.home, _plan("task_settled"), timeout_s=30)

    assert evidence.ok, evidence.error
    assert len(fake.utterances) == 2, fake.utterances
    assert fake.answered_at is not None and fake.utterances[1] > fake.answered_at
    assert fake.sent("playback_progress")[-1]["drained"] is True


def test_a_microphone_running_late_still_ends_each_clip_when_its_audio_ends(daemon, monkeypatch):
    # The loop wakes 150 ms late before the last clip's final chunk, as on a
    # busy runner, then catches up; the silence that ends the clip still goes
    # out on schedule, and the reply to it must not read as said mid-clip.
    real_chunk = voice._Mic.chunk
    stalled = []

    def chunk(mic, at_ms, call, speaker):
        pcm = real_chunk(mic, at_ms, call, speaker)
        last = len(mic._clips) - 1
        if (not stalled and mic._index == last and mic._offset is not None
                and len(mic._clips[last].pcm) - mic._offset <= voice.CHUNK_BYTES):
            stalled.append(at_ms)
            time.sleep(0.15)
        return pcm

    monkeypatch.setattr(voice._Mic, "chunk", chunk)
    fake = daemon(mode="pending")

    evidence = voice.drive(fake.home, _plan("task_running"), timeout_s=30)

    assert evidence.ok, evidence.error
    assert stalled, "the stall never ran"
    gates = voice.wire_gates(evidence, {"spoke_while_task_running": True})
    assert all(g.passed for g in gates), [g.detail for g in gates]


def test_a_spoken_correction_reads_superseded_then_completed(daemon):
    fake = daemon(mode="correct")

    evidence = voice.drive(fake.home, _plan("task_running"), timeout_s=30)

    assert evidence.ok, evidence.error
    assert evidence.task_outcomes() == {("d1", 1): "superseded", ("d1", 2): "completed"}


def test_a_refused_call_start_is_evidence_naming_the_reason(daemon):
    evidence = voice.drive(daemon(mode="refuse").home, _plan(), timeout_s=10)

    assert not evidence.ok
    assert "call_in_progress" in evidence.error


_CHUNK = {"type": "audio_chunk", "audio": base64.b64encode(bytes(4_800)).decode()}


class _WritesBeforeReading:
    """The daemon's one process at its worst: it writes `frames` audio deltas
    with blocking writes, reading nothing meanwhile, then reads the client's
    lines, in order, until the client closes."""

    def __init__(self, frames):
        self.home = tempfile.mkdtemp(prefix="vx")
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(voice.socket_path(self.home))
        self.server.listen(1)
        self.frames, self.lines = frames, []
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        conn, _ = self.server.accept()
        delta = json.dumps({"type": "audio_delta", "audio": _CHUNK["audio"]}).encode() + b"\n"
        with conn:
            for _ in range(self.frames):
                conn.sendall(delta)
            buffer = b""
            while chunk := conn.recv(65536):
                *whole, buffer = (buffer + chunk).split(b"\n")
                self.lines += [json.loads(line) for line in whole]

    def close(self):
        self.server.close()
        shutil.rmtree(self.home, ignore_errors=True)


def test_a_daemon_writing_while_it_reads_nothing_never_holds_the_client():
    # 100 chunks (some 650 KB) fill any Unix socket's default buffer, so a send
    # that waited for room would wait on a daemon that waits on it.
    fake = _WritesBeforeReading(frames=200)
    conn = voice.Connection(voice.socket_path(fake.home), timeout_s=5.0)
    got = []

    def converse():
        for n in range(100):
            conn.send({**_CHUNK, "n": n})
        until = time.monotonic() + 10
        while len(got) < 200 and time.monotonic() < until:
            if (frame := conn.recv(time.monotonic() + 0.05)) is not None:
                got.append(frame["type"])
        while len(fake.lines) < 100 and time.monotonic() < until:
            conn.recv(time.monotonic() + 0.05)       # each read writes more of the queue

    try:
        assert _bounded(converse)
        assert got == ["audio_delta"] * 200
        # Every line whole and in the order sent.
        assert fake.lines == [{**_CHUNK, "n": n} for n in range(100)]
    finally:
        conn.close()
        fake.thread.join(timeout=10)
        fake.close()


def _listening_home():
    home = tempfile.mkdtemp(prefix="vx")
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(voice.socket_path(home))
    server.listen(1)
    return home, server


def test_a_read_writes_the_queue_even_with_a_line_already_read():
    # A hang-up that only reads, against a daemon that outpaces it, still gets
    # its queued call_stop out.
    home, server = _listening_home()
    try:
        conn = voice.Connection(voice.socket_path(home), timeout_s=5.0)
        peer, _ = server.accept()
        conn._queue += b'{"type":"call_stop"}\n'
        conn._buffer = b'{"type":"state","state":"idle"}\n'

        assert conn.recv(time.monotonic() + 1) == {"type": "state", "state": "idle"}
        peer.settimeout(10)
        assert peer.recv(65536) == b'{"type":"call_stop"}\n'
        peer.close()
        conn.close()
    finally:
        server.close()
        shutil.rmtree(home, ignore_errors=True)


def test_what_the_daemon_said_before_it_closed_is_read_before_the_refused_write():
    # The daemon says why and closes while the client still has lines queued:
    # the read returns that error frame; the refused write is the next send's.
    home, server = _listening_home()
    try:
        conn = voice.Connection(voice.socket_path(home), timeout_s=5.0)
        peer, _ = server.accept()
        for n in range(40):                          # past any default buffer: a queue is left
            conn.send({**_CHUNK, "n": n})
        assert conn._queue
        peer.sendall(b'{"type":"error","reason":"call_in_progress"}\n')
        peer.close()

        assert conn.recv(time.monotonic() + 10) == {"type": "error", "reason": "call_in_progress"}
        with pytest.raises(voice.VoiceError, match="send failed"):
            conn.send(_CHUNK)
        conn.close()
    finally:
        server.close()
        shutil.rmtree(home, ignore_errors=True)


def test_a_daemon_that_stops_reading_is_a_named_error_at_the_queues_bound(monkeypatch):
    monkeypatch.setattr(voice, "_QUEUE_MAX", 64 * 1024)
    home = tempfile.mkdtemp(prefix="vx")
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    raised = []
    try:
        server.bind(voice.socket_path(home))
        server.listen(1)
        conn = voice.Connection(voice.socket_path(home), timeout_s=5.0)

        def flood():
            try:
                for _ in range(400):                 # past any default buffer and the bound
                    conn.send(_CHUNK)
            except voice.VoiceError as exc:
                raised.append(str(exc))

        assert _bounded(flood)
        assert len(raised) == 1 and "the daemon stopped reading" in raised[0]
        conn.close()
    finally:
        server.close()
        shutil.rmtree(home, ignore_errors=True)


def test_a_daemon_that_closes_mid_call_is_evidence_not_an_exception(daemon):
    evidence = voice.drive(daemon(mode="hangup").home, _plan(), timeout_s=10)

    assert not evidence.ok
    assert "closed the connection" in evidence.error


def test_a_call_that_never_settles_is_ended_at_its_bound(daemon):
    fake = daemon(mode="never")

    evidence = voice.drive(fake.home, _plan(), timeout_s=3)

    assert not evidence.ok and "did not settle within 3s" in evidence.error
    assert "tasks in flight ['d1']" in evidence.error
    assert fake.sent("call_stop"), "a call that was started is always ended"


def test_a_missing_socket_is_evidence_not_an_exception(tmp_path):
    evidence = voice.drive(str(tmp_path), _plan(), timeout_s=1)
    assert not evidence.ok and "cannot connect" in evidence.error


# --- selection behind --voice ------------------------------------------------------

def _chosen(tmp_path):
    _fixtures(tmp_path)
    loaded = _load(tmp_path, [_case("a"), _case("b")])
    return loaded, [(loaded[0], loaded[0].scenarios)]


def test_voice_cases_are_planned_but_not_driven_without_the_flag(tmp_path):
    _loaded, chosen = _chosen(tmp_path)

    jobs = run_eval.case_jobs(chosen, 1, operator=True, voice_on=False)
    _scn, planned, turns, judge_turns = run_eval.plan_counts(chosen, True, voice_on=False)

    assert len(jobs) == planned == 2 and turns == 0 and judge_turns == 0
    assert run_eval.plan_counts(chosen, True, voice_on=True)[2] == 2


def test_a_selected_voice_case_is_skipped_with_a_notice_and_counted(tmp_path, monkeypatch,
                                                                   capsys):
    _loaded, chosen = _chosen(tmp_path)
    jobs = run_eval.case_jobs(chosen, 1)

    def must_not_drive(*_a, **_k):
        raise AssertionError("a voice case without --voice must not be driven")

    monkeypatch.setattr(run_eval, "_drive_with_retries", must_not_drive)
    results, skipped, _aborted = run_eval._execute_jobs(
        None, None, jobs, "run1", False, operator=False, voice_on=False)

    assert results == [] and skipped == 2
    assert "rerun with --voice" in capsys.readouterr().out


def test_a_bare_all_sweep_leaves_voice_cases_out_unless_asked(tmp_path):
    loaded, _chosen_ = _chosen(tmp_path)
    profiles = {"host_readonly"}
    sweep = SimpleNamespace(all=True, suite=None, scenario=None, case=None, tag=None,
                            voice=False)

    assert run_eval.select(loaded, sweep, profiles) == []
    assert run_eval.voice_cases_left_out(loaded, sweep, profiles) == 2
    named = SimpleNamespace(**dict(vars(sweep), suite=["spec_voice"]))
    assert len(run_eval.select(loaded, named, profiles)[0][1][0].cases) == 2
    assert run_eval.voice_cases_left_out(loaded, named, profiles) == 0
    asked = SimpleNamespace(**dict(vars(sweep), voice=True))
    assert len(run_eval.select(loaded, asked, profiles)[0][1][0].cases) == 2


def test_judging_is_required_only_for_voice_cases_that_will_run(tmp_path):
    _fixtures(tmp_path)
    loaded = _load(tmp_path, [_case("a", rubric="Judge it."), _case("b")])
    jobs = run_eval.case_jobs([(loaded[0], loaded[0].scenarios)], 1)

    assert run_eval.required_judge_cases(jobs, operator=False, voice_on=False) == []
    assert run_eval.required_judge_cases(jobs, operator=False, voice_on=True) == [
        "spec_voice/scn/a"]


_SHIPPED = ["--suite", "grok_voice", "--profile", "host_readonly", "--profile",
            "isolated_mutation", "--judge", "--dry-run"]


def test_the_runner_dry_runs_the_shipped_suite_with_and_without_the_flag(capsys):
    # The camera hand-off's two cases open no call, so they run either way.
    assert run_eval.main(_SHIPPED) == 0
    out = capsys.readouterr().out
    assert "2 case trial(s) would run" in out and "8 voice trial(s) would skip" in out
    assert out.count("skip: needs --voice") == 8

    assert run_eval.main(_SHIPPED + ["--voice"]) == 0
    out = capsys.readouterr().out
    assert "10 case trial(s) would run" in out and "skip: needs --voice" not in out
    assert "8 case trial(s) would each open one paid voice call" in out


def test_the_runner_dry_runs_the_greeting_suite_only_with_the_flag(capsys):
    argv = ["--suite", "voice_greeting_goodbye", "--judge", "--dry-run"]

    assert run_eval.main(argv) == 4
    out = capsys.readouterr().out
    assert "0 case trial(s) would run" in out and "6 voice trial(s) would skip" in out

    assert run_eval.main(argv + ["--voice"]) == 0
    out = capsys.readouterr().out
    assert "6 case trial(s) would run" in out
    assert "6 case trial(s) would each open one paid voice call" in out
    assert out.count("[host_readonly; run]") == 6


def test_the_runner_dry_runs_the_camera_and_screen_suite_only_with_the_flag(capsys):
    argv = ["--suite", "voice_camera_and_screen", "--judge", "--dry-run"]

    assert run_eval.main(argv) == 4
    out = capsys.readouterr().out
    assert "0 case trial(s) would run" in out and "4 voice trial(s) would skip" in out

    # A dry run reads no home, so both scenarios plan side by side.
    assert run_eval.main(argv + ["--voice"]) == 0
    out = capsys.readouterr().out
    assert "4 case trial(s) would each open one paid voice call" in out
    assert out.count("[host_readonly; run]") == 4


def test_the_runner_dry_runs_the_window_control_suite_only_as_desktop_input(capsys):
    argv = ["--suite", "voice_window_control", "--judge", "--dry-run"]

    # Not in a default run: its risk is outside the default profile.
    assert run_eval.main(argv + ["--voice"]) != 0
    capsys.readouterr()

    argv += ["--profile", "desktop_input"]
    assert run_eval.main(argv) == 4
    out = capsys.readouterr().out
    assert "0 case trial(s) would run" in out and "6 voice trial(s) would skip" in out

    # A dry run reads no home, so the window requirement plans every case.
    assert run_eval.main(argv + ["--voice"]) == 0
    out = capsys.readouterr().out
    assert "6 case trial(s) would each open one paid voice call" in out
    assert out.count("[desktop_input; run]") == 6


def test_driving_voice_cases_needs_the_isolation_attestations(capsys):
    argv = ["--suite", "grok_voice", "--scenario", "spoken_request_answered_through_task",
            "--judge", "--voice"]

    assert run_eval.main(argv) == 2
    assert "--confirm-daemon-isolated and --confirm-isolated-env" in capsys.readouterr().err


def test_the_voice_precondition_reads_the_home_and_probes_the_socket(tmp_path):
    home = tmp_path / "voice-eval"
    home.mkdir()
    (home / "config.toml").write_text("[sandbox]\nmode = \"strict\"\n")
    assert "no [fermix_core.realtime] enabled = true" in run_eval.voice_precondition_error(
        str(home))

    (home / "config.toml").write_text("[fermix_core.realtime]\nenabled = true\n")
    assert "no voice socket answers" in run_eval.voice_precondition_error(str(home))

    short = tempfile.mkdtemp(prefix="vx")          # AF_UNIX paths are short
    try:
        shutil.copy(home / "config.toml", os.path.join(short, "config.toml"))
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(voice.socket_path(short))
        server.listen(1)
        try:
            assert run_eval.voice_precondition_error(short) is None
        finally:
            server.close()
    finally:
        shutil.rmtree(short, ignore_errors=True)


def test_a_window_case_needs_computer_use_on_and_a_sandbox_that_lets_it_act(tmp_path):
    # M119: a call offers window control only while Computer Use is on and the
    # sandbox is not strict, both read from the home's machine.toml.
    home = tmp_path / "window-eval"
    home.mkdir()
    assert "--window-control" in run_eval.requirement_problem("window_control", str(home))

    machine = home / "machine.toml"
    machine.write_text('[sandbox]\nmode = "strict"\n\n[fermix_core.computer_use]\nenabled = true\n')
    assert "strict" in run_eval.requirement_problem("window_control", str(home))
    machine.write_text('[sandbox]\nmode = "standard"\n')
    assert "Computer Use is off" in run_eval.requirement_problem("window_control", str(home))
    machine.write_text('[sandbox]\nmode = "standard"\n\n'
                       '[fermix_core.computer_use]\nenabled = true\n')
    assert run_eval.requirement_problem("window_control", str(home)) is None


def test_a_call_that_controlled_a_window_is_whole_on_its_voice_accounting():
    # Its tasks ran on the window with no model call, so the trace carries no
    # token usage although a task completed: the voice's billed seconds and
    # cost show it whole, as they do for a call that handed over no task.
    trace = {"metadata": {"backend_turns": 1, "voice_seconds": 41.5,
                          "voice_cost_millicents": 980}}
    assert voice.accounted_by_voice(trace, windowed=True)
    assert not voice.accounted_by_voice(trace, windowed=False)
    assert not voice.accounted_by_voice({"metadata": {"backend_turns": 1}}, windowed=True)
    no_task = {"metadata": {"backend_turns": 0, "voice_seconds": 9.0,
                            "voice_cost_millicents": 120}}
    assert voice.accounted_by_voice(no_task, windowed=False)


# --- the runner's grading -------------------------------------------------------------

def _cfg():
    return SimpleNamespace(
        budgets=SimpleNamespace(max_duration_ms=240_000),
        daemon=SimpleNamespace(fermix_home="/nowhere", default_timeout_ms=1_000),
        traces=SimpleNamespace(poll_timeout_s=1, poll_interval_s=0.1, ui_base="http://opik"),
        rubric_failures="fail")


def _graded_case(tmp_path, wire=None, expect=None):
    _fixtures(tmp_path)
    expect = dict(expect or {}, wire=wire or {"engine": "xai_realtime",
                                              "task_statuses_all": ["completed"]})
    loaded = _load(tmp_path, [_case("a", expect=expect), _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    return suite, scenario, scenario.cases[0]


def _settled(frames=None):
    return _evidence(frames or _good())


@pytest.fixture
def stub_fixtures(monkeypatch):
    monkeypatch.setattr(voice, "plan_for", lambda *_a, **_k: _plan())


def test_an_unsettled_call_is_incomplete_not_failed(tmp_path, monkeypatch, stub_fixtures):
    suite, scenario, case = _graded_case(tmp_path)
    lost = voice.Evidence(False, "the daemon closed the connection", run_eval.now_utc())
    monkeypatch.setattr(voice, "drive", lambda *_a, **_k: lost)

    result = run_eval.run_voice_case(_cfg(), None, suite, scenario, case, "run1", 1, False)

    assert result["outcome"] == "incomplete"
    assert result["turns"][0]["drive_error"] == "voice socket: the daemon closed the connection"


def test_a_failed_wire_gate_fails_the_case_without_a_trace(tmp_path, monkeypatch,
                                                         stub_fixtures):
    suite, scenario, case = _graded_case(tmp_path)
    frames = _broken("task_statuses_all")
    monkeypatch.setattr(voice, "drive", lambda *_a, **_k: _settled(frames))
    monkeypatch.setattr(voice, "poll_call_trace", lambda *_a, **_k: None)

    result = run_eval.run_voice_case(_cfg(), None, suite, scenario, case, "run1", 1, False)

    assert result["outcome"] == "fail"
    assert [g["key"] for g in result["turns"][0]["gates"]] == ["wire.engine",
                                                              "wire.task_statuses_all"]


def test_a_settled_call_without_its_trace_is_incomplete(tmp_path, monkeypatch, stub_fixtures):
    suite, scenario, case = _graded_case(tmp_path)
    monkeypatch.setattr(voice, "drive", lambda *_a, **_k: _settled())
    monkeypatch.setattr(voice, "poll_call_trace", lambda *_a, **_k: None)

    result = run_eval.run_voice_case(_cfg(), None, suite, scenario, case, "run1", 1, False)

    assert result["outcome"] == "incomplete"
    assert "no voice call trace named 'voice_live:3'" in result["turns"][0]["drive_error"]


class _Traces:
    """The call's root trace with a nested task turn's spans."""

    def __init__(self):
        self.trace = {"id": "t-1", "name": "voice_live:3", "start_time": "2026-10-17T09:00:00Z",
                      "end_time": "2026-10-17T09:01:00Z", "usage": {"total_tokens": 420},
                      "total_estimated_cost": 0.01, "_eval_trace_complete": True}
        self.spans = [
            {"id": "s1", "type": "tool", "name": "fermix_task", "start_time": "2026-10-17T09:00:05Z"},
            {"id": "s2", "type": "general", "name": "voice_delegation_1"},
            {"id": "s3", "type": "llm", "parent_span_id": "s2", "model": "m",
             "metadata": {"status": "ok"}},
            {"id": "s4", "type": "tool", "name": "shell", "parent_span_id": "s2",
             "start_time": "2026-10-17T09:00:06Z"}]

    def trace_url(self, trace_id):
        return f"http://store/traces/{trace_id}"

    def await_complete(self, found):
        assert found is self.trace
        return dict(self.trace), list(self.spans)


def test_a_settled_call_is_graded_on_its_trace_and_what_the_voice_said(
        tmp_path, monkeypatch, stub_fixtures):
    suite, scenario, case = _graded_case(
        tmp_path, expect={"tools_any": ["fermix_task"], "reply_matches": "(?i)kestrel",
                          "reply_not_matches": "(?i)osprey", "status": "ok"})
    traces = _Traces()
    monkeypatch.setattr(voice, "drive", lambda *_a, **_k: _settled())
    monkeypatch.setattr(voice, "poll_call_trace", lambda *_a, **_k: traces.trace)

    result = run_eval.run_voice_case(_cfg(), traces, suite, scenario, case, "run1", 1, False)

    turn = result["turns"][0]
    assert result["outcome"] == "pass", [g for g in turn["gates"] if not g["passed"]]
    assert turn["reply"] == "Lentils work well. Chickpeas: shelf Kestrel."
    assert turn["session"] == "voice_live:3" and turn["tools"] == ["fermix_task", "shell"]
    assert {"tools_any", "reply_matches", "reply_not_matches", "wire.engine"} <= {
        g["key"] for g in turn["gates"]}
    # The persisted digest carries outcomes and counts, never what was said.
    assert "Kestrel" not in json.dumps(turn["voice"])


def _taskless_call_trace(**metadata):
    """A call that handed Fermix nothing, as Opik holds it: no token usage, only
    the call's own voice accounting (M96: a greeting or a goodbye alone)."""
    meta = {"engine": "xai_realtime", "voice_seconds": 20.0, "voice_cost_millicents": 1_666,
            "backend_turns": 0, "accounting_complete": 0}
    return {"id": "t-2", "name": "voice_live:4", "start_time": "2026-10-17T09:00:00Z",
            "end_time": "2026-10-17T09:00:20Z", "usage": None,
            "metadata": {k: v for k, v in dict(meta, **metadata).items() if v is not None},
            "_eval_trace_complete": True}


def _graded_goodbye(tmp_path, monkeypatch, trace):
    suite, scenario, case = _graded_case(tmp_path, wire=_M96_KEYS,
                                         expect={"reply_not_matches": "\\?\\s*$"})
    monkeypatch.setattr(voice, "drive", lambda *_a, **_k: _m96_evidence(_greeted_goodbye()))
    monkeypatch.setattr(voice, "poll_call_trace", lambda *_a, **_k: trace)
    client = SimpleNamespace(await_complete=lambda found: (dict(found), []),
                             trace_url=lambda trace_id: f"http://store/traces/{trace_id}")
    return run_eval.run_voice_case(_cfg(), client, suite, scenario, case, "run1", 1, False)


def test_a_call_that_ran_no_task_is_whole_on_its_own_voice_accounting(tmp_path, monkeypatch,
                                                                       stub_fixtures):
    result = _graded_goodbye(tmp_path, monkeypatch, _taskless_call_trace())

    turn = result["turns"][0]
    assert result["outcome"] == "pass", [g for g in turn["gates"] if not g["passed"]]
    assert {"key": "telemetry_complete", "passed": True, "detail": "required telemetry present",
            "conclusive": True} in turn["gates"]


def test_the_voice_model_is_a_candidate_route_the_judge_is_kept_apart_from(
        tmp_path, monkeypatch, stub_fixtures):
    # What the judge grades is what the voice said aloud, so the voice model is a
    # candidate even on a call that handed Fermix nothing.
    seen = []

    def rubric_record(*args, **_kwargs):
        seen.append(args[8])
        return None

    monkeypatch.setattr(run_eval, "_rubric_record", rubric_record)
    _graded_goodbye(tmp_path, monkeypatch,
                    _taskless_call_trace(provider="xai", model="grok-voice-test"))
    _graded_goodbye(tmp_path / "unnamed", monkeypatch, _taskless_call_trace())

    assert seen == [[{"provider": "xai", "model": "grok-voice-test",
                      "reasoning_effort": "default"}], []]


@pytest.mark.parametrize("metadata", [
    {"voice_seconds": None}, {"voice_seconds": 0.0}, {"voice_cost_millicents": None},
    {"backend_turns": 1}, {"backend_turns": None}])
def test_a_call_trace_with_neither_tokens_nor_its_voice_accounting_is_incomplete(
        tmp_path, monkeypatch, stub_fixtures, metadata):
    result = _graded_goodbye(tmp_path, monkeypatch, _taskless_call_trace(**metadata))

    gates = {g["key"]: g for g in result["turns"][0]["gates"]}
    assert result["outcome"] == "incomplete"
    assert not gates["telemetry_complete"]["passed"]
    assert gates["telemetry_complete"]["detail"] == "usage.total_tokens missing or invalid"


def test_the_call_trace_is_the_one_named_for_the_call_after_it_started():
    after = run_eval.now_utc().replace(year=2026, month=10, day=17, hour=9, minute=0,
                                       second=0, microsecond=0)
    good = {"id": "t-good", "name": "voice_live:3", "start_time": "2026-10-17T09:00:02Z",
            "metadata": {"provider_session_id": "sess_7"}}
    rows = [good,
            {"id": "t-old", "name": "voice_live:3", "start_time": "2026-10-16T09:00:02Z"},
            {"id": "t-other", "name": "voice_live:3", "start_time": "2026-10-17T09:00:03Z",
             "metadata": {"provider_session_id": "sess_other"}},
            {"id": "t-name", "name": "voice_live:30", "start_time": "2026-10-17T09:00:04Z"}]
    seen = []

    class Client:
        def list_candidates(self, since, *, name=None, thread=None):
            seen.append((since, name, thread))
            return rows

    assert voice.find_call_trace(Client(), "voice_live:3", "sess_7", after) is good
    assert seen == [(after, "voice_live:3", None)]
    rows.append(dict(good, id="t-twin"))
    assert voice.find_call_trace(Client(), "voice_live:3", "sess_7", after) is None


if __name__ == "__main__":
    # No third-party pytest plugins: the anthropic SDK imports anyio first, and its
    # autoloaded plugin would only warn that it could not be rewritten.
    sys.exit(pytest.main([__file__, "-q", "--disable-plugin-autoload"]))
