# validate.mk - the replay targets (included by xavier_os/Makefile). Owner: BaseValidation, ReplayTests.
# Everything here runs from the workstation against the board ($(BOARD): XOS_BOARD_HOST of ~/.config/xavier-os/config, or BOARD=...) through validate/run_on_board.sh, which copies the suite
# to a temp dir on the board, runs it with sudo, fetches the JSON/TXT into docs/research/benchmarks/validation/ and removes the temp dir.
# Variables (all optional):
#   BOARD=HOST          ssh host of the board        VPROFILE=auto     boot entry (auto|primary|rescue|mainline-l1..l4)
#   VONLY=GROUP|ID,..   run only these ids/groups    DEEP=1            also the opt-in tests (desktop lock/logout, 16 GiB CUDA stress)
#   MODESETS=1          also the 4K/720p mode-switch tests (allocate CMA; each step is guarded by display.cma_min_mib)
#   REBOOTS=N           after the tests: N guarded warm reboots (ADR 0013; serial-reader host XOS_SERIAL_SSH REQUIRED; needs the maintainer's GO)
#   LAN_URL=http://..   large file on the LAN for the throughput test (default: the runner serves one from this workstation)
#   DRY_RUN=1           print what would run, touch nothing
# Docs: docs/status/REPLAY.md (feature -> test ids -> command, runtime, manual items).

RUN_ON_BOARD := $(HERE)/validate/run_on_board.sh
VPROFILE     ?= auto
VAL_ARGS      = $(if $(BOARD),--host $(BOARD)) --profile $(VPROFILE) $(if $(VONLY),--only $(VONLY)) $(if $(DRY_RUN:0=),--dry-run)
FUNC_ARGS     = $(VAL_ARGS) --tier functional $(if $(DEEP:0=),--deep) $(if $(MODESETS:0=),--with-modesets) $(if $(REBOOTS:0=),--with-reboots $(REBOOTS)) $(if $(LAN_URL),--lan-url $(LAN_URL))

.PHONY: validate validate-functional validate-cuda validate-all validate-test validate-capture-baseline

validate: ## tier 1 on the board: 139 read-only state checks (~1-2 min). VONLY=GROUP|ID, VPROFILE=, DRY_RUN=1
	@$(RUN_ON_BOARD) $(VAL_ARGS)

validate-functional: ## tier 2 on the board: functional end-to-end tests (~45-70 min). VONLY=, DEEP=1, MODESETS=1, REBOOTS=N, DRY_RUN=1
	@$(RUN_ON_BOARD) $(FUNC_ARGS)

validate-cuda: ## CUDA replay: CUF-01 (device, vecadd, SGEMM) + CUF-02 (cuda-extended CUDX-01..24 without the stress); DEEP=1 adds CUF-03 (16 GiB stress)
	@$(RUN_ON_BOARD) $(filter-out --only $(VONLY),$(FUNC_ARGS)) --only CUF

validate-all: ## everything automatable: tier 1 then tier 2 (both run, the exit code is the worst of the two)
	@rc=0; $(RUN_ON_BOARD) $(VAL_ARGS) || rc=$$?; $(RUN_ON_BOARD) $(FUNC_ARGS) || { r=$$?; [ $$r -le $$rc ] || rc=$$r; }; exit $$rc

validate-test: ## off-board self-test of both tiers on fixture trees (no board; ~5 min; shellcheck when installed)
	@$(HERE)/validate/tests/run_tests.sh

validate-capture-baseline: ## read-only: record THIS board's identity/ids/hashes into ~/.config/xavier-os/baselines/<profile>.env (outside the repo); VPROFILE=, BOARD=
	@$(HERE)/validate/capture_baseline.sh $(if $(BOARD),--host $(BOARD)) --profile $(VPROFILE)
