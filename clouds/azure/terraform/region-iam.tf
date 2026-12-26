# One managed identity per region service (dataserv/gcserv co-located,
# blockserv) — blast-radius isolation, matching the AWS module's per-service
# IAM role even where services share a security group/tag.
#
# hashicorp provider: role assignments are scoped to the individual secret
# paths, not the vault (Azure RBAC supports scoping to
# "<vault-id>/secrets/<name>" even before that secret exists - resolved at
# access time, not assignment-creation time). All services read the same
# region Key Vault CA. blockserv reads the secret_id of its own AppRole when
# block_vault_role_id is set, else the region one. The actual
# service secrets live in the byo Vault behind its own AppRole ACLs.
#
# azure provider: the region Key Vault IS the store. dataserv/gcserv own
# dynamic per-volume credential names (mountos--s3creds--*,
# mountos--volcreds--*) plus mountos--api-master rotation, and a service reads
# exactly ONE store (VAULT_AZURE_URL) — Azure RBAC cannot scope to a name
# pattern, so per-secret grants cannot carry the matrix. dataserv gets a
# vault-scoped Secrets Officer and the read-only workers a vault-scoped
# Secrets User instead. That is WIDER than the AWS/GCP matrix, and the full
# honest extent is: workers can read every static region secret, including
# mountos--api-master, dataserv/gcserv's service SIGNING keys, and their
# DB_URL (the mountos_data DSN with password) — a compromised worker node
# therefore escalates to region-DB access on Azure where AWS/GCP would deny
# it. Accepted as a documented Azure RBAC limitation because the region vault
# holds ONLY region-scoped material: the cross-scope rules still hold —
# mountos--appserv lives in the hub vault (region identities have no grants
# there) and both provision-pg raw DB passwords live in the hub vault too
# (rds.tf, region-rds.tf). Tightening option if runtime validation shows the
# workers never read s3creds/volcreds directly: replace their vault-scoped
# Secrets User with per-secret grants on own-config + service-verifiers.
locals {
  region_ca_secret_scope        = "${azurerm_key_vault.region.id}/secrets/${local.name_root}-region-vault-ca"
  region_secret_id_secret_scope = "${azurerm_key_vault.region.id}/secrets/${local.name_root}-region-vault-secret-id"
  region_azure_store            = var.region_vault_provider == "azure"
}

resource "azurerm_user_assigned_identity" "dataserv" {
  name                = "${local.name_root}-dataserv"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
}

resource "azurerm_role_assignment" "dataserv_ca_reader" {
  count                = local.region_hashicorp ? 1 : 0
  scope                = local.region_ca_secret_scope
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.dataserv.principal_id
}

resource "azurerm_role_assignment" "dataserv_secret_id_reader" {
  count                = local.region_hashicorp ? 1 : 0
  scope                = local.region_secret_id_secret_scope
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.dataserv.principal_id
}

# azure provider: read own configs/verifiers/api-master + full CRUD on the
# dynamic s3creds/volcreds names and api-master rotation (gcserv).
resource "azurerm_role_assignment" "dataserv_secretstore" {
  count                = local.region_azure_store ? 1 : 0
  scope                = azurerm_key_vault.region.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = azurerm_user_assigned_identity.dataserv.principal_id
}

resource "azurerm_user_assigned_identity" "blockserv" {
  count               = var.block_enable ? 1 : 0
  name                = "${local.name_root}-blockserv"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
}

resource "azurerm_role_assignment" "blockserv_ca_reader" {
  count                = var.block_enable && local.region_hashicorp ? 1 : 0
  scope                = local.region_ca_secret_scope
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.blockserv[0].principal_id
}

resource "azurerm_role_assignment" "blockserv_secret_id_reader" {
  count                = var.block_enable && local.region_hashicorp ? 1 : 0
  scope                = "${azurerm_key_vault.region.id}/secrets/${local.block_secret_id_name}"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.blockserv[0].principal_id
}

resource "azurerm_role_assignment" "blockserv_secretstore" {
  count                = var.block_enable && local.region_azure_store ? 1 : 0
  scope                = azurerm_key_vault.region.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.blockserv[0].principal_id
}

# Azure ONLY: dataserv must read its own instance-level public IP from ARM at
# boot, because no metadata path exposes it.
#
# The instance-metadata publicIpAddress leaf only ever served BASIC SKU public
# IPs, and Basic SKU reached end of life in September 2025, so it is empty on
# every current deployment. The Load Balancer Metadata API does report an
# instance's own address, but returns 404 unless the VM sits behind a standard
# load balancer, and dataserv deliberately has none: clients are handed
# per-node addresses by discovery and dial the node that owns their data, so a
# load balancer in front of it would defeat owner routing. The addresses come
# from a public IP prefix, so they are not known at apply time either.
#
# Reader on the resource group is the narrowest built-in role that lets the
# instance resolve its own NIC and public IP. It grants no write and no data
# access. The token is issued by IMDS against this user-assigned identity, so
# no credential is stored on the instance.
#
# AWS and GCP need none of this: both serve the instance's public IP straight
# from their metadata service.
resource "azurerm_role_assignment" "dataserv_self_reader" {
  scope                = azurerm_resource_group.main.id
  role_definition_name = "Reader"
  principal_id         = azurerm_user_assigned_identity.dataserv.principal_id
}
