# Fermix eval — cadence targets. See SKILL.md + bench/RUNBOOK.md.
# Tier 2 (regression) every change · Tier 1 (capability/rank) on model-catalog
# changes + monthly · Tier 0 + public benchmarks per release.
UV := uv run
# Aimed-click harness (M28 C1): real OS clicks on the LIVE display, so BOTH
# attestations are required. See README §5c.
AIM_DISPLAY_ATTEST := $(if $(filter 1 true yes,$(CONFIRM_AIM_LIVE_DISPLAY)),--confirm-live-display,)
AIM_HANDS_ATTEST := $(if $(filter 1 true yes,$(CONFIRM_AIM_HANDS_OFF)),--confirm-hands-off,)
AIM_ATTEST := $(AIM_DISPLAY_ATTEST) $(AIM_HANDS_ATTEST)

.PHONY: audit-plan audit-inventory audit-replay help tests opik-live arize-phoenix-live check dry regression behavioral-isolated capability capability-auto capability-judged capability-readonly capability-private capability-screen capability-screen-dry capability-planner-screen capability-planner-screen-dry estimate rank baseline uplift arms gaia lmeval aim aim-calibrate

help:
	@echo "targets: audit-plan audit-inventory audit-replay tests opik-live arize-phoenix-live check dry regression behavioral-isolated capability capability-auto capability-judged capability-readonly capability-private capability-screen capability-screen-dry capability-planner-screen capability-planner-screen-dry estimate rank baseline uplift arms gaia lmeval aim aim-calibrate"

tests:        ## developer tests for harness code; does not run behavioral/capability E2E
	@for t in scoring pricing aggregate leaderboard leaderboard_html run_record halden_ops untrusted_content private_suites release_gate experiments developer_set uplift baseline lmeval gaia capability_runner checker grade suites companion app_drive phone_drive judge eval_safety seed_home home_reset opik_client trace_store arize_phoenix arize_phoenix_experiments tier tier_exit_code eval_box eval_nightly aim fixture_server phone_sim grok_sim sip_sim browser_host_fixture arms voice cue_drive judgment screen_eval planner_screen desktop cu_baseline audit audit_episode audit_runtime audit_world audit_proxy audit_isolation; do \
	  echo "== $$t =="; $(UV) bin/test_$$t.py || exit 1; done

opik-live:    ## WRITES to the live Opik config.yaml names, then removes it; only when asked, never in tests
	$(UV) bin/live_opik_writeback.py

arize-phoenix-live:  ## WRITES to the live Arize Phoenix config.yaml names, under probe names of its own, then removes it; only when asked, never in tests
	EVAL_TRACE_BACKEND=arize_phoenix $(UV) bin/live_arize_phoenix_writeback.py

audit-inventory: ## refresh schema snapshot from no-start callbacks (compiles the test env first)
	python3 bin/audit_inventory.py --refresh

audit-plan:   ## offline audit inventory and episode plan; no model calls
	python3 bin/run_audit.py --dry-run

audit-replay: ## isolated browser audit; requires an explicitly initialized campaign directory
	python3 bin/audit_episode.py --replay --campaign-dir "$(AUDIT_CAMPAIGN_DIR)"

check:        ## preconditions (Opik + daemon)
	$(UV) bin/run_capability.py --check

dry:          ## validate behavioral suites, no spend
	$(UV) bin/run_eval.py --tag host-safe-core --judge --dry-run

regression:   ## Tier 2 behavioral regression against the development daemon
	bin/tier.sh regression

behavioral-isolated:  ## isolated-mutation behavioral suites vs the disposable eval daemon
	bin/tier.sh behavioral-isolated

# Exit codes: 0 valid+green · 2 refused selection · 3 preconditions ·
# 4 measurement invalid or no route · 5 valid and recorded, release gate RED. `make`
# reports every recipe failure as 2, so a caller that classifies on the code cannot go
# through make: bin/tier.sh execs the runner and is what CI and scripts/vultr-box.sh
# invoke. These targets are thin aliases for it — the tier commands live there, in one
# place.
capability:   ## Tier 1 capability score of the current daemon model, ALL public suites (k=5)
	bin/tier.sh capability

capability-auto:  ## one command: seed+start a disposable daemon, run the full sweep, tear down
	bin/capability-daemon.sh run

# --threshold 0.5 is the bar response_quality.yaml documents for this axis: a
# fractional taste score binarized at 1.0 makes pass^k meaningless, not strict.
capability-judged:  ## isolated-judge response-quality axis against the development daemon
	bin/tier.sh capability-judged

capability-readonly:  ## capability score of the READ-ONLY suites vs the dev daemon (no disposable home)
	bin/tier.sh capability-readonly

capability-private:  ## the private holdout (config private_suites.dir), judged, vs an isolated daemon
	bin/tier.sh capability-private

# The Cues screen's decision models (bin/run_screen_eval.py): every decision model whose
# key is in this shell's environment (OPENAI_API_KEY, OPENROUTER_API_KEY, VENICE_API_KEY;
# none from the keychain) scores the labelled set in two question forms. risk:
# host_readonly (invented items, a temporary home, no daemon), so it needs no isolation
# attestation, but it is not part of capability-auto: it drives no daemon turn, scores a
# threshold table rather than pass/fail, and spends keys the sweep does not. COST: two
# short decision requests per labelled pair on each provider with a key (166 for the
# shipped set); capability-screen-dry prints the plan and spends nothing. Through make
# every failure exits 2; run the script itself for its own codes (3 = every provider
# skipped). SCREEN_FLAGS=--provider openai asks one provider only.
capability-screen:      ## the Cues screen eval on each decision model with a key in the env (COST: see above)
	$(UV) bin/run_screen_eval.py $(SCREEN_FLAGS)

capability-screen-dry:  ## validate the screen set, render every request through the engine, plan; no spend
	$(UV) bin/run_screen_eval.py --dry-run

# The planner screen (bin/run_planner_screen.py, M119 step 6): every entry of the planner
# model list whose provider key is in this shell's environment (ANTHROPIC_API_KEY,
# OPENAI_API_KEY, OPENROUTER_API_KEY, AI_GATEWAY_API_KEY, MISTRAL_API_KEY; none from the
# keychain) against the frozen case manifest, through the product's own planner call, with
# the matcher as the control arm. risk: host_readonly (invented windows, a temporary home,
# no daemon); not part of capability-auto. COST: one request per command, repeat and entry
# (51 x 20 per entry with a key: a command the product withholds from the planner, or
# refuses before any request, asks none); the run
# is refused when its worst case is over the runner's predeclared ceiling, and the dry run
# prints both. Through make every failure
# exits 2; run the script itself for its own codes. PLANNER_FLAGS=--entry mistral_5_flash
# asks one entry only.
capability-planner-screen:      ## the planner screen on each planner model with a key in the env (COST: see above)
	$(UV) bin/run_planner_screen.py $(PLANNER_FLAGS)

capability-planner-screen-dry:  ## self-check the scorer, validate the manifest, render every request, plan; no spend
	$(UV) bin/run_planner_screen.py --dry-run

estimate:     ## print the capability turn-count/cost plan (no spend)
	$(UV) bin/run_capability.py --trials 5 --estimate

rank:         ## re-render the cross-model leaderboard (markdown + reports/capability/leaderboard.html)
	$(UV) bin/run_capability.py --rank-only

# The claim this arm supports: the FULL Fermix system vs a raw single-call model on the
# same closed-form tasks. It does NOT isolate the contribution of tools — the arms also
# differ in scaffold, memory and execution policy. cap_web_research is selected because
# its tasks are closed-form (`score:`) and single-session; cap_data_extraction's two
# tasks are checker-only, so the selector found nothing scorable and the target refused.
baseline:     ## raw-model arm (needs EVAL_BASELINE_API_KEY + EVAL_BASELINE_MODEL)
	$(UV) bin/run_baseline.py --suite cap_web_research --trials 5

uplift:       ## paired uplift (set FERMIX_RESULTS=... BASELINE_RESULTS=...)
	$(UV) bin/run_uplift.py --fermix "$(FERMIX_RESULTS)" --baseline "$(BASELINE_RESULTS)"

# One capability selection against several CONFIGURATIONS of the daemon: each arm
# gets its own disposable home and Opik project, runs on its own, and is compared
# with the first arm (the control). ARMS=<file> selects the arms file; add
# ARMS_FLAGS=--dry-run to plan every arm and spend nothing.
arms:         ## configuration arms (set ARMS=arms/<name>.yaml)
	$(UV) bin/run_arms.py --arms "$(or $(ARMS),arms/model_choice.example.yaml)" $(ARMS_FLAGS)

gaia:         ## GAIA (set GAIA_DATA=path to the gated JSONL; LIMIT optional)
	$(UV) bin/run_gaia.py --data "$(GAIA_DATA)" --limit "$(or $(LIMIT),30)"

lmeval:       ## Tier 0 lm-eval command (dry-run; set EVAL_BASELINE_MODEL)
	$(UV) bin/run_lmeval.py --dry-run

aim:          ## aimed-click accuracy on the LIVE display (set CONFIRM_AIM_LIVE_DISPLAY=1 CONFIRM_AIM_HANDS_OFF=1)
	$(UV) bin/run_aim.py $(AIM_ATTEST)

aim-calibrate:  ## the aim run-start assertions only (one click); same two attestations
	$(UV) bin/run_aim.py --calibrate-only $(AIM_ATTEST)
