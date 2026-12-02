# =============================================================================
# Single entry point for every task (README.md, docs/07). Tools run inside
# containers; the host only needs Docker, GNU make, bash, git (and jq/curl for
# the interview demo scripts).
#
# The compose project name comes from the local .env.
# =============================================================================
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help
MAKEFLAGS += --no-print-directory
# Git Bash on Windows rewrites container paths such as `-w /work/...` into
# host paths (C:/Program Files/Git/work/...); disable that conversion.
export MSYS_NO_PATHCONV := 1
export MSYS2_ARG_CONV_EXCL := *

ENV_FILE := $(if $(wildcard .env),.env,.env.example)
env_value = $(shell sed -n 's/^$(1)=//p' $(ENV_FILE) | tail -n1 | tr -d '"\r')

PROJECT   ?= $(or $(call env_value,COMPOSE_PROJECT_NAME),$(notdir $(CURDIR)))
EDGE_PORT ?= $(or $(call env_value,EDGE_PORT),8080)
# ENV=prod drops the development overlay (mailpit UI port, Vite dev server);
# COMPOSE_CI=1 adds the CI caches. MONITOR=1 adds the local monitoring overlay.
COMPOSE_FILES := -f compose.yaml $(if $(filter prod,$(ENV)),,-f compose.dev.yaml) $(if $(COMPOSE_CI),-f compose.ci.yaml) $(if $(filter 1,$(MONITOR)),-f compose.monitoring.yaml)
COMPOSE   := docker compose -p $(PROJECT) $(COMPOSE_FILES)
TOOLS     := $(COMPOSE) --profile tools
TESTS     := $(COMPOSE) --profile test
SCRIPTS   := infra/scripts

# Base the breaking-change check on the remote main when it exists.
BREAKING_BASE ?= $(shell git rev-parse --verify -q origin/main >/dev/null && echo origin/main || echo main)

# Dev/test credentials for the host-side proof scripts (D-04, D-05).
DEMO_ENV = DEV_ADMIN_EMAIL="$(call env_value,DEV_ADMIN_EMAIL)" DEV_ADMIN_PASSWORD="$(call env_value,DEV_ADMIN_PASSWORD)"   SEED_CUSTOMER_COUNT="$(call env_value,SEED_CUSTOMER_COUNT)" SEED_CUSTOMER_PASSWORD="$(call env_value,SEED_CUSTOMER_PASSWORD)"

define need_docker
	@command -v docker >/dev/null 2>&1 || { echo "✗ docker is not installed or not on PATH (see README → Prerequisites)." >&2; exit 1; }
endef

.PHONY: help
help: ## List every target
	@awk 'BEGIN {FS = ":.*## "; printf "Usage: make <target> [VAR=value]\n\n"} \
	  /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# -------------------------------------------------------------- monitoring --
.PHONY: monitor-up demo-r6
monitor-up: ## Start Prometheus and Grafana with the application (requirement 6)
	@$(MAKE) MONITOR=1 up
	@echo "Grafana: http://localhost:3000/d/ecommerce-r6 | Alerts: http://localhost:9090/alerts"

demo-r6: ## Prove monitoring under load, trace one order, then stop inventory briefly
	@curl -fsS --max-time 5 http://localhost:9090/-/ready >/dev/null || { echo 'Start monitoring with make monitor-up'; exit 1; }
	@$(MAKE) MONITOR=1 scale-load
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" \
	  COMPOSE="$(COMPOSE) $(if $(filter 1,$(MONITOR)),,-f compose.monitoring.yaml)" bash tests/security/scripts/demo-r6.sh

# ----------------------------------------------------------------- stack --
.PHONY: up down ps logs restart shell-api bootstrap mail-setup
up: ## Build and start the stack, wait until every service is healthy
	$(need_docker)
	$(COMPOSE) up -d --build --wait --wait-timeout 180
	@echo "✓ http://localhost:$(EDGE_PORT)  (API docs: /docs)"

down: ## Stop the stack (volumes are kept)
	$(need_docker)
	$(COMPOSE) down --remove-orphans

ps: ## Show service status and health
	$(need_docker)
	$(COMPOSE) ps

logs: ## Follow logs: make logs [S=api]
	$(need_docker)
	$(COMPOSE) logs -f --tail=200 $(S)

restart: ## Restart one service: make restart S=inventory
	$(need_docker)
	@test -n "$(S)" || { echo "usage: make restart S=<service>" >&2; exit 1; }
	$(COMPOSE) restart $(S)

shell-api: ## Open a shell in the api container
	$(need_docker)
	$(COMPOSE) exec api sh

bootstrap: ## First run: create .env, APP_KEY, JWT keys, migrate and seed
	$(need_docker)
	@PROJECT="$(PROJECT)" bash $(SCRIPTS)/bootstrap.sh

# ------------------------------------------------------------- contracts --
.PHONY: lint-contracts gen
lint-contracts: ## buf lint + buf breaking (vs main) + Redocly lint (zero warnings)
	$(need_docker)
	@rm -rf .cache/breaking-base && mkdir -p .cache/breaking-base
	@if git rev-parse --verify -q "$(BREAKING_BASE):contracts/proto" >/dev/null; then \
	  git archive "$(BREAKING_BASE)" contracts/proto | tar -x -C .cache/breaking-base; fi
	$(TOOLS) run --rm --no-deps -w /work/contracts/proto buf buf lint
	$(TOOLS) run --rm --no-deps -w /work/contracts/proto buf buf format -d --exit-code
	@if [ -d .cache/breaking-base/contracts/proto ]; then \
	  $(TOOLS) run --rm --no-deps -w /work/contracts/proto buf \
	    buf breaking --against /work/.cache/breaking-base/contracts/proto; \
	else echo "• buf breaking skipped: $(BREAKING_BASE) has no contracts/proto yet"; fi
	$(TOOLS) run --rm --no-deps redocly lint contracts/openapi/openapi.yaml --config contracts/openapi/redocly.yaml

gen: ## Generate PHP gRPC stubs (from proto) and TS types (from OpenAPI)
	$(need_docker)
	$(TOOLS) run --rm --no-deps -w /work/contracts/proto buf buf generate
	@if [ -f frontend/package.json ]; then \
	  $(TESTS) run --rm --no-deps web-test sh -c "pnpm install --frozen-lockfile && pnpm run gen:api"; \
	else echo "• TS types skipped: frontend/ is created by P0-WEB-01"; fi

mail-setup: ## Real mail through Gmail or another SMTP service (asks for the credentials); RESET=1 = back to Mailpit
	@RESET="$(RESET)" bash $(SCRIPTS)/mail-setup.sh

# ---------------------------------------------------------------- verify --
.PHONY: verify verify-api verify-inventory verify-web verify-e2e test-api test-inventory
verify: lint-contracts verify-api verify-inventory verify-web verify-e2e ## Merge gate: everything below + E2E

verify-api: ## Laravel: Pint --test + Larastan max + Pest (real Postgres)
	$(need_docker)
	$(TESTS) run --rm --build api-test sh -c "composer lint:check && composer analyse && composer test"

test-api: ## Run part of the Laravel suite: make test-api F=Orders
	$(need_docker)
	$(TESTS) run --rm --build api-test composer test -- $(if $(F),--filter=$(F))

verify-inventory: ## Spring: Spotless + ErrorProne + tests (Testcontainers) + JaCoCo
	$(need_docker)
	$(TESTS) run --rm inventory-test ./gradlew --no-daemon check

test-inventory: ## Run one inventory test class: make test-inventory T=ReservationConcurrencyIT
	$(need_docker)
	@test -n "$(T)" || { echo "usage: make test-inventory T=<TestClass>" >&2; exit 1; }
	$(TESTS) run --rm inventory-test ./gradlew --no-daemon test --tests '*$(T)'

verify-web: ## React: ESLint + tsc + Vitest + build
	$(need_docker)
	$(TESTS) run --rm --no-deps web-test sh -c "pnpm install --frozen-lockfile && pnpm run verify"

verify-e2e: ## Playwright E2E against the running stack (run `make up` first)
	$(need_docker)
	$(TESTS) run --rm e2e

# ---------------------------------------------------------------- proofs --
.PHONY: race-test perf-seed perf-test perf-compare replica-check postman demo-r1 demo-r2 demo-r4 demo-r5 scale scale-load scale-problems
race-test: ## PROOF-R2-1: N concurrent orders on the last unit: make race-test [N=50]
	$(need_docker)
	$(TOOLS) run --rm -e N=$(or $(N),50) k6 run --quiet /work/tests/load/race.js
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" bash tests/security/scripts/race-verify.sh

perf-seed: ## R3-1: bulk fake history: make perf-seed [ORDERS=200000 PRODUCTS=2000]
	$(need_docker)
	$(COMPOSE) exec api php artisan app:perf-seed --orders=$(or $(ORDERS),200000) --products=$(or $(PRODUCTS),2000)

perf-test: ## R3-7: p50/p95/p99 per endpoint + CPU: make perf-test OUT=baseline|after [DURATION=60s SCALE=1 CUSTOMERS=60]
	$(need_docker)
	@PROJECT="$(PROJECT)" COMPOSE="$(COMPOSE)" OUT="$(or $(OUT),perf)" DURATION="$(DURATION)" SCALE="$(SCALE)" CUSTOMERS="$(CUSTOMERS)" \
	  bash $(SCRIPTS)/perf-test.sh

perf-compare: ## R3 live demo: R3 off then on at the perf-test load, one table: make perf-compare [DURATION=40s]
	$(need_docker)
	@PROJECT="$(PROJECT)" COMPOSE="$(COMPOSE)" HOST_URL="http://localhost:$(EDGE_PORT)" DURATION="$(DURATION)" bash $(SCRIPTS)/perf-compare.sh

replica-check: ## R3-4: replica streams, read-your-writes on the stack, replication lag
	$(need_docker)
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" bash $(SCRIPTS)/replica-check.sh

postman: ## Run every REST request of tests/postman with newman against the running stack
	$(need_docker)
	docker run --rm --network container:$(PROJECT)-edge-1 -v "$(CURDIR):/work" -w /work \
	  node:24.22.2-alpine3.24 npx -y newman@6.2.1 run tests/postman/ecommerce-api.postman_collection.json \
	  --env-var baseUrl=http://localhost/api/v1

demo-r1: ## Interview demo, requirement 1 (IDOR, 403, rate limit, JWT, headers)
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" bash tests/security/scripts/demo-r1.sh

demo-r2: ## Interview demo, requirement 2 (race, inventory down/slow)
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" bash tests/security/scripts/demo-r2.sh

demo-r4: ## Interview demo, requirement 4 (worker stop/start, retry + DLQ, live updates, channel permissions)
	$(need_docker)
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" \
	  RABBITMQ_USER="$(call env_value,RABBITMQ_USER)" RABBITMQ_PASSWORD="$(call env_value,RABBITMQ_PASSWORD)" \
	  RABBITMQ_UI_PORT="$(call env_value,RABBITMQ_UI_PORT)" REVERB_APP_KEY="$(call env_value,REVERB_APP_KEY)" \
	  bash tests/security/scripts/demo-r4.sh

demo-r5: ## Scaling groundwork (provisional): 3 api replicas, one stopped under load, 2 mail workers
	$(need_docker)
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" COMPOSE="$(COMPOSE)" \
	  bash tests/security/scripts/demo-r5.sh

scale-problems: ## PROOF-R5-3: each hidden multi-replica problem shown before and after its fix (~4 min)
	$(need_docker)
	@$(DEMO_ENV) EDGE_URL="http://localhost:$(EDGE_PORT)" PROJECT="$(PROJECT)" COMPOSE="$(COMPOSE)" \
	  REVERB_APP_KEY="$(call env_value,REVERB_APP_KEY)" bash tests/security/scripts/scale-problems.sh

scale-load: ## PROOF-R5: 500 requests over the api replicas, who answered each: make scale-load [STOP=2] [REQUESTS=500]
	$(need_docker)
	@PROJECT="$(PROJECT)" COMPOSE="$(COMPOSE)" REQUESTS="$(REQUESTS)" STOP="$(STOP)" bash $(SCRIPTS)/scale-load.sh

scale: ## Change replicas live: make scale API=3 MAIL_WORKERS=3 (defaults: API_REPLICAS / MAIL_WORKERS in .env)
	$(need_docker)
	$(COMPOSE) up -d --no-recreate --wait --scale api=$(or $(API),$(call env_value,API_REPLICAS),3) --scale worker-mail=$(or $(MAIL_WORKERS),$(call env_value,MAIL_WORKERS),3)

# ----------------------------------------------------------------- chaos --
# Toxiproxy sits between api/scheduler and inventory (docs/01 section 1).
.PHONY: chaos-down chaos-latency chaos-reset chaos-status
chaos-down: ## Cut the api → inventory link (gRPC UNAVAILABLE)
	$(need_docker)
	@PROJECT="$(PROJECT)" bash $(SCRIPTS)/chaos.sh down

chaos-latency: ## Add downstream latency: make chaos-latency MS=3000
	$(need_docker)
	@test -n "$(MS)" || { echo "usage: make chaos-latency MS=<milliseconds>" >&2; exit 1; }
	@PROJECT="$(PROJECT)" bash $(SCRIPTS)/chaos.sh latency "$(MS)"

chaos-reset: ## Remove every toxic and re-enable the link
	$(need_docker)
	@PROJECT="$(PROJECT)" bash $(SCRIPTS)/chaos.sh reset

chaos-status: ## Show the inventory proxy and its toxics
	$(need_docker)
	@PROJECT="$(PROJECT)" bash $(SCRIPTS)/chaos.sh status

# ---------------------------------------------------------------- format --
.PHONY: fmt-file
fmt-file: ## Format one file (editor format-on-save): make fmt-file FILE=<abs path>
	@PROJECT="$(PROJECT)" bash $(SCRIPTS)/fmt-file.sh "$(FILE)"
