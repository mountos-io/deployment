# mountOS init-hub (production) — client deploy package.
# There is intentionally NO destroy / down / DB-drop target. apply can still
# replace instances: read the plan. Decommissioning a hub is a deliberate manual
# runbook, never a button.
SHELL := /usr/bin/env bash
HERE  := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
# Cloud demarcation: each cloud's substrate lives under clouds/<cloud>/terraform.
# aws | gcp | azure. See release.yaml's clouds section for the verification
# level each one has (AWS is Floci-plan-verified; GCP/Azure are validate+tflint
# only — no local emulator equivalent exists for those).
# Default comes from answers.env's CLOUD= line when present (env/CLI still wins).
CLOUD ?= $(strip $(shell sed -n 's/^CLOUD=\([a-zA-Z]*\).*$$/\1/p' $(HERE)answers.env 2>/dev/null))
ifeq ($(CLOUD),)
CLOUD := aws
endif
TF    := $(HERE)clouds/$(CLOUD)/terraform
GOBIN_DIR ?= $(HOME)/go/bin

.PHONY: help interview validate plan apply bootstrap verify upgrade region-bootstrap block-roll hub-cert vuln

help:
	@echo "mountOS init-hub (production):"
	@echo "  interview  scaffold answers.env from the sample"
	@echo "  validate   terraform fmt-check + validate (no cloud credentials needed)"
	@echo "  plan       terraform plan  (preview the substrate)"
	@echo "  apply      terraform apply (provision network/KMS/DB/compute/LBs; can replace instances, read the plan)"
	@echo "  bootstrap  generate fresh keys -> seed the hub secret store (cloud-native or your byo Vault; run ONCE, operator-side)"
	@echo "  hub-cert   Azure: make the private CA and the hub server certificate once (bootstrap runs it too)"
	@echo "  verify     read-only health gates against the running hub"
	@echo "  upgrade    print the upgrade steps (changes nothing; full runbook: README, Upgrade)"
	@echo "  region-bootstrap  seed the region secret store (dataserv/gcserv/blockserv keys, unconditional) + fan out hub<->region verifiers"
	@echo "  block-roll  replace block storage members one at a time, never both members of one copyset at once"
	@echo "  vuln       govulncheck over the Go modules (bootstrap/keygen, verify)"
	@echo ""
	@echo "  CLOUD=$(CLOUD) (default aws). Substrate: clouds/$(CLOUD)/terraform"
	@echo "  NO destroy target by design."

interview:
	@test -f "$(HERE)answers.env" || cp "$(HERE)answers.sample.env" "$(HERE)answers.env"
	@echo "edit $(HERE)answers.env, then: make plan"

# Schema-level gate, safe anywhere: no backend, no credentials, no state.
validate:
	@terraform -chdir="$(TF)" fmt -check -recursive
	@terraform -chdir="$(TF)" init -backend=false -input=false >/dev/null
	@terraform -chdir="$(TF)" validate

plan:
	@test -f "$(TF)/backend.tf" || { echo "ERROR: create $(TF)/backend.tf from backend.tf.sample — encrypted remote state is required for production"; exit 1; }
	@terraform -chdir="$(TF)" plan -var-file=terraform.tfvars

apply:
	@test -f "$(TF)/backend.tf" || { echo "ERROR: create $(TF)/backend.tf from backend.tf.sample — encrypted remote state is required for production"; exit 1; }
	@terraform -chdir="$(TF)" apply -var-file=terraform.tfvars

bootstrap:
	@CLOUD="$(CLOUD)" bash "$(HERE)bootstrap/seed-vault.sh"

hub-cert:
	@test "$(CLOUD)" = azure || { echo "hub-cert is for CLOUD=azure"; exit 1; }
	@bash "$(HERE)bootstrap/azure-hub-cert.sh"

region-bootstrap:
	@bash "$(HERE)bootstrap/region-seed.sh"

verify:
	@CLOUD="$(CLOUD)" bash "$(HERE)verify.sh"

# The database migration runs on a node, inside the private network, so this
# target only prints the steps.
upgrade:
	@echo "Upgrade steps: README.md, section Upgrade. Read it and the release notes first."
	@echo ""
	@echo "1.32 to 1.33 is NOT a rolling upgrade. It needs a maintenance window with all services stopped."
	@echo ""
	@echo "Later releases:"
	@echo "  1. migrate the schema (hub, then data in each region)"
	@echo "  2. set hub_version in clouds/$(CLOUD)/terraform/terraform.tfvars, make apply"
	@echo "  3. set data_version, make apply (GCP: replace the data nodes by hand, one at a time)"
	@echo "  4. set block_version, make block-roll"
	@echo "  5. set client_version and pfkit_version (AWS test clients), make apply, upgrade the clients"
	@echo ""
	@echo "A plain apply replaces all changed block members at once. If the plan shows one, run make block-roll first (read its plans: a step can carry hub changes)."
	@echo "Azure, and an AWS hub with appserv_direct_ip: make apply does not upgrade the running nodes. See README, Later releases."

# Block storage members are single VMs, not an instance group. A plain apply
# replaces every changed member in the same run. This replaces them one at a
# time.
block-roll:
	@CLOUD="$(CLOUD)" "$(HERE)block-roll.sh"

vuln: ## Fail on known vulnerabilities in the Go modules (govulncheck)
	@PATH="$(GOBIN_DIR):$$PATH" govulncheck -version >/dev/null 2>&1 || { echo "vuln: govulncheck not found in $(GOBIN_DIR) (install: go install golang.org/x/vuln/cmd/govulncheck@latest)"; exit 1; }
	cd $(HERE)bootstrap/keygen && PATH="$(GOBIN_DIR):$$PATH" govulncheck ./...
	cd $(HERE)verify && PATH="$(GOBIN_DIR):$$PATH" govulncheck ./...
