# Per-service security groups, derived from the authoritative port map.
# Three tiers: client-facing (open to client_cidr), intra-cluster (peer SG only), never-exposed
# (pprof 6060-6160 = loopback; HTTP metrics 8080/METRICS_PORT = monitoring only — not opened here).
#
# IMPORTANT: blockserv otherwise picks a DYNAMIC SRPC port (ephemeral :0),
# which cannot be firewalled. Deploy MUST set PORT_RANGE on that service to exactly the range below
# so appserv -> service SRPC is allowed by the security group.

# Client-facing ports are INTERNET-FACING BY DESIGN and default to 0.0.0.0/0.
# These are the surfaces real users reach from arbitrary networks:
#   appserv 443    clients call /api/v1/discover/meta from anywhere
#   dataserv 6464  clients mount from anywhere
#   blockserv 9100 client byte-plane, same
#   admin 443      operators work from different machines
# Access control for all of them is at the APPLICATION layer, not the network:
# Noise + per-volume access keys on the data path, signed JWT on the Admin
# API, token auth on the dashboard. A source-IP allowlist adds no real
# protection there — it only breaks legitimate clients, and on a dynamic
# residential IP it silently locks the operator out (every request hangs with
# no error, since the SG drops rather than rejects).
#
# Narrowing it is still supported for a private/single-tenant deployment that
# genuinely fronts these with a VPN or fixed office range — set it explicitly
# in that case. Do NOT narrow it on a deployment serving real clients.
variable "client_cidr" {
  description = "CIDR allowed to reach client-facing ports (appserv 443, dataserv 6464, blockserv 9100) and the admin dashboard. Defaults to 0.0.0.0/0: these are internet-facing by design and authenticated at the application layer. Narrow only for a private deployment fronted by a VPN/fixed range."
  type        = string
  default     = "0.0.0.0/0"
}

locals {
  srpc_range_from = 9500
  srpc_range_to   = 9600 # set PORT_RANGE=9500-9600 on blockserv

  # Subnets of the hub nodes: public[0] in direct mode, else the private ones.
  appserv_subnet_cidrs = var.appserv_direct_ip ? slice(local.public_cidrs, 0, 1) : local.private_cidrs
}

# ---------- security group shells (rules attached separately to avoid cross-SG cycles) ----------
resource "aws_security_group" "appserv" {
  name        = "${local.name_root}-appserv"
  description = "HUB appserv: public HTTPS + SRPC registration"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${local.name_root}-appserv" }
}

resource "aws_security_group" "dataserv" {
  name        = "${local.name_root}-dataserv"
  description = "dataserv: client data + raft + SRPC"
  vpc_id      = local.region_vpc_id
  tags        = { Name = "${local.name_root}-dataserv" }
}

resource "aws_security_group" "gcserv" {
  name        = "${local.name_root}-gcserv"
  description = "gcserv: SRPC from HUB (standalone only)"
  vpc_id      = local.region_vpc_id
  tags        = { Name = "${local.name_root}-gcserv" }
}

resource "aws_security_group" "blockserv" {
  name        = "${local.name_root}-blockserv"
  description = "blockserv: client block + peer + SRPC"
  vpc_id      = local.region_vpc_id
  tags        = { Name = "${local.name_root}-blockserv" }
}

# ---------- egress: allow all, every group ----------
resource "aws_vpc_security_group_egress_rule" "appserv_all" {
  security_group_id = aws_security_group.appserv.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
resource "aws_vpc_security_group_egress_rule" "dataserv_all" {
  security_group_id = aws_security_group.dataserv.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
resource "aws_vpc_security_group_egress_rule" "gcserv_all" {
  security_group_id = aws_security_group.gcserv.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
resource "aws_vpc_security_group_egress_rule" "blockserv_all" {
  security_group_id = aws_security_group.blockserv.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
# ---------- appserv ingress ----------
# (Clients terminate at the ALB on 443 — see lb.tf. The instances themselves
# listen only on 8443 (from the ALB) and 9443 (SRPC), so no 443 rule here.)
# SRPC 9443 (FIXED): region services register/heartbeat. In HA this sits behind an NLB TCP passthrough.
# shared mode (default): SG-to-SG references, only valid within one VPC.
resource "aws_vpc_security_group_ingress_rule" "appserv_srpc_from_dataserv" {
  count                        = local.region_dedicated_vpc ? 0 : 1
  security_group_id            = aws_security_group.appserv.id
  referenced_security_group_id = aws_security_group.dataserv.id
  from_port                    = 9443
  to_port                      = 9443
  ip_protocol                  = "tcp"
  description                  = "SRPC registration from dataserv"
}
resource "aws_vpc_security_group_ingress_rule" "appserv_srpc_from_gcserv" {
  count                        = local.region_dedicated_vpc ? 0 : 1
  security_group_id            = aws_security_group.appserv.id
  referenced_security_group_id = aws_security_group.gcserv.id
  from_port                    = 9443
  to_port                      = 9443
  ip_protocol                  = "tcp"
  description                  = "SRPC registration from gcserv"
}
resource "aws_vpc_security_group_ingress_rule" "appserv_srpc_from_blockserv" {
  count                        = local.region_dedicated_vpc ? 0 : 1
  security_group_id            = aws_security_group.appserv.id
  referenced_security_group_id = aws_security_group.blockserv.id
  from_port                    = 9443
  to_port                      = 9443
  ip_protocol                  = "tcp"
  description                  = "SRPC registration from blockserv"
}

# A blockserv outside this VPC (for example on Azure or GCP) registers over the
# public path, so each member's public address needs its own SRPC rule.
resource "aws_vpc_security_group_ingress_rule" "appserv_srpc_from_external_block" {
  for_each          = toset(var.external_block_cidrs)
  security_group_id = aws_security_group.appserv.id
  cidr_ipv4         = each.value
  from_port         = 9443
  to_port           = 9443
  ip_protocol       = "tcp"
  description       = "SRPC registration from a cross-cloud blockserv"
}
# dedicated mode: one CIDR-based rule covers all region services (same
# port), since SG references don't work across the peered VPC boundary.
resource "aws_vpc_security_group_ingress_rule" "appserv_srpc_from_region_cidr" {
  count             = local.region_dedicated_vpc ? length(local.region_public_cidrs) : 0
  security_group_id = aws_security_group.appserv.id
  cidr_ipv4         = local.region_public_cidrs[count.index]
  from_port         = 9443
  to_port           = 9443
  ip_protocol       = "tcp"
  description       = "SRPC registration from the region node subnets (dedicated mode)"
}
# NLB health checks reach instance targets from the NLB nodes' OWN private IPs
# (not the client's), so the SG-to-SG rules above never match them — without
# this rule every SRPC target stays permanently unhealthy. SRPC itself is
# Noise-authenticated. The NLB nodes sit in the public subnets.
resource "aws_vpc_security_group_ingress_rule" "appserv_srpc_healthcheck" {
  count             = length(local.public_cidrs)
  security_group_id = aws_security_group.appserv.id
  cidr_ipv4         = local.public_cidrs[count.index]
  from_port         = 9443
  to_port           = 9443
  ip_protocol       = "tcp"
  description       = "SRPC health checks from the NLB nodes"
}

# ---------- dataserv ingress ----------
resource "aws_vpc_security_group_ingress_rule" "dataserv_client" {
  security_group_id = aws_security_group.dataserv.id
  cidr_ipv4         = var.client_cidr
  from_port         = 6464
  to_port           = 6464
  ip_protocol       = "tcp"
  description       = "client metadata (mfuse), Noise"
}
resource "aws_vpc_security_group_ingress_rule" "dataserv_raft_self" {
  security_group_id            = aws_security_group.dataserv.id
  referenced_security_group_id = aws_security_group.dataserv.id
  from_port                    = 6465
  to_port                      = 6465
  ip_protocol                  = "tcp"
  description                  = "raft peers (quorum), Noise"
}
# The raft JOIN handshake is separate from the raft data plane above: a joining
# node dials an existing peer's SRPC/RPC port (6466), not the raft port (6465),
# to ask for admission. Without this, a fresh node self-bootstraps alone and
# every other node retries "no peer accepted join request" forever — a
# permanent single-node quorum. Self-referential like the 6465 rule, so it
# holds in both shared and dedicated region-VPC modes (same SG either way);
# the appserv-sourced 6466 rule below is a different source, not a substitute.
resource "aws_vpc_security_group_ingress_rule" "dataserv_rpc_self" {
  security_group_id            = aws_security_group.dataserv.id
  referenced_security_group_id = aws_security_group.dataserv.id
  from_port                    = 6466
  to_port                      = 6466
  ip_protocol                  = "tcp"
  description                  = "raft join handshake between dataserv peers"
}
resource "aws_vpc_security_group_ingress_rule" "dataserv_srpc_from_appserv" {
  count                        = local.region_dedicated_vpc ? 0 : 1
  security_group_id            = aws_security_group.dataserv.id
  referenced_security_group_id = aws_security_group.appserv.id
  from_port                    = 6466
  to_port                      = 6466
  ip_protocol                  = "tcp"
  description                  = "SRPC from HUB (vault refresh, volume ops)"
}
resource "aws_vpc_security_group_ingress_rule" "dataserv_srpc_from_appserv_cidr" {
  count             = local.region_dedicated_vpc ? length(local.appserv_subnet_cidrs) : 0
  security_group_id = aws_security_group.dataserv.id
  cidr_ipv4         = local.appserv_subnet_cidrs[count.index]
  from_port         = 6466
  to_port           = 6466
  ip_protocol       = "tcp"
  description       = "SRPC from HUB VPC (dedicated mode, vault refresh, volume ops)"
}

# ---------- gcserv ingress ----------
# region-compute.tf attaches the gcserv SG to the dataserv instances, so port
# 8081 below is the port the co-located unit must actually bind. That is why gcserv.env pins
# RPC_PORT=8081 rather than letting it derive from the overridden PORT.
# Removing that SG attachment breaks hub -> gcserv RPC.
resource "aws_vpc_security_group_ingress_rule" "gcserv_srpc_from_appserv" {
  count                        = local.region_dedicated_vpc ? 0 : 1
  security_group_id            = aws_security_group.gcserv.id
  referenced_security_group_id = aws_security_group.appserv.id
  from_port                    = 8081
  to_port                      = 8081
  ip_protocol                  = "tcp"
  description                  = "SRPC from HUB"
}
resource "aws_vpc_security_group_ingress_rule" "gcserv_srpc_from_appserv_cidr" {
  count             = local.region_dedicated_vpc ? length(local.appserv_subnet_cidrs) : 0
  security_group_id = aws_security_group.gcserv.id
  cidr_ipv4         = local.appserv_subnet_cidrs[count.index]
  from_port         = 8081
  to_port           = 8081
  ip_protocol       = "tcp"
  description       = "SRPC from HUB VPC (dedicated mode)"
}

# ---------- blockserv ingress ----------
resource "aws_vpc_security_group_ingress_rule" "blockserv_client" {
  security_group_id = aws_security_group.blockserv.id
  cidr_ipv4         = var.client_cidr
  from_port         = 9100
  to_port           = 9100
  ip_protocol       = "tcp"
  description       = "client block I/O, Noise"
}
# Peer 9101: self-referencing rule lets any two blockserv instances in this
# security group reach each other, so a copyset's two members can always
# peer-sync.
resource "aws_vpc_security_group_ingress_rule" "blockserv_peer_self" {
  security_group_id            = aws_security_group.blockserv.id
  referenced_security_group_id = aws_security_group.blockserv.id
  from_port                    = 9101
  to_port                      = 9101
  ip_protocol                  = "tcp"
  description                  = "blockserv peer replication"
}
# UDP/FEC block transport. Blockserv always listens on both UDP ports. Clients
# use TCP by default and UDP for far servers or when MOUNTOS_PREFER_UDP_OVER_TCP
# is set. Mirrors the TCP pair above: client plane on 9102/udp is public like
# 9100/tcp, peer plane on 9103/udp is self-referencing like 9101/tcp. Without
# these, UDP datagrams are dropped and every call silently falls back to TCP.
resource "aws_vpc_security_group_ingress_rule" "blockserv_client_udp" {
  security_group_id = aws_security_group.blockserv.id
  cidr_ipv4         = var.client_cidr
  from_port         = 9102
  to_port           = 9102
  ip_protocol       = "udp"
  description       = "client block I/O, UDP/FEC transport"
}
resource "aws_vpc_security_group_ingress_rule" "blockserv_peer_self_udp" {
  security_group_id            = aws_security_group.blockserv.id
  referenced_security_group_id = aws_security_group.blockserv.id
  from_port                    = 9103
  to_port                      = 9103
  ip_protocol                  = "udp"
  description                  = "blockserv peer replication, UDP/FEC transport"
}
# gcserv runs on the data nodes and calls the block data ports for block reclaim
# and vm_disk packing, also when client_cidr is narrow. The rules match calls to
# private addresses.
resource "aws_vpc_security_group_ingress_rule" "blockserv_data_from_dataserv" {
  security_group_id            = aws_security_group.blockserv.id
  referenced_security_group_id = aws_security_group.dataserv.id
  from_port                    = 9100
  to_port                      = 9100
  ip_protocol                  = "tcp"
  description                  = "block I/O from dataserv and gcserv"
}
resource "aws_vpc_security_group_ingress_rule" "blockserv_data_from_dataserv_udp" {
  security_group_id            = aws_security_group.blockserv.id
  referenced_security_group_id = aws_security_group.dataserv.id
  from_port                    = 9102
  to_port                      = 9102
  ip_protocol                  = "udp"
  description                  = "block I/O from dataserv and gcserv, UDP/FEC transport"
}
resource "aws_vpc_security_group_ingress_rule" "blockserv_srpc_from_appserv" {
  count                        = local.region_dedicated_vpc ? 0 : 1
  security_group_id            = aws_security_group.blockserv.id
  referenced_security_group_id = aws_security_group.appserv.id
  from_port                    = local.srpc_range_from
  to_port                      = local.srpc_range_to
  ip_protocol                  = "tcp"
  description                  = "SRPC from HUB (PORT_RANGE must be pinned to this range)"
}
resource "aws_vpc_security_group_ingress_rule" "blockserv_srpc_from_appserv_cidr" {
  count             = local.region_dedicated_vpc ? length(local.appserv_subnet_cidrs) : 0
  security_group_id = aws_security_group.blockserv.id
  cidr_ipv4         = local.appserv_subnet_cidrs[count.index]
  from_port         = local.srpc_range_from
  to_port           = local.srpc_range_to
  ip_protocol       = "tcp"
  description       = "SRPC from HUB VPC (dedicated mode; PORT_RANGE must be pinned to this range)"
}

output "security_group_ids" {
  value = {
    appserv   = aws_security_group.appserv.id
    dataserv  = aws_security_group.dataserv.id
    gcserv    = aws_security_group.gcserv.id
    blockserv = aws_security_group.blockserv.id
  }
}
