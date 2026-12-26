# This file is the ASG+ALB+NLB path — skipped entirely when var.appserv_direct_ip = true
# (see appserv-direct.tf for that path instead).
resource "aws_launch_template" "appserv" {
  count         = var.appserv_direct_ip ? 0 : 1
  name_prefix   = "${local.name_root}-appserv-"
  image_id      = local.ami
  instance_type = var.appserv_instance_type

  iam_instance_profile {
    name = aws_iam_instance_profile.appserv.name
  }

  vpc_security_group_ids = [aws_security_group.appserv.id]

  metadata_options {
    http_tokens                 = "required"
    http_endpoint               = "enabled"
    http_put_response_hop_limit = 1
  }

  user_data = base64encode(templatefile("${path.module}/cloud-init.appserv.sh.tftpl", {
    vault_provider       = var.vault_provider
    vault_addr           = var.vault_addr
    vault_role_id        = var.vault_role_id
    vault_ca_source      = local.hub_vault_ca_source
    region               = var.region
    name_root            = local.name_root
    resource_prefix      = var.resource_prefix
    mos_version          = local.hub_mos_version
    mos_installer_sha256 = var.mos_installer_sha256
    mode                 = var.mode

    appserv_db_max_open_conns = var.appserv_db_max_open_conns
    # The ALB nodes sit in the public subnets.
    trusted_proxy_cidrs = join(",", aws_subnet.public[*].cidr_block)
  }))

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${local.name_root}-appserv" }
  }

  tags = { Name = "${local.name_root}-appserv" }

  lifecycle {
    precondition {
      condition     = !local.hub_hashicorp || var.vault_addr != ""
      error_message = "vault_provider = hashicorp requires vault_addr (the https address of your byo Vault; this package never launches one)."
    }
    precondition {
      condition     = local.hub_hashicorp || (var.vault_addr == "" && var.vault_ca_pem == "" && var.vault_role_id == "" && var.vault_secret_id == "")
      error_message = "vault_addr/vault_ca_pem/vault_role_id/vault_secret_id are only for vault_provider = hashicorp — the aws provider uses Secrets Manager with instance roles."
    }
  }
}

resource "aws_autoscaling_group" "appserv" {
  count               = var.appserv_direct_ip ? 0 : 1
  name_prefix         = "${local.name_root}-appserv-"
  desired_capacity    = var.appserv_count
  min_size            = var.appserv_count
  max_size            = var.appserv_count
  vpc_zone_identifier = aws_subnet.private[*].id
  # EC2, not ELB: the ALB check (/ready) fails while the database is down, and a
  # new node does not repair a database.
  health_check_type = "EC2"

  enabled_metrics = ["GroupInServiceInstances"]

  target_group_arns = [
    aws_lb_target_group.appserv_http[0].arn,
    aws_lb_target_group.appserv_srpc[0].arn,
  ]

  launch_template {
    id      = aws_launch_template.appserv[0].id
    version = aws_launch_template.appserv[0].latest_version
  }

  # SSM param must exist before instances launch and fetch the secret_id.
  depends_on = [aws_ssm_parameter.appserv_secret_id]

  # A launch template change rolls the fleet, not only new instances.
  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
      instance_warmup        = 300
    }
  }

  tag {
    key                 = "Name"
    value               = "${local.name_root}-appserv"
    propagate_at_launch = true
  }

  lifecycle {
    create_before_destroy = true
  }
}
