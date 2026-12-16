SHELL = /usr/bin/env bash -o pipefail
.SHELLFLAGS = -euc

PROJECT_DIR := $(shell dirname $(realpath $(firstword $(MAKEFILE_LIST))))
MODULE_NAME := $(shell go list -m)

BIN_DIR := $(PROJECT_DIR)/bin

GO_SOURCE_FILES := $(shell find cmd pkg internal workflows \( -name '*.go' ! -name '*_test.go' \) 2>/dev/null)

# web/ (Vite + React + TypeScript) frontend, embedded into cmd/web via
# go:embed (cmd/web/assets.go). WEB_DIR is the npm project root; vite.config.ts
# writes `npm run build`'s output directly into CMD_WEB_DIST (go:embed can only
# reach the embedding file's own directory subtree, so the build output has to
# land inside cmd/web/, not WEB_DIR itself — see cmd/web/assets.go).
WEB_DIR := web
CMD_WEB_DIST := cmd/web/dist
CMD_WEB_DIST_STAMP := $(CMD_WEB_DIST)/.build-stamp
WEB_SRC_FILES := $(shell find $(WEB_DIR)/src $(WEB_DIR)/public -type f 2>/dev/null) \
	$(WEB_DIR)/package.json $(WEB_DIR)/index.html $(WEB_DIR)/vite.config.ts \
	$(WEB_DIR)/tsconfig.json $(WEB_DIR)/tsconfig.app.json $(WEB_DIR)/tsconfig.node.json \
	$(WEB_DIR)/eslint.config.js

##@ General

.PHONY: help
help: ## Display this help.
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

##@ Development

.PHONY: fmt
fmt: ## Run go fmt against code.
	go fmt ./...

.PHONY: vet
vet: ## Run go vet against code.
	go vet ./...

.PHONY: lint
# golangci-lint (like go vet/go build — see cmd/web/assets.go) compiles fine
# against the committed dist/.gitkeep placeholder, so it has no dependency on
# a real frontend build; only frontend-lint (eslint + tsc, which lint web/'s
# sources directly) needs the frontend's node_modules installed.
lint: frontend-lint ## Run golangci-lint (Go) and eslint + tsc --noEmit (frontend).
	golangci-lint run ./...

.PHONY: lint-fix
lint-fix: ## Run golangci-lint and perform fixes.
	golangci-lint run --fix ./...

.PHONY: test
# go vet/go test compile cmd/web fine against the committed dist/.gitkeep
# placeholder (see cmd/web/assets.go), so fmt/vet have no dependency on a real
# frontend build; frontend-test (vitest, which needs node_modules but not a
# built dist/) still makes this target exercise the frontend too.
test: fmt vet frontend-test ## Run unit tests with race detector (Go + frontend vitest).
	go test -race -count=1 ./...

.PHONY: test-integration
test-integration: fmt vet temporal-up mhvtl-up zpool-up ## Run integration tests against mhvtl + ephemeral ZFS pool + local Temporal dev stack (brings all up, tears all down after).
	@{ \
	  gocache=$$(mktemp -d); \
	  cleanup() { rc=$$?; sudo rm -rf "$$gocache"; $(MAKE) zpool-down; $(MAKE) mhvtl-down; $(MAKE) temporal-down; exit $$rc; }; \
	  trap cleanup EXIT; \
	  : "-p 1 serializes package test binaries: they share one physical mhvtl"; \
	  : "library (2 drives, 47 tapes), so running them concurrently races on"; \
	  : "the drive and contaminates shared tapes. Do not remove without"; \
	  : "giving each package its own drive/tape."; \
	  sudo env \
	    MHVTL_CHANGER_DEV=/dev/sch0 \
	    TAPE_POOL_MOUNT=/mnt/tape-test-pool/archive TAPE_POOL_DATASET=tape_test/archive \
	    TAPE_TEST_SNAPSHOT=test-snap TAPE_TEST_MIN_BYTES=7969177 \
	    TEMPORAL_ADDRESS=localhost:7233 TEMPORAL_NAMESPACE=default \
	    PATH="$$PATH" GOCACHE="$$gocache" GOMODCACHE="$$(go env GOMODCACHE)" \
	    go test -race -count=1 -p 1 -v -tags integration ./...; \
	}

.PHONY: test-e2e
# -timeout 40m (bumped from 30m): TestWebUIEndToEnd (e2e/web_test.go, issue
# #260) adds a second Helm chart deploy (the web UI) into the same kind
# cluster plus a real, real-mhvtl-backed backup run driven through a browser
# on top of the existing suite's own real-run tests, so the whole binary's
# aggregate budget needs headroom beyond the pre-existing 30m.
test-e2e: fmt vet temporal-up mhvtl-up zpool-up ## Run the end-to-end suite: control worker in a kind cluster (Helm chart + image), data worker as its OCI container on the host, against mhvtl + ZFS pool + Temporal (brings host resources up/down; the suite manages the cluster + containers).
	@{ \
	  gocache=$$(mktemp -d); \
	  cleanup() { rc=$$?; sudo rm -rf "$$gocache"; \
	    kind delete cluster --name tape-archiver-e2e >/dev/null 2>&1 || true; \
	    docker rm -f tape-archiver-e2e-data >/dev/null 2>&1 || true; \
	    $(MAKE) zpool-down; $(MAKE) mhvtl-down; $(MAKE) temporal-down; exit $$rc; }; \
	  trap cleanup EXIT; \
	  : "-p 1 serializes the suite: it drives one physical mhvtl library and one"; \
	  : "shared kind cluster + Temporal, so package binaries must not run"; \
	  : "concurrently. Runs under sudo so the test process can drive the tape"; \
	  : "devices and corrupt the root-owned staged slices (AC4)."; \
	  : "PLAYWRIGHT_BROWSERS_PATH/PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD are passed"; \
	  : "through explicitly (sudo strips the rest of the environment by"; \
	  : "default) so TestWebUIEndToEnd (e2e/web_test.go) finds the"; \
	  : "nix-provided Chromium instead of skipping — see flake.nix's devShell."; \
	  : "Drive nodes are NOT pinned: nst0/nst1 follow kernel probe order, so"; \
	  : "DTE0 may be nst1; internal/testutil resolves them by SCSI address."; \
	  : "-v so a skipped test (e.g. a drive that never became ready) is"; \
	  : "visible instead of hiding behind a bare ok."; \
	  sudo env \
	    MHVTL_CHANGER_DEV=/dev/sch0 \
	    TAPE_POOL_MOUNT=/mnt/tape-test-pool/archive TAPE_POOL_DATASET=tape_test/archive \
	    TAPE_TEST_SNAPSHOT=test-snap TAPE_TEST_MIN_BYTES=7969177 \
	    TEMPORAL_ADDRESS=localhost:7233 TEMPORAL_NAMESPACE=default \
	    PLAYWRIGHT_BROWSERS_PATH="$$PLAYWRIGHT_BROWSERS_PATH" \
	    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD="$$PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD" \
	    PATH="$$PATH" HOME="$$HOME" GOCACHE="$$gocache" GOMODCACHE="$$(go env GOMODCACHE)" \
	    go test -v -count=1 -p 1 -timeout 40m -tags e2e ./e2e/...; \
	}

.PHONY: benchmark
benchmark: ## TODO: Run write-rate / shoe-shining benchmarks (real hardware; owned by later issue).
	@echo "benchmark: not yet implemented" >&2; exit 1

##@ Code Generation

.PHONY: generate-schema
generate-schema: ## Regenerate committed config JSON schema.
	go run ./cmd/gen-config-schema schemas/run-config.schema.json

.PHONY: check-schema
check-schema: ## Verify committed schema matches generated output (CI check fails on diff).
	go run ./cmd/gen-config-schema | diff schemas/run-config.schema.json -

.PHONY: generate-versions
generate-versions: ## Regenerate committed external-tool versions for the report (needs the pinned tools on PATH).
	go generate ./internal/buildinfo

##@ Dependencies

# Nix fixed-output hashes that are a function of OUR OWN dependency manifests
# (go.mod/go.sum, web/package-lock.json), refreshed by the loop at the end of
# update-dependencies. Each entry is "file:variable:flakeAttr". This excludes
# the version-pinned external tools (nix/ltfs.nix, nix/mhvtl-*.nix,
# nix/recovery-binaries.nix): those track the exact versions on the recovery
# disc (SPEC §2 principle 1) and are bumped by hand, never auto-updated.
#
# webFrontend (npmDepsHash) is listed before web (vendorHash) on purpose:
# `nix build .#web` builds the frontend first, so a stale npmDepsHash would fail
# that build before web's Go vendor hash is reached. worker is independent.
NIX_HASH_TARGETS := \
	nix/web-frontend.nix:npmDepsHash:webFrontend \
	nix/worker.nix:vendorHash:worker \
	nix/web.nix:vendorHash:web

.PHONY: update-dependencies
# Updates every dependency surface as far as it goes automatically:
#   - Nix flake inputs: `nix flake update`.
#   - Go modules: `go get -u ./...` — latest within the current major (a Go
#     major is a distinct import path, so it can't be auto-bumped).
#   - Frontend npm: `npm-check-updates -u --peer` bumps package.json's ranges to
#     the latest majors (which `npm update` won't), `--peer` holding each package
#     to a version its dependents' peer ranges accept so `npm install` doesn't
#     ERESOLVE; ncu prints anything it skipped. `npm install` writes the lockfile.
#
# The final block refreshes each NIX_HASH_TARGETS hash: fake it, build the flake
# attr, and read the real hash back from the fixed-output-hash mismatch. The
# `got:` line is matched strictly and validated as an SRI hash so it can't catch
# buildNpmPackage's own remediation text (which also prints `got: sha256-`). If a
# major bump stops the sources building, no mismatch is reported: the original
# hash is restored and the target aborts with the build tail rather than
# committing a broken update.
update-dependencies: ## Update all dependencies (Nix flake inputs, Go modules, frontend npm incl. majors) and refresh the Nix vendor/npm hashes.
	nix flake update
	go get -u ./...
	go mod tidy
	cd $(WEB_DIR) && npm-check-updates -u --peer
	cd $(WEB_DIR) && npm install
	@{ \
	  fake="sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="; \
	  for target in $(NIX_HASH_TARGETS); do \
	    file=$${target%%:*}; rest=$${target#*:}; var=$${rest%%:*}; attr=$${rest##*:}; \
	    orig=$$(sed -n "s|.*$$var[[:space:]]*=[[:space:]]*\"\(sha256-[^\"]*\)\".*|\1|p" "$$file" | head -1); \
	    [ -n "$$orig" ] || { echo "error: could not find $$var in $$file" >&2; exit 1; }; \
	    echo "Refreshing $$var in $$file via nix build .#$$attr ..."; \
	    sed -i "s|\($$var[[:space:]]*=[[:space:]]*\)\"sha256-[^\"]*\"|\1\"$$fake\"|" "$$file"; \
	    out=$$(nix build ".#$$attr" 2>&1) || true; \
	    hash=$$(printf '%s\n' "$$out" | sed -nE 's|^[[:space:]]*got:[[:space:]]+(sha256-[A-Za-z0-9+/]+=*)[[:space:]]*$$|\1|p' | head -1); \
	    if ! printf '%s' "$$hash" | grep -qE '^sha256-[A-Za-z0-9+/]+=*$$'; then \
	      sed -i "s|\($$var[[:space:]]*=[[:space:]]*\)\"$$fake\"|\1\"$$orig\"|" "$$file"; \
	      echo "error: .#$$attr did not report a fixed-output-hash mismatch; restored $$file to $$orig. Build tail:" >&2; \
	      printf '%s\n' "$$out" | tail -20 >&2; \
	      exit 1; \
	    fi; \
	    sed -i "s|\($$var[[:space:]]*=[[:space:]]*\)\"$$fake\"|\1\"$$hash\"|" "$$file"; \
	    if [ "$$hash" = "$$orig" ]; then echo "$$var unchanged ($$orig)"; else echo "Updated $$var: $$orig -> $$hash"; fi; \
	  done; \
	}

##@ Recovery Disc

.PHONY: recovery-binaries
recovery-binaries: ## Build the static recovery-binary set (age, par2, zstd, tar) + source into result/.
	nix build .#recoveryBinaries

##@ Container Images

# Registry, version, and push toggle for the OCI worker images, following the
# media-processor pattern. VERSION is a single, manually-bumped value — the one
# place a release is versioned (it drives the image tags, the packaged Helm chart
# version, and the release git tag); bump it by hand for a release. PUSH_ALL=true
# additionally tags `:latest` and pushes every tag to the registry; the default
# (false) only builds the images and loads them into the local Docker daemon — no
# publish. Registry auth is assumed to be present in the Docker daemon (no
# `docker login` step here), matching media-processor.
CONTAINER_REGISTRY ?= ghcr.io/soliddowant
VERSION ?= 0.0.1-dev
PUSH_ALL ?= false

DATA_WORKER_IMAGE := $(CONTAINER_REGISTRY)/tape-archiver/data-worker
DATA_WORKER_IMAGE_TAGS := $(DATA_WORKER_IMAGE):$(VERSION) $(if $(filter true,$(PUSH_ALL)),$(DATA_WORKER_IMAGE):latest)

CONTROL_WORKER_IMAGE := $(CONTAINER_REGISTRY)/tape-archiver/control-worker
CONTROL_WORKER_IMAGE_TAGS := $(CONTROL_WORKER_IMAGE):$(VERSION) $(if $(filter true,$(PUSH_ALL)),$(CONTROL_WORKER_IMAGE):latest)

WEB_IMAGE := $(CONTAINER_REGISTRY)/tape-archiver/web
WEB_IMAGE_TAGS := $(WEB_IMAGE):$(VERSION) $(if $(filter true,$(PUSH_ALL)),$(WEB_IMAGE):latest)

# Build a streamed OCI image, load it into the local Docker daemon, tag it, and
# (when PUSH_ALL=true) push every tag. $(1)=flake attr, $(2)=tag list.
#
# The image build passes VERSION through as TA_VERSION and runs `--impure` so the
# flake can read it (builtins.getEnv) and stamp the human-readable release version
# into the binary — the release version is a build argument, never committed to
# git, so it cannot reach a pure evaluation any other way. The build is still
# deterministic given the same TA_VERSION + commit; `--impure` only opens the env
# channel for that one string. The imageName/imageTag evals stay pure — they do
# not depend on the app version.
define build-load-image
	image_ref="$$(nix eval --raw .#$(1).imageName):$$(nix eval --raw .#$(1).imageTag)"; \
	"$$(TA_VERSION="$(VERSION)" nix build --impure --print-out-paths --no-link .#$(1))" | docker load; \
	for tag in $(2); do \
	  echo "tagging $$image_ref -> $$tag"; \
	  docker tag "$$image_ref" "$$tag"; \
	done; \
	if [ "$(PUSH_ALL)" = "true" ]; then \
	  for tag in $(2); do \
	    echo "pushing $$tag"; docker push "$$tag"; \
	  done; \
	else \
	  echo "Skipping registry push (set PUSH_ALL=true to push: $(2))"; \
	fi
endef

.PHONY: build-images
build-images: ## Build the data-worker, control-worker, and web OCI images, load them into the local Docker daemon, and tag them (PUSH_ALL=true also tags :latest and pushes).
	@$(call build-load-image,dataWorkerImage,$(DATA_WORKER_IMAGE_TAGS))
	@$(call build-load-image,controlWorkerImage,$(CONTROL_WORKER_IMAGE_TAGS))
	@$(call build-load-image,webImage,$(WEB_IMAGE_TAGS))

##@ Deploy

CONTROL_WORKER_CHART := deploy/charts/tape-archiver-control-worker
# A Temporal address is required to render the chart; this placeholder only
# satisfies the lint/template checks and is not baked into any release artifact.
CHART_LINT_ADDRESS ?= temporal-frontend.temporal.svc.cluster.local:7233

# Render args for the opt-in KEDA ScaledJob path (type: scaledjob + a KEDA credential).
# The dev API key value only satisfies the render check; it is not a release artifact.
CHART_LINT_SCALEDJOB_ARGS := --set resources.controllers.main.type=scaledjob \
	--set config.temporal.keda.apiKey.value=chart-lint-placeholder

WEB_CHART := deploy/charts/tape-archiver-web
# Placeholder values only used to satisfy chart-lint's render/lint checks; none of
# these are baked into any release artifact. secretKeyRef references point at
# Secret names that need not actually exist for `helm template`/`helm lint`.
# sessionKey is deliberately left unset here so the default lint/render exercises the
# chart's generate-the-key path; WEB_CHART_LINT_SESSIONKEY_ARGS overrides it below to
# also render the operator-supplied-Secret path.
WEB_CHART_LINT_ARGS := --set config.temporal.address=$(CHART_LINT_ADDRESS) \
	--set config.web.oidc.issuerUrl=https://idp.example.com \
	--set config.web.oidc.clientId=tape-archiver-web \
	--set config.web.oidc.redirectUrl=https://tape-archiver.example.com/auth/callback \
	--set config.web.oidc.clientSecret.secretKeyRef.name=chart-lint-placeholder \
	--set config.web.oidc.clientSecret.secretKeyRef.key=clientSecret

# Renders the alternative session-key path: an operator-supplied Secret via secretKeyRef.
WEB_CHART_LINT_SESSIONKEY_ARGS := --set config.web.sessionKey.secretKeyRef.name=chart-lint-placeholder \
	--set config.web.sessionKey.secretKeyRef.key=sessionKey

# Render args for the web chart's optional run presets (issue #417).
WEB_CHART_LINT_PRESETS_ARGS := --set-json 'config.web.presets=[{"name":"host-archive","description":"Host datasets","config":{"sources":[{"zfsPath":{"name":"bulk-pool-01/archive"}}],"copies":2,"library":{"tapeCapacityBytes":18000000000000}}}]'

# Render args for the web chart's optional Ingress shape.
WEB_CHART_LINT_INGRESS_ARGS := --set resources.ingress.main.enabled=true \
	--set resources.ingress.main.className=nginx \
	--set resources.ingress.main.hosts[0].host=tape-archiver.example.com \
	--set resources.ingress.main.hosts[0].paths[0].path=/

.PHONY: chart-lint
chart-lint: ## Fetch chart deps, lint, and render the control-worker chart shapes (Deployment + ScaledJob) and the web chart shapes (Deployment + Service, and Ingress when enabled); no cluster needed.
	helm dependency update $(CONTROL_WORKER_CHART)
	helm lint $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS)
	helm lint $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS) $(CHART_LINT_SCALEDJOB_ARGS)
	# Default (Deployment) shape.
	helm template $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS) >/dev/null
	# Opt-in ScaledJob shape: must render a ScaledJob + TriggerAuthentication and no Deployment.
	helm template $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS) $(CHART_LINT_SCALEDJOB_ARGS) \
		| grep -q '^kind: ScaledJob' || { echo "chart-lint: ScaledJob not rendered on the scaledjob path"; exit 1; }
	helm template $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS) $(CHART_LINT_SCALEDJOB_ARGS) \
		| grep -q '^kind: Deployment' && { echo "chart-lint: Deployment leaked onto the scaledjob path"; exit 1; } || true
	# The grace period must cover the final-scrape wait plus 30s of shutdown, or every
	# SIGTERM ends in SIGKILL (issue #390).
	@for args in "" "--set config.controlWorker.metrics.enabled=true" \
	  "--set config.controlWorker.metrics.enabled=true --set config.controlWorker.metricsScrapeWaitSeconds=120"; do \
	  out=$$(helm template $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS) $$args) || exit 1; \
	  grace=$$(echo "$$out" | sed -n 's/^ *terminationGracePeriodSeconds: *//p'); \
	  wait=$$(echo "$$out" | { grep -A1 'name: METRICS_SCRAPE_WAIT_TIMEOUT' || true; } | sed -n 's/^ *value: *"\{0,1\}\([0-9][0-9]*\)s"\{0,1\} *$$/\1/p'); \
	  { [ -n "$$grace" ] && [ -n "$$wait" ] && [ "$$grace" -ge $$((wait + 30)) ]; } \
	    || { echo "chart-lint: control-worker grace '$$grace' does not cover scrape wait '$$wait's + 30s ($$args)"; exit 1; }; \
	done
	# Enabling scaledjob without a KEDA credential renders a plaintext ScaledJob (for an
	# unauthenticated Temporal): it must succeed and emit NO TriggerAuthentication.
	helm template $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS) --set resources.controllers.main.type=scaledjob >/dev/null \
		|| { echo "chart-lint: scaledjob without a KEDA credential must render (plaintext Temporal)"; exit 1; }
	helm template $(CONTROL_WORKER_CHART) --set config.temporal.address=$(CHART_LINT_ADDRESS) --set resources.controllers.main.type=scaledjob \
		| grep -q '^kind: TriggerAuthentication' && { echo "chart-lint: plaintext scaledjob must not emit a TriggerAuthentication"; exit 1; } || true
	# --- web chart ---
	helm dependency update $(WEB_CHART)
	helm lint $(WEB_CHART) $(WEB_CHART_LINT_ARGS)
	helm lint $(WEB_CHART) $(WEB_CHART_LINT_ARGS) $(WEB_CHART_LINT_INGRESS_ARGS)
	# Default shape: Deployment + Service, no Ingress (disabled by default), no
	# ScaledJob (the web UI is a Deployment-only chart, no KEDA support).
	# A per-invocation mktemp path (not a fixed /tmp name) plus a trap-based
	# cleanup: each Makefile recipe line otherwise runs in its own shell, so
	# wrapping this in one `@{ ... }` block is what lets the same $$tmpfile be
	# referenced across the render + all four assertions below, and the trap
	# still removes it if an assertion exits early — a fixed shared path would
	# race two concurrent `make chart-lint` runs (e.g. two CI checks on a
	# shared runner) reading/deleting each other's rendered YAML.
	@{ \
	  tmpfile=$$(mktemp); \
	  trap 'rm -f "$$tmpfile"' EXIT; \
	  helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) > "$$tmpfile"; \
	  grep -q '^kind: Deployment' "$$tmpfile" \
	    || { echo "chart-lint: Deployment not rendered by the web chart"; exit 1; }; \
	  grep -q '^kind: Service' "$$tmpfile" \
	    || { echo "chart-lint: Service not rendered by the web chart"; exit 1; }; \
	  grep -q '^kind: Secret' "$$tmpfile" \
	    || { echo "chart-lint: generated session-key Secret not rendered when sessionKey.secretKeyRef is unset"; exit 1; }; \
	  grep -q '^kind: Ingress' "$$tmpfile" \
	    && { echo "chart-lint: Ingress rendered by the web chart despite being disabled by default"; exit 1; } || true; \
	  grep -q '^kind: ScaledJob' "$$tmpfile" \
	    && { echo "chart-lint: ScaledJob rendered by the web chart — it is a Deployment-only chart"; exit 1; } || true; \
	}
	# Operator-supplied session-key Secret path: setting sessionKey.secretKeyRef must
	# render NO Secret (the strict #255 posture — nothing session-key-related emitted).
	helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) $(WEB_CHART_LINT_SESSIONKEY_ARGS) \
		| grep -q '^kind: Secret' && { echo "chart-lint: web chart rendered a Secret despite sessionKey.secretKeyRef being set"; exit 1; } || true
	# Opt-in Ingress shape: must render an Ingress alongside the Deployment + Service.
	helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) $(WEB_CHART_LINT_INGRESS_ARGS) \
		| grep -q '^kind: Ingress' || { echo "chart-lint: Ingress not rendered by the web chart when enabled"; exit 1; }
	# Run presets (issue #417): mounted + RUN_PRESETS_FILE only when configured; a
	# preset carrying a secret fails the values schema.
	helm lint $(WEB_CHART) $(WEB_CHART_LINT_ARGS) $(WEB_CHART_LINT_PRESETS_ARGS)
	helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) $(WEB_CHART_LINT_PRESETS_ARGS) \
		| grep -q '^  presets.json: ' || { echo "chart-lint: run presets ConfigMap not rendered"; exit 1; }
	helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) $(WEB_CHART_LINT_PRESETS_ARGS) \
		| grep -q 'RUN_PRESETS_FILE' || { echo "chart-lint: RUN_PRESETS_FILE not set with presets configured"; exit 1; }
	helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) \
		| grep -q 'RUN_PRESETS_FILE' && { echo "chart-lint: RUN_PRESETS_FILE set without presets"; exit 1; } || true
	helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) --set-json 'config.web.presets=[{"name":"x","config":{"encryption":{"identity":"AGE-SECRET-KEY-1X"}}}]' >/dev/null 2>&1 \
		&& { echo "chart-lint: a preset carrying encryption.identity must fail the values schema"; exit 1; } || true
	# The PodMonitor shares the Deployment's name, so tooling that pairs a scrape
	# with its workload by name (e.g. a KEDA ScaledObject) can match them.
	@out=$$(helm template $(WEB_CHART) $(WEB_CHART_LINT_ARGS) --set config.web.metrics.enabled=true) || exit 1; \
	  pm=$$(echo "$$out" | awk '/^kind: PodMonitor/{f=1} f&&/^  name:/{print $$2; exit}'); \
	  dep=$$(echo "$$out" | awk '/^kind: Deployment/{f=1} f&&/^  name:/{print $$2; exit}'); \
	  { [ -n "$$pm" ] && [ "$$pm" = "$$dep" ]; } \
	    || { echo "chart-lint: web PodMonitor name '$$pm' does not match Deployment name '$$dep'"; exit 1; }

DATA_WORKER_UNIT := deploy/data-worker/tape-archiver-data-worker.service

.PHONY: unit-lint
unit-lint: ## Verify the reference data-worker systemd unit (no running service needed).
	systemd-analyze verify $(DATA_WORKER_UNIT)

##@ Helm

# Package (and optionally publish) the control-worker and web Helm charts, following
# the media-processor pattern. Each chart's version and app version are both stamped
# from VERSION at package time, so the packaged artifacts are versioned in lockstep
# with the images. HELM_PUSH defaults to PUSH_ALL: the default (false) only writes
# the packaged .tgz files under bin/helm/ — it never publishes; HELM_PUSH=true pushes
# them to the OCI chart registry. The data worker has no chart — it deploys via a
# systemd unit + Docker container (SPEC §4.1).
HELM_REGISTRY := $(CONTAINER_REGISTRY)/charts
HELM_PUSH ?= $(PUSH_ALL)
HELM_PACKAGE := $(BIN_DIR)/helm/tape-archiver-control-worker-$(VERSION).tgz
WEB_HELM_PACKAGE := $(BIN_DIR)/helm/tape-archiver-web-$(VERSION).tgz
# Chart inputs, excluding fetched subcharts under charts/ so a dependency update does
# not spuriously re-trigger packaging.
HELM_CHART_FILES := $(shell find $(CONTROL_WORKER_CHART) -type f ! -path "*/charts/*" 2>/dev/null)
WEB_HELM_CHART_FILES := $(shell find $(WEB_CHART) -type f ! -path "*/charts/*" 2>/dev/null)

# Package (and optionally push) one chart into the target rule's own $(@D)/$@ —
# mirrors build-load-image's parameterized-macro pattern above, so a future change
# to the packaging/push flow (e.g. extra `helm package` flags) is made once instead
# of hand-applied to two near-identical recipes. $(1)=chart dir.
define package-helm-chart
	@mkdir -p "$(@D)"
	helm package "$(1)" --dependency-update --version "$(VERSION)" --app-version "$(VERSION)" --destination "$(@D)"
	$(if $(filter true,$(HELM_PUSH)),helm push "$@" oci://$(HELM_REGISTRY),@echo "Skipping chart push (set PUSH_ALL=true to push to oci://$(HELM_REGISTRY))")
endef

$(HELM_PACKAGE): $(HELM_CHART_FILES)
	$(call package-helm-chart,$(CONTROL_WORKER_CHART))

$(WEB_HELM_PACKAGE): $(WEB_HELM_CHART_FILES)
	$(call package-helm-chart,$(WEB_CHART))

.PHONY: helm
helm: $(HELM_PACKAGE) $(WEB_HELM_PACKAGE) ## Package the control-worker and web Helm charts into bin/helm/ (PUSH_ALL=true also pushes them to the OCI chart registry).

##@ Frontend

$(WEB_DIR)/node_modules/.package-lock.json: $(WEB_DIR)/package.json $(WEB_DIR)/package-lock.json
	cd $(WEB_DIR) && npm ci
	@touch $@

# Rebuilds only when frontend sources (or the installed deps) actually
# changed, same file-target caching pattern as the $(BIN_DIR)/* Go targets
# below. `npm run build` (tsc -b && vite build) empties CMD_WEB_DIST before
# writing, which is why the stamp file is (re)touched after the build rather
# than tracked as a build output itself. emptyOutDir also deletes the
# committed CMD_WEB_DIST/.gitkeep placeholder (see cmd/web/assets.go), so it
# is recreated afterward — otherwise every build would dirty the working
# tree with a spurious "deleted: .gitkeep".
$(CMD_WEB_DIST_STAMP): $(WEB_DIR)/node_modules/.package-lock.json $(WEB_SRC_FILES)
	cd $(WEB_DIR) && npm run build
	@touch $(CMD_WEB_DIST)/.gitkeep
	@touch $@

.PHONY: frontend-build
frontend-build: $(CMD_WEB_DIST_STAMP) ## Build the web/ frontend; output lands in cmd/web/dist (embedded by cmd/web).

.PHONY: frontend-test
frontend-test: $(WEB_DIR)/node_modules/.package-lock.json ## Run the frontend's vitest unit tests.
	cd $(WEB_DIR) && npm test

.PHONY: frontend-lint
frontend-lint: $(WEB_DIR)/node_modules/.package-lock.json ## Run eslint and tsc --noEmit over the frontend.
	cd $(WEB_DIR) && npm run lint
	cd $(WEB_DIR) && npm run typecheck

##@ Build

$(BIN_DIR)/worker: $(GO_SOURCE_FILES)
	@mkdir -p "$(BIN_DIR)"
	go build -ldflags="-s -w" -o "$@" ./cmd/worker

$(BIN_DIR)/gen-config-schema: $(GO_SOURCE_FILES)
	@mkdir -p "$(BIN_DIR)"
	go build -ldflags="-s -w" -o "$@" ./cmd/gen-config-schema

$(BIN_DIR)/tapectl: $(GO_SOURCE_FILES)
	@mkdir -p "$(BIN_DIR)"
	go build -ldflags="-s -w" -o "$@" ./cmd/tapectl

# cmd/web embeds CMD_WEB_DIST at compile time (go:embed), so it must exist
# (and be current) before this compiles; see the Frontend section above.
$(BIN_DIR)/web: $(CMD_WEB_DIST_STAMP) $(GO_SOURCE_FILES)
	@mkdir -p "$(BIN_DIR)"
	go build -ldflags="-s -w" -o "$@" ./cmd/web

# webdevoidc/webdevseed/webdevdiscord (issues #265/#313, `make web-dev`) are
# dev-tooling-only binaries — deliberately NOT part of `build`'s default binary
# set below (they are never shipped in an image or used outside a developer's
# own machine); the web-dev target below builds them directly as its own
# prerequisites.
$(BIN_DIR)/webdevoidc: $(GO_SOURCE_FILES)
	@mkdir -p "$(BIN_DIR)"
	go build -ldflags="-s -w" -o "$@" ./cmd/webdevoidc

$(BIN_DIR)/webdevseed: $(GO_SOURCE_FILES)
	@mkdir -p "$(BIN_DIR)"
	go build -ldflags="-s -w" -o "$@" ./cmd/webdevseed

$(BIN_DIR)/webdevdiscord: $(GO_SOURCE_FILES)
	@mkdir -p "$(BIN_DIR)"
	go build -ldflags="-s -w" -o "$@" ./cmd/webdevdiscord

.PHONY: build
build: $(BIN_DIR)/worker $(BIN_DIR)/gen-config-schema $(BIN_DIR)/tapectl $(BIN_DIR)/web ## Build all binaries into bin/.

.PHONY: clean
# find, not rm -rf $(CMD_WEB_DIST)/*: dist/.build-stamp is a dotfile, and a
# shell glob doesn't match those, so a glob-based rm would silently leave the
# stamp in place and cause the next build to skip a fresh frontend build.
clean: ## Remove build artifacts (binaries, packaged Helm charts, fetched chart subcharts, frontend build output).
	@rm -rf $(BIN_DIR) $(CONTROL_WORKER_CHART)/charts $(WEB_CHART)/charts
	@find $(CMD_WEB_DIST) -mindepth 1 -not -name '.gitkeep' -delete

##@ Release

.PHONY: build-all
build-all: build-images helm ## Build all release artifacts: the data-, control-, and web images, and the packaged control-worker + web Helm charts (pushes when PUSH_ALL=true).

# Cut a release, mirroring media-processor: VERSION drives the tag `v$(VERSION)`. This
# is a dry run by default — SAFETY_PREFIX is `echo` unless PUSH_ALL=true, so the tag,
# pushes, and GitHub release are only printed. PUSH_ALL=true runs them for real. The
# unprefixed `gh auth status` runs first (under `set -e`), so an unauthenticated `gh`
# aborts the whole target before any tag is created. Requires the GitHub CLI (gh).
.PHONY: release
release: TAG = v$(VERSION)
release: SAFETY_PREFIX = $(if $(filter true,$(PUSH_ALL)),,echo)
release: build-all ## Cut a GitHub release for v$(VERSION). Dry run by default; set PUSH_ALL=true to tag, push, and publish. Requires gh.
	@gh auth status
	@$(SAFETY_PREFIX) git tag -a $(TAG) -m "Release $(TAG)"
	@$(SAFETY_PREFIX) git push origin
	@$(SAFETY_PREFIX) git push origin --tags
	@$(SAFETY_PREFIX) gh release create $(TAG) --generate-notes --latest --verify-tag

##@ Local Dev

.PHONY: temporal-up
temporal-up: ## Start the local Temporal dev stack (server + Web UI).
	docker compose up -d --wait
	@echo "Temporal is ready.  gRPC: localhost:7233  Web UI: http://localhost:8233  Namespace: default"

.PHONY: temporal-down
temporal-down: ## Stop the local Temporal dev stack and remove volumes/networks.
	docker compose down -v --remove-orphans

.PHONY: mhvtl-up
mhvtl-up: ## Start the mhvtl virtual tape library (2 drives, 47 storage + 3 I/O slots).
	@$(PROJECT_DIR)/scripts/mhvtl-up.sh

.PHONY: mhvtl-down
mhvtl-down: ## Stop the mhvtl virtual tape library and unload the kernel module.
	@$(PROJECT_DIR)/scripts/mhvtl-down.sh

.PHONY: mhvtl-reset
# Full down+up so every tape is recreated blank (make_vtl_media -f) and the
# changer reloads library_contents — i.e. all 47 tapes returned to their home
# slots. Unlike mhvtl-up (a no-op when the module is already loaded, so it can
# never undo a prior session's slot moves or non-blank tapes), this always
# rebuilds the library from scratch. If mhvtl-down fails (module wedged/in use),
# Make aborts before mhvtl-up rather than silently no-op'ing onto stale state.
mhvtl-reset: ## Reset the mhvtl virtual library to a pristine state: all 47 tapes blank and back in their home slots.
	@$(PROJECT_DIR)/scripts/mhvtl-down.sh
	@$(PROJECT_DIR)/scripts/mhvtl-up.sh

.PHONY: zpool-up
zpool-up: ## Create an ephemeral file-backed ZFS pool for integration tests.
	@$(PROJECT_DIR)/scripts/zpool-up.sh

.PHONY: zpool-down
zpool-down: ## Destroy the ephemeral ZFS test pool.
	@$(PROJECT_DIR)/scripts/zpool-down.sh

# WEB_DEV_STATE_DIR holds web-dev-up.sh/web-dev-down.sh's PID files, logs, the
# persisted WEB_SESSION_KEY, and the data worker's staging directory —
# entirely outside the repo, mirroring zpool-up.sh's /var/tmp backing file and
# mhvtl-up.sh's /opt/mhvtl media directory.
WEB_DEV_STATE_DIR ?= /var/tmp/tape-archiver-web-dev

# WEB_DEV_OBS_COMPOSE invokes docker-compose.web-dev.yml under its own
# explicit compose project name: the directory basename (the same
# per-directory default docker compose would derive itself, preserving
# per-worktree isolation) plus an "-obs" suffix so it never shares a project
# with the root docker-compose.yml (dev Temporal) — sharing one would make
# each side's `down --remove-orphans` delete the other side's containers as
# "orphans"; see docker-compose.web-dev.yml's header comment.
# scripts/web-dev-up.sh constructs the identical invocation itself (see its
# observability-stack comment for why it can't go through this Makefile).
WEB_DEV_OBS_COMPOSE = WEB_DEV_LOG_DIR=$(WEB_DEV_STATE_DIR)/logs docker compose \
	-p "$$(basename $(PROJECT_DIR) | tr '[:upper:]' '[:lower:]')-obs" \
	-f $(PROJECT_DIR)/docker-compose.web-dev.yml

.PHONY: web-dev-observability-up
# The mkdir matters: the vector service bind-mounts the logs directory, and
# if it doesn't exist before `compose up`, Docker auto-creates it as
# root:root — which then breaks web-dev-up.sh's later unprivileged daemons
# (webdevoidc in particular) trying to create their log files in it. The
# mkdir runs as the invoking user, matching web-dev-up.sh's own `mkdir -p
# "$LOG_DIR"`, so the directory ends up correctly owned whichever entry
# point (this target standalone, or web-dev-up.sh's direct compose call)
# creates it first. This target is still deliberately NOT a `web-dev`
# Makefile prerequisite: web-dev-up.sh calls the compose stack directly, the
# same reason zpool-up.sh is invoked directly rather than via a `zpool-up`
# prerequisite (see web-dev's own comment below). Exposed as its own target
# for manual use/discoverability and as the counterpart web-dev-down invokes
# below.
web-dev-observability-up: ## Start the web-dev-only VictoriaLogs + VictoriaMetrics + log-shipper stack (issue #280; never a dependency of test-integration/test-e2e — see docker-compose.web-dev.yml).
	mkdir -p $(WEB_DEV_STATE_DIR)/logs
	$(WEB_DEV_OBS_COMPOSE) up -d --wait --wait-timeout 120
	@echo "VictoriaLogs is ready: http://localhost:9428  VictoriaMetrics: http://localhost:8428"

.PHONY: web-dev-observability-down
web-dev-observability-down: ## Stop the web-dev-only VictoriaLogs/VictoriaMetrics/log-shipper stack and remove its volumes/networks.
	$(WEB_DEV_OBS_COMPOSE) down -v --remove-orphans

.PHONY: web-dev
# Depends on temporal-up/mhvtl-reset directly (not web-dev-up.sh calling `make`
# itself), the same pattern test-integration/test-e2e already use, so Make's
# own dependency graph — not ad hoc shell — decides what needs bringing up.
# recovery-binaries provides the real static age/par2/zstd/tar the data
# worker's Report phase requires (nix build .#recoveryBinaries, cached after
# the first run).
#
# mhvtl-reset (not mhvtl-up) so every session starts with a pristine library —
# all 47 tapes blank and home — regardless of what a prior session's runs left
# behind (tapes moved into drives, tapes written non-blank) or whether a
# crash/SIGKILL skipped web-dev-down's mhvtl teardown. A plain mhvtl-up no-ops
# when the module is still loaded, so it could not undo that stale state, which
# is exactly what left a submitted run failing on empty/non-blank selected slots.
# Safe here because the reset runs as a prerequisite, before any worker or seed
# run is in flight (contrast zpool-up below, which is intentionally NOT a
# prerequisite because it would blow away in-flight snapshot state on a restart).
# Between runs within a live session, `make mhvtl-reset` restores the library by
# hand.
#
# Deliberately NOT a zpool-up (or web-dev-observability-up) prerequisite
# here, unlike temporal-up/mhvtl-up: zpool-up.sh destroys and recreates the
# pool on every invocation (the right behavior for test-integration/test-e2e,
# which each want a guaranteed-clean pool) — for web-dev, that would silently
# blow away the ZFS snapshot backing whatever sample runs are still in
# flight (webdevseed's background seeding pass, or any run submitted through
# the UI mid-session) if it ran again while a previous invocation's state
# was still around (e.g. after a crash/SIGKILL, which cannot be trapped —
# see web-dev-up.sh's "Interrupt handling" comment and web-dev-down below).
# web-dev-observability-up has a different ordering constraint (see its own
# comment above) but the same conclusion: web-dev-up.sh instead calls
# zpool-up.sh and the observability compose stack directly, each only when
# needed/in the right order.
web-dev: $(BIN_DIR)/web $(BIN_DIR)/worker $(BIN_DIR)/webdevoidc $(BIN_DIR)/webdevseed $(BIN_DIR)/webdevdiscord recovery-binaries temporal-up mhvtl-reset ## One-command local web UI: dev Temporal + mhvtl + ZFS pool + VictoriaLogs/VictoriaMetrics + a local OIDC provider + a fake Discord webhook + control/data workers, seeded with sample dry-runs, cmd/web in the foreground. Interrupting (Ctrl+C/SIGINT or SIGTERM) runs the full web-dev-down teardown before exiting — see docs/web-ui.md's "Local development".
	@BIN_DIR=$(BIN_DIR) WEB_DEV_STATE_DIR=$(WEB_DEV_STATE_DIR) $(PROJECT_DIR)/scripts/web-dev-up.sh

.PHONY: web-dev-down
web-dev-down: ## Tear down everything `make web-dev` brought up: the OIDC provider and control/data workers, then VictoriaLogs/VictoriaMetrics, Temporal/mhvtl/zpool (via their own *-down targets). Also what `make web-dev` itself runs on interrupt; use this directly only after a crash/SIGKILL.
	@WEB_DEV_STATE_DIR=$(WEB_DEV_STATE_DIR) $(PROJECT_DIR)/scripts/web-dev-down.sh
	@$(MAKE) web-dev-observability-down
	@$(MAKE) zpool-down
	@$(MAKE) mhvtl-down
	@$(MAKE) temporal-down
