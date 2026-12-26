# Region DB (mountos_data). Provisioned only when region_db_mode = provision-rds.
# Separate from the hub admin DB per mountOS topology.
resource "aws_db_subnet_group" "region" {
  count      = local.region_provision_rds ? 1 : 0
  name       = "${local.name_root}-region"
  subnet_ids = local.region_subnets[*].id
  tags       = { Name = "${local.name_root}-region" }
}

resource "aws_security_group" "region_rds" {
  count       = local.region_provision_rds ? 1 : 0
  name        = "${local.name_root}-region-rds"
  description = "region RDS: postgres from dataserv only"
  vpc_id      = local.region_vpc_id
  tags        = { Name = "${local.name_root}-region-rds" }
}

resource "aws_vpc_security_group_ingress_rule" "region_rds_from_dataserv" {
  count                        = local.region_provision_rds ? 1 : 0
  security_group_id            = aws_security_group.region_rds[0].id
  referenced_security_group_id = aws_security_group.dataserv.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  description                  = "postgres from dataserv"
}

resource "aws_vpc_security_group_egress_rule" "region_rds_all" {
  count             = local.region_provision_rds ? 1 : 0
  security_group_id = aws_security_group.region_rds[0].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# Fresh per-apply-lifecycle suffix (see rds.tf's admin resource for why).
resource "random_id" "region_final_snapshot" {
  count       = local.region_provision_rds ? 1 : 0
  byte_length = 4
}

# Server-side TLS enforcement (see rds.tf's admin parameter group for why).
resource "aws_db_parameter_group" "region" {
  count  = local.region_provision_rds ? 1 : 0
  name   = "${local.name_root}-region"
  family = "postgres${var.region_db_provider_version}"

  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }
}

# Same model as the admin DB password (rds.tf): never managed by RDS, never in
# tfstate, written only when region_db_password_version changes. region-seed.sh
# reads the secret through the region_db_secret_arn output.
ephemeral "random_password" "region_db" {
  count   = local.region_provision_rds ? 1 : 0
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "region_db_password" {
  count = local.region_provision_rds ? 1 : 0
  name  = "${local.name_root}-region-db-password"
  tags  = { Name = "${local.name_root}-region-db-password" }
}

resource "aws_secretsmanager_secret_version" "region_db_password" {
  count                    = local.region_provision_rds ? 1 : 0
  secret_id                = aws_secretsmanager_secret.region_db_password[0].id
  secret_string_wo         = jsonencode({ password = ephemeral.random_password.region_db[0].result })
  secret_string_wo_version = var.region_db_password_version
}

resource "aws_db_instance" "region" {
  count                      = local.region_provision_rds ? 1 : 0
  identifier                 = "${local.name_root}-region"
  engine                     = "postgres"
  engine_version             = var.region_db_provider_version
  instance_class             = var.region_db_instance_class
  allocated_storage          = var.region_db_allocated_gb
  db_name                    = "mountos_data"
  username                   = var.region_db_username
  db_subnet_group_name       = aws_db_subnet_group.region[0].name
  vpc_security_group_ids     = [aws_security_group.region_rds[0].id]
  parameter_group_name       = aws_db_parameter_group.region[0].name
  storage_encrypted          = true
  skip_final_snapshot        = var.mode != "production"
  final_snapshot_identifier  = "${local.name_root}-region-final-${random_id.region_final_snapshot[0].hex}"
  deletion_protection        = var.mode == "production"
  backup_retention_period    = 14
  copy_tags_to_snapshot      = true
  auto_minor_version_upgrade = false
  max_allocated_storage      = var.region_db_allocated_gb * 4
  multi_az                   = var.mode == "production"
  tags                       = { Name = "${local.name_root}-region" }

  password_wo         = ephemeral.random_password.region_db[0].result
  password_wo_version = var.region_db_password_version

  # No prevent_destroy: see rds.tf's admin resource for why.
}
