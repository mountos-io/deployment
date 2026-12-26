# dataserv fleet (+ co-located gcserv). Registers with the hub over SRPC at the
# hub internal LB; reads its config from the region secret store at boot.
# PUBLIC subnet: dataserv advertises a public IPv4 (see region-cloud-init).

resource "google_compute_instance_template" "dataserv" {
  name_prefix  = "${local.name_root}-dataserv-"
  machine_type = var.dataserv_machine_type
  # gcserv runs on every data node.
  tags = ["mountos-dataserv", "mountos-gcserv"]

  disk {
    source_image = local.machine_image
    auto_delete  = true
    boot         = true
  }

  # Raft data disk. auto_delete: ephemeral per instance (delete_on_termination
  # equivalent) — a replaced node rejoins quorum and re-syncs from peers; raft
  # state is NOT migrated across replacements.
  disk {
    auto_delete  = true
    boot         = false
    disk_type    = "pd-ssd"
    disk_size_gb = var.raft_disk_gb
    device_name  = "raft"
  }

  network_interface {
    subnetwork = local.region_public_subnet.id
    access_config {} # external IP: dataserv advertises a public IPv4
  }

  service_account {
    email = google_service_account.dataserv.email
    # cloud-platform: see compute.tf's appserv service_account comment.
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    startup-script = templatefile("${path.module}/region-cloud-init.dataserv.sh.tftpl", {
      vault_provider             = var.region_vault_provider
      vault_addr                 = var.region_vault_addr
      vault_role_id              = var.region_vault_role_id
      vault_ca_source            = local.region_vault_ca_source
      project_id                 = var.project_id
      region_vault_ca_secret     = local.region_vault_ca_secret_name
      region_secret_id_secret    = local.region_vault_secret_id_name
      region_cluster_id          = var.region_cluster_id
      srpc_addr                  = "${google_compute_forwarding_rule.appserv_srpc.ip_address}:9443"
      arena_size                 = var.arena_size
      mos_version                = local.data_mos_version
      mode                       = var.mode
      mos_installer_sha256       = var.mos_installer_sha256
      resource_prefix            = var.resource_prefix
      dataserv_db_max_open_conns = var.dataserv_db_max_open_conns
      gcserv_db_max_open_conns   = var.gcserv_db_max_open_conns
    })
    block-project-ssh-keys   = "true"
    enable-oslogin           = "TRUE"
    disable-legacy-endpoints = "true"
  }

  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = !local.region_hashicorp || var.region_vault_addr != ""
      error_message = "region_vault_provider = hashicorp requires region_vault_addr (the https address of your byo region Vault; this package never launches one)."
    }
    precondition {
      condition     = local.region_hashicorp || (var.region_vault_addr == "" && var.region_vault_ca_pem == "" && var.region_vault_role_id == "")
      error_message = "region_vault_addr/region_vault_ca_pem/region_vault_role_id are only for region_vault_provider = hashicorp — the gcp provider uses Secret Manager with instance service accounts."
    }
  }
}

# health_check_type: dataserv is not behind the hub LBs, so a simple
# auto-healing health check keyed on the client port is enough. Raft quorum
# forms via the 6465 peer firewall rule; instances discover peers via hub
# registration.
resource "google_compute_health_check" "dataserv" {
  name = "${local.name_root}-dataserv"
  tcp_health_check {
    port = 6464
  }
  healthy_threshold   = 2
  unhealthy_threshold = 3
  check_interval_sec  = 10
  timeout_sec         = 5
}

resource "google_compute_region_instance_group_manager" "dataserv" {
  name               = "${local.name_root}-dataserv"
  region             = var.region
  base_instance_name = "${local.name_root}-dataserv"
  target_size        = var.dataserv_count

  version {
    instance_template = google_compute_instance_template.dataserv.id
  }

  distribution_policy_zones = local.zones

  auto_healing_policies {
    health_check      = google_compute_health_check.dataserv.id
    initial_delay_sec = 300
  }

  # The group does not roll by itself: a new template waits until the operator
  # replaces the instances one at a time (`gcloud compute instance-groups
  # managed update-instances`, then about 6 minutes before the next one). The
  # raft leader removes a dead voter only after about 3 minutes, and an open
  # port does not show that a new node has joined, so an automatic roll can
  # lose the quorum.
  update_policy {
    type                  = "OPPORTUNISTIC"
    minimal_action        = "REPLACE"
    max_surge_fixed       = 0
    max_unavailable_fixed = length(local.zones)
  }

  # IAM member bindings are eventually consistent; submit the grants before the
  # fleet boots so ExecStartPre / SDK reads aren't racing a cold 403.
  depends_on = [
    google_secret_manager_secret_version.region_vault_secret_id,
    google_secret_manager_secret_iam_member.region_secret_id_reader,
    google_secret_manager_secret_iam_member.region_vault_ca_reader,
    google_secret_manager_secret_iam_member.dataserv_own_reader,
    google_secret_manager_secret_iam_member.dataserv_gcserv_reader,
    google_secret_manager_secret_iam_member.dataserv_verifiers_reader,
    google_secret_manager_secret_iam_member.dataserv_api_master_reader,
    google_secret_manager_secret_iam_member.dataserv_api_master_writer,
    google_project_iam_member.dataserv_secret_creator,
    google_project_iam_member.dataserv_dynamic_writer,
    google_project_iam_member.dataserv_secret_viewer,
  ]
}
