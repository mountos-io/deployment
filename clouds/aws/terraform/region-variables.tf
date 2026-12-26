# Region (dataserv + co-located gcserv) vars. Reuses hub vars (db_username,
# db_password, region, mos_version, mode) and hub resources (aws_kms_key.region,
# aws_security_group.dataserv/gcserv, data.aws_ami.al2023_arm64, aws_lb.appserv_srpc).

variable "region_cluster_id" {
  type        = string
  description = "Cluster UUID this region belongs to. Created on the HUB via the Admin SDK after the hub is up. It can stay empty only for the first apply, with dataserv_count = 0 and no block members."
  default     = ""

  validation {
    condition = can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.region_cluster_id)) || (
      var.region_cluster_id == "" && var.dataserv_count == 0 && !(var.block_enable && length(var.block_members) > 0)
    )
    error_message = "region_cluster_id must be the region cluster UUID. It can be empty only when dataserv_count = 0 and no block member is listed."
  }
}

variable "dataserv_count" {
  type        = number
  description = "Desired/min/max dataserv instances in the ASG (1 per AZ for raft quorum). Use 0 for the first apply, before the secret store is seeded and the region cluster exists."
  default     = 3

  validation {
    condition     = var.dataserv_count >= 0
    error_message = "dataserv_count must be 0 or more."
  }
}

variable "dataserv_instance_type" {
  type        = string
  description = "EC2 instance type for dataserv (arm64)."
  default     = "r7g.2xlarge"
}

variable "arena_size" {
  type        = string
  description = "METAENGINE_ARENA_SIZE unit string. Size to the metadata working set, ~5M files/GiB; prod is much larger."
  default     = "1GB"
}

# DB_MAX_OPEN_CONNS overrides for the co-located dataserv/gcserv pair. Empty
# (default) leaves them unset so the binary sizes its own pool — do NOT set
# these deployment-wide without measuring: the code's default is
# min(max(8*vCPU, 50), 200), which is right for a large node.
#
# DIALECT-SENSITIVE — these are single-primary (PostgreSQL/MySQL) numbers.
# A DISTRIBUTED engine (CockroachDB, YugabyteDB, TiDB) fronts a cluster rather
# than one primary: connections spread across nodes, idle ones cost far less,
# and the binary deliberately scales its own baseline 4x for that case
# (distributedConnScale in internal/db/connection.go). Pinning a
# single-primary value here would CAP a distributed deployment well below what
# it wants. Leave empty unless you know the target engine is a single primary
# and you have measured it.
#
# They matter on SMALL nodes, where that formula's 50-connection FLOOR does all
# the work: a 2-vCPU box computes 8*2=16 and gets floored to 50, the same pool
# a 6-vCPU box would get. dataserv and gcserv each hold their OWN pool against
# the same regional DB, so a 3-node region is 6 pools; add appserv's pool
# against the shared admin DB and a db.t4g.medium (max_connections=400, an
# AWS memory-derived default, not our setting) is at ~90% before real load.
#
# Splitting them (rather than one shared value) lets the hot metadata path keep
# the larger share while background GC takes less. gcserv's value is written to
# a SECOND env file, gcserv.env, listed after dataserv.env in its unit. It is
# deliberately NOT a systemd Environment= line: systemd.exec specifies that
# EnvironmentFile= overrides Environment= regardless of line order, so an
# Environment= override of a key dataserv.env also sets is silently discarded.
# Later EnvironmentFile= entries DO override earlier ones.
variable "dataserv_db_max_open_conns" {
  type        = string
  description = "DB_MAX_OPEN_CONNS for dataserv. Empty = let the binary size its own pool (min(max(8*vCPU,50),200))."
  default     = ""
}

variable "gcserv_db_max_open_conns" {
  type        = string
  description = "DB_MAX_OPEN_CONNS for co-located gcserv, written to gcserv.env which its unit reads after dataserv.env. Empty = gcserv INHERITS dataserv_db_max_open_conns through the shared env file, and only falls back to sizing its own pool when that is empty too. Values below DB_POOL_MIN_CONNS (2) are silently auto-upgraded by warmPoolConnections."
  default     = ""
}

variable "raft_ebs_gb" {
  type        = number
  description = "Raft data dir EBS size (GiB) at /mnt/raft. Ephemeral per instance (delete_on_termination); quorum re-syncs on replacement."
  default     = 100
}

variable "raft_ebs_iops" {
  type        = number
  description = "Provisioned IOPS for the raft EBS volume (gp3)."
  default     = 3000
}

variable "region_db_mode" {
  type        = string
  description = "Region DB provisioning mode: provision-rds | byo."
  default     = "provision-rds"
  validation {
    condition     = contains(["provision-rds", "byo"], var.region_db_mode)
    error_message = "region_db_mode must be provision-rds or byo."
  }
}

variable "region_db_username" {
  type        = string
  description = "Region RDS master username (provision-rds mode)."
  default     = "mountos"
}

variable "region_db_instance_class" {
  type        = string
  description = "Region RDS instance class (provision-rds mode)."
  default     = "db.m7g.large"
}

variable "region_db_allocated_gb" {
  type        = number
  description = "Region RDS allocated storage in GiB (provision-rds mode)."
  default     = 100
}

variable "region_db_provider_version" {
  type        = string
  description = "Region RDS engine major version (PostgreSQL; decoupled from the hub DB)."
  default     = "18"
}

# Region secret store; same model as the hub's (see variables.tf): aws =
# cloud-native Secrets Manager (RECOMMENDED; hub + region share the account's
# <name_root>/* namespace, isolated by IAM), hashicorp = byo Vault, never launched.
variable "region_vault_provider" {
  type        = string
  description = "Region secret store: aws (cloud-native Secrets Manager, RECOMMENDED) | hashicorp (byo Vault via region_vault_addr; never launched by this package)."
  default     = "aws"
  validation {
    condition     = contains(["aws", "hashicorp"], var.region_vault_provider)
    error_message = "region_vault_provider must be aws or hashicorp."
  }
}

variable "region_vault_addr" {
  type        = string
  description = "byo region Vault address (https://...). Required when region_vault_provider = hashicorp."
  default     = ""
  validation {
    condition     = var.region_vault_addr == "" || startswith(var.region_vault_addr, "https://")
    error_message = "region_vault_addr must be an https:// URL — region services send AppRole credentials to it."
  }
}

variable "region_vault_ca_pem" {
  type        = string
  description = "CA certificate PEM for a byo region Vault that serves a PRIVATE CA. Published to SSM so instances trust it. Leave empty when the byo Vault has a publicly-trusted certificate."
  default     = ""
}

variable "region_vault_role_id" {
  type        = string
  description = "dataserv AppRole role_id for the byo region Vault (from the region seed step). hashicorp provider only."
  default     = ""
}

variable "region_vault_secret_id" {
  type        = string
  description = "dataserv AppRole secret_id for the byo region Vault (short-TTL; prefer SSM/wrapped in real use). hashicorp provider only."
  sensitive   = true
  default     = ""
}

variable "region_db_password_version" {
  type        = number
  description = "Change this number to set a new region DB master password (provision-rds mode). Terraform writes the password to the database and to its Secrets Manager entry. After each change, run the region seed again and restart the data nodes: they keep the old DSN until then."
  default     = 1
}

# A separate byo Vault AppRole for block nodes, so that a block node cannot read
# what the data nodes can. Empty: block nodes use the region AppRole.
variable "block_vault_role_id" {
  type        = string
  description = "blockserv AppRole role_id for the byo region Vault (from the region seed step). hashicorp provider only. Empty: blockserv uses region_vault_role_id."
  default     = ""
}

variable "block_vault_secret_id" {
  type        = string
  description = "blockserv AppRole secret_id for the byo region Vault. Needs block_vault_role_id. hashicorp provider only."
  sensitive   = true
  default     = ""

  validation {
    condition     = var.block_vault_secret_id == "" || var.block_vault_role_id != ""
    error_message = "block_vault_secret_id needs block_vault_role_id."
  }
}

locals {
  region_provision_rds = var.region_db_mode == "provision-rds"
  region_hashicorp     = var.region_vault_provider == "hashicorp"
  # See variables.tf's hub_vault_ca_source for the ssm|system semantics.
  region_vault_ca_source = var.region_vault_ca_pem != "" ? "ssm" : "system"
  # No DB DSN is EVER a Terraform value. provision-rds: region-seed.sh builds
  # the DSN from region_db_host + region_db_secret_arn (region-rds.tf).
  # byo: the operator sets REGION_DB_URL in the region-seed environment —
  # Terraform neither needs nor stores it.
}
