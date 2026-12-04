# SPDX-License-Identifier: Apache-2.0
.PHONY: help test lint format all run bench clean

help:  ## Show this help message.
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

test:  ## Run the test suite.
	cd .. && pytest xavier_lite/tests/ -v -W ignore

lint:  ## Run ruff linter.
	cd .. && ruff check xavier_lite/

format:  ## Run ruff formatter (in-place).
	cd .. && ruff format xavier_lite/

check: lint  ## Alias for `make lint`.

all: lint test  ## Run linter + tests.

run:  ## Run the server in the foreground (dev mode).
	cd .. && python -m xavier_lite.server.run

bench:  ## Run the forward-pass benchmark (tiny, 1 layer).
	cd .. && python -m xavier_lite.scripts.bench_forward --tiny --slots 1,2,4

bench-real:  ## Run the realistic forward-pass benchmark (~30s on host CPU).
	cd .. && python -m xavier_lite.scripts.bench_forward \
		--num-layers 4 --hidden-size 1024 --num-heads 8 --num-kv-heads 2 \
		--head-dim 128 --intermediate-size 4096 --vocab-size 32000 \
		--slots 1,2,4 --warmup 1 --runs 3 --tokens-per-slot 8

profile-memory:  ## Run the memory profiler for capacity planning.
	cd .. && python -m xavier_lite.scripts.bench_memory

clean:  ## Remove Python cache files.
	find . -type d -name __pycache__ -exec rm -rf {} +
	find . -type d -name .pytest_cache -exec rm -rf {} +
	find . -type d -name .ruff_cache -exec rm -rf {} +
	find . -type d -name .coverage -exec rm -rf {} +
	find . -name '*.pyc' -delete
