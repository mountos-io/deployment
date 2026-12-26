# blockserv (block data-plane) vars. Opt-in; only for local-block backends.
# Its Vault keys are seeded unconditionally by region-seed.sh; only running the
# fleet is gated by block_enable. Reuses region vars (region_cluster_id,
# region_vault_*, mos_version, mode) and hub resources (local.machine_image,
# region_public_subnet, blockserv firewall tag).

variable "block_enable" {
  type        = bool
  description = "Provision blockserv. Only needed for local-block backends."
  default     = false
}

variable "block_members" {
  type = list(object({
    block_volume_id = string
    zone_index      = number
  }))
  description = "Every blockserv instance to provision for this block storage, however many. Pairing into copysets (two members each) happens on the hub before this list is built, via registerCopyset/registerCopysetsBulk, which mints each member's block volume UUID; list every minted UUID here. zone_index selects the zone - putting a copyset's two members in different zones is advised for fault isolation, not enforced or tracked by mountOS."
  default     = []
}

variable "block_machine_type" {
  type        = string
  description = "GCE machine type for blockserv (network-optimized Tau T2A)."
  default     = "t2a-standard-8"
}

variable "block_cache_gb" {
  type        = number
  description = "Cache disk size (GiB), throughput-oriented."
  default     = 500
}

variable "block_cache_type" {
  type        = string
  description = "Cache disk type."
  default     = "pd-ssd"
  validation {
    condition     = contains(["pd-ssd", "pd-balanced", "pd-extreme"], var.block_cache_type)
    error_message = "block_cache_type must be pd-ssd, pd-balanced, or pd-extreme."
  }
}

variable "block_delete_mode" {
  type        = string
  description = "blockserv DELETE_MODE."
  default     = "secured"
  validation {
    condition     = contains(["normal", "secured", "secured-immediate"], var.block_delete_mode)
    error_message = "block_delete_mode must be normal, secured, or secured-immediate."
  }
}

variable "block_machine_image" {
  type        = string
  description = "Image (self_link) of the blockserv members. Empty uses machine_image. One of the two is required when block_enable = true: an unpinned image changes with each Debian release and then every member is replaced in one apply. For an existing mesh, set the image that the members run now."
  default     = ""
}

locals {
  block_image = var.block_machine_image != "" ? var.block_machine_image : var.machine_image

  block_own_role      = var.block_vault_role_id != ""
  block_vault_role_id = local.block_own_role ? var.block_vault_role_id : var.region_vault_role_id
  # Secret that holds the AppRole secret_id of the block nodes.
  block_secret_id_name = local.block_own_role ? "${local.name_root}-block-vault-secret-id" : local.region_vault_secret_id_name

  block_members_map = var.block_enable ? { for m in var.block_members : m.block_volume_id => m } : {}
}
