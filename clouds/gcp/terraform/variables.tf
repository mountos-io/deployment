# Hub vars. Mirrors clouds/aws/terraform/variables.tf; GCP-specific naming
# (machine types are Tau T2A — the ARM family — sized as close to the AWS
# Graviton defaults as GCP's shapes allow, not an exact match).

variable "mode" {
  type        = string
  description = "Deployment mode. production enables HA-leaning defaults."
  default     = "production"
  validation {
    condition     = contains(["production", "non-production"], var.mode)
    error_message = "mode must be production or non-production."
  }
}

variable "hub_domain" {
  type        = string
  description = "Public hub FQDN (e.g. hub.acme.com). REQUIRED — clients reach https://<hub_domain>."
  validation {
    condition     = length(var.hub_domain) > 0 && !can(regex("(^|\\.)(example|changeme|replace|your-domain)(\\.|$)", lower(var.hub_domain)))
    error_message = "Set hub_domain to your real public FQDN (placeholders like example/changeme/replace are rejected)."
  }
}

variable "appserv_count" {
  type        = number
  description = "Desired/min/max appserv instances in the MIG."
  default     = 2
}

variable "appserv_machine_type" {
  type        = string
  description = "GCE machine type for appserv (Tau T2A, arm64)."
  default     = "t2a-standard-2"
}

variable "admin_db_mode" {
  type        = string
  description = "Admin DB provisioning mode: provision-sql | byo."
  default     = "provision-sql"
  validation {
    condition     = contains(["provision-sql", "byo"], var.admin_db_mode)
    error_message = "admin_db_mode must be provision-sql or byo."
  }
}

variable "admin_db_provider_version" {
  type        = string
  description = "Admin DB engine major version (PostgreSQL)."
  default     = "POSTGRES_18"
}

variable "db_tier" {
  type        = string
  description = "Cloud SQL machine tier (provision-sql mode)."
  default     = "db-custom-2-8192"
}

variable "db_edition" {
  type        = string
  description = "Cloud SQL edition of the admin DB (provision-sql mode). db-custom-* tiers need ENTERPRISE. PostgreSQL 16 and later defaults to ENTERPRISE_PLUS when the edition is not set. Keep the edition of an existing instance."
  default     = "ENTERPRISE"

  validation {
    condition     = contains(["ENTERPRISE", "ENTERPRISE_PLUS"], var.db_edition)
    error_message = "db_edition must be ENTERPRISE or ENTERPRISE_PLUS."
  }
}

variable "db_disk_gb" {
  type        = number
  description = "Cloud SQL disk size in GiB (provision-sql mode)."
  default     = 100
}

variable "db_username" {
  type        = string
  description = "Cloud SQL master username (provision-sql mode)."
  default     = "mountos"
}

# Secret store. This package NEVER installs or launches HashiCorp Vault (BSL:
# packaging a product so Vault must be downloaded for it to operate is
# "embedded" use). Two supported providers:
#   gcp (RECOMMENDED)  cloud-native Secret Manager — platform-managed HA,
#                      instance service-account auth (Application Default
#                      Credentials), no AppRole/CA machinery; the seed scripts
#                      write the initial mountos__* secrets.
#   hashicorp (byo)    the operator brings a Vault (HCP Vault Dedicated or
#                      their own cluster) and supplies vault_addr; the seed
#                      scripts only create mounts/policies/AppRole/values.
variable "vault_provider" {
  type        = string
  description = "Secret store: gcp (cloud-native Secret Manager, RECOMMENDED) | hashicorp (byo Vault via vault_addr; never launched by this package)."
  default     = "gcp"
  validation {
    condition     = contains(["gcp", "hashicorp"], var.vault_provider)
    error_message = "vault_provider must be gcp or hashicorp."
  }
}

variable "vault_addr" {
  type        = string
  description = "byo Vault address (https://...). Required when vault_provider = hashicorp."
  default     = ""
  validation {
    condition     = var.vault_addr == "" || startswith(var.vault_addr, "https://")
    error_message = "vault_addr must be an https:// URL — appserv sends AppRole credentials to it."
  }
}

variable "vault_ca_pem" {
  type        = string
  description = "CA certificate PEM for a byo Vault that serves a PRIVATE CA. Published to Secret Manager so instances trust it. Leave empty when the byo Vault has a publicly-trusted certificate (system CAs are used)."
  default     = ""
}

variable "vault_role_id" {
  type        = string
  description = "appserv AppRole role_id (from `make bootstrap`). hashicorp provider only."
  default     = ""
}

variable "vault_secret_id" {
  type        = string
  description = "appserv AppRole secret_id (short-TTL; prefer Secret Manager/wrapped in real use). hashicorp provider only."
  sensitive   = true
  default     = ""
}

variable "alarm_email" {
  type        = string
  description = "Email for alert notifications; empty disables the notification channel."
  default     = ""
}

variable "mos_version" {
  type        = string
  description = "mountOS package version for each package variable that is empty (hub_version, data_version, block_version). Each package has its own version numbers, so set those for a pinned deployment. Empty installs latest."
  default     = ""

  # The value is pasted unquoted into root shell scripts at first boot.
  validation {
    condition     = var.mos_version == "" || can(regex("^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$", var.mos_version))
    error_message = "mos_version must be empty or a package version made of letters, digits, dot, underscore and hyphen."
  }
}

variable "mos_installer_sha256" {
  type        = string
  description = "sha256 of the mountos.sh/install installer script. Boot verifies it before it runs the script. Required when mode = production."
  default     = ""

  validation {
    condition     = var.mos_installer_sha256 == "" ? var.mode != "production" : can(regex("^[0-9a-fA-F]{64}$", var.mos_installer_sha256))
    error_message = "mos_installer_sha256 must be the 64 hex digit sha256 of the installer script. It can be empty only when mode = non-production."
  }
}

variable "hub_version" {
  type        = string
  description = "mountos.hub package version. Empty uses mos_version."
  default     = ""

  # The value is pasted unquoted into root shell scripts at first boot.
  validation {
    condition     = var.hub_version == "" || can(regex("^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$", var.hub_version))
    error_message = "hub_version must be empty or a package version made of letters, digits, dot, underscore and hyphen."
  }
}

variable "data_version" {
  type        = string
  description = "Package version of mountos.meta and mountos.gc (one version for both). Empty uses mos_version."
  default     = ""

  # The value is pasted unquoted into root shell scripts at first boot.
  validation {
    condition     = var.data_version == "" || can(regex("^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$", var.data_version))
    error_message = "data_version must be empty or a package version made of letters, digits, dot, underscore and hyphen."
  }
}

variable "block_version" {
  type        = string
  description = "mountos.block package version. Empty uses mos_version."
  default     = ""

  # The value is pasted unquoted into root shell scripts at first boot.
  validation {
    condition     = var.block_version == "" || can(regex("^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$", var.block_version))
    error_message = "block_version must be empty or a package version made of letters, digits, dot, underscore and hyphen."
  }
}

variable "dns_zone_name" {
  type        = string
  description = "Existing Cloud DNS managed zone name for hub_domain. Empty skips DNS + the managed cert."
  default     = ""
}

variable "hub_certificate_id" {
  type        = string
  description = "Existing google_compute_ssl_certificate/certificate-manager cert id, used when dns_zone_name is empty."
  default     = ""
}

variable "resource_prefix" {
  type        = string
  description = "Optional resource-namespace prefix (1-11 lowercase alphanumeric/hyphen chars). Set when this GCP project already hosts another mountOS deployment, so secret paths and provisioned resource names don't collide. Must match the VAULT_RESOURCE_PREFIX env var used by every service in this deployment."
  default     = ""
  validation {
    condition     = var.resource_prefix == "" || can(regex("^[a-z0-9]([a-z0-9-]{0,9}[a-z0-9])?$", var.resource_prefix))
    error_message = "resource_prefix must be empty or 1-11 lowercase alphanumeric/hyphen characters, not starting or ending with a hyphen (kept in sync with the tighter AWS ALB/NLB 32-char name cap, even though GCP's own service-account account_id budget alone would allow 12)."
  }
}

locals {
  provision_sql = var.admin_db_mode == "provision-sql"
  hub_gcp       = var.vault_provider == "gcp"
  hub_hashicorp = var.vault_provider == "hashicorp"

  hub_mos_version   = var.hub_version != "" ? var.hub_version : var.mos_version
  data_mos_version  = var.data_version != "" ? var.data_version : var.mos_version
  block_mos_version = var.block_version != "" ? var.block_version : var.mos_version
  # GCP secret/resource root, mirrors the Go GCP secrets encoder's nameRoot().
  name_root = var.resource_prefix != "" ? "mountos-${var.resource_prefix}" : "mountos"
  # role_id syntax is [a-zA-Z0-9_.]+ only (no dashes) — used only where a dash
  # can't appear (google_project_iam_custom_role.role_id in region-iam.tf).
  name_root_camel = var.resource_prefix != "" ? title(replace(var.resource_prefix, "-", "")) : ""
  # secret: instances fetch the byo Vault's private CA from Secret Manager
  # (published by Terraform from vault_ca_pem). system: byo Vault with a
  # publicly-trusted cert — no CA fetch, no VAULT_CACERT. Unused by the gcp
  # provider.
  hub_vault_ca_source = var.vault_ca_pem != "" ? "secret" : "system"
  # No DB DSN is EVER a Terraform value in byo mode: the operator sets
  # ADMIN_DB_URL in answers.env for the seed step — Terraform neither needs nor
  # stores it. provision-sql: build the DSN from admin_db_host + the
  # mountos-admin-db-password secret (see outputs.tf).
}

# See region-variables.tf's dataserv/gcserv equivalents for the full rationale
# and the DIALECT-SENSITIVE warning (a distributed engine wants MORE, not less,
# so pinning a single-primary value here would cap it). Empty = let the binary
# size its own pool. Note appserv_count defaults to 2, so this value is held
# TWICE against the admin DB in a default deployment.
variable "appserv_db_max_open_conns" {
  type        = string
  description = "DB_MAX_OPEN_CONNS for appserv against the admin DB. Empty = let the binary size its own pool (min(max(8*vCPU,50),200), x4 if distributed)."
  default     = ""
}

# ---------- admin dashboard (mountos-admin-client), optional ----------
# Default false: no admin instance, no cost, nothing changes for existing deployments.
variable "admin_client_enabled" {
  type        = bool
  description = "true: provision a small direct-IP instance running mountos-admin-client (own static external IP + Caddy for a real cert on admin_domain). false (default): not deployed."
  default     = false
}

variable "admin_domain" {
  type        = string
  description = "Public FQDN for the admin dashboard (e.g. admin.acme.com). REQUIRED when admin_client_enabled = true. Separate domain from hub_domain, its own WebAuthn origin."
  default     = ""

  validation {
    condition     = !var.admin_client_enabled || (length(var.admin_domain) > 0 && !can(regex("(^|\\.)(example|changeme|replace|your-domain)(\\.|$)", lower(var.admin_domain))))
    error_message = "Set admin_domain to a real public FQDN when admin_client_enabled = true (placeholders like example/changeme/replace are rejected)."
  }
}

variable "admin_client_commit" {
  type        = string
  description = "Commit (40 hex digits) of mountos-admin-client that the admin instance builds. Required when admin_client_enabled = true and mode = production. Empty builds the main branch."
  default     = ""

  validation {
    condition     = var.admin_client_commit == "" ? !(var.admin_client_enabled && var.mode == "production") : can(regex("^[0-9a-f]{40}$", var.admin_client_commit))
    error_message = "admin_client_commit must be a 40 hex digit commit. It can be empty only when the admin client is disabled or mode = non-production."
  }
}

variable "admin_client_machine_type" {
  type        = string
  description = "GCE machine type for the admin-client instance (Tau T2A, arm64, to match the module's machine image)."
  default     = "t2a-standard-1"
}
