# ---------- Application Gateway (client-facing hub, HTTPS re-encrypt) ----------
# App Gateway REQUIRES its own dedicated subnet (Azure constraint — cannot
# share a subnet with VMs/VMSS).
variable "appgw_subnet_cidr" {
  type    = string
  default = "10.0.1.0/24"
}

resource "azurerm_subnet" "appgw" {
  name                 = "${local.name_root}-appgw"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = [var.appgw_subnet_cidr]
}

# App Gateway's own NSG. REQUIRED rules for a v2 SKU to function at all
# (control-plane health/management traffic and LB health probes) plus the
# actual client-facing restriction — without this NSG, the appgw subnet had
# NO inbound restriction whatsoever (client_cidr was never actually applied
# to the internet-facing hub entrypoint, unlike AWS's ALB security group).
resource "azurerm_network_security_group" "appgw" {
  name                = "${local.name_root}-appgw"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
}

resource "azurerm_network_security_rule" "appgw_client_https" {
  name                        = "appgw-client-https"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.appgw.name
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefix       = var.client_cidr
  destination_address_prefix  = "*"
}

# Mandatory for Standard_v2: Azure's control plane manages/health-checks the
# gateway over this range. Without it the gateway silently fails to operate.
resource "azurerm_network_security_rule" "appgw_gateway_manager" {
  name                        = "appgw-gateway-manager"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.appgw.name
  priority                    = 110
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "65200-65535"
  source_address_prefix       = "GatewayManager"
  destination_address_prefix  = "*"
}

resource "azurerm_network_security_rule" "appgw_azure_lb" {
  name                        = "appgw-azure-lb"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.appgw.name
  priority                    = 120
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "AzureLoadBalancer"
  destination_address_prefix  = "*"
}

resource "azurerm_subnet_network_security_group_association" "appgw" {
  subnet_id                 = azurerm_subnet.appgw.id
  network_security_group_id = azurerm_network_security_group.appgw.id
}

resource "azurerm_public_ip" "appgw" {
  name                = "${local.name_root}-appgw"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = var.zones
}

# Identity the App Gateway uses to pull the HTTPS cert from Key Vault. The
# OPERATOR must grant this identity "Key Vault Certificates User" (or
# Secrets User) on whichever Key Vault holds hub_certificate_secret_id —
# Terraform cannot infer that vault's scope reliably from a bare secret id.
resource "azurerm_user_assigned_identity" "appgw" {
  name                = "${local.name_root}-appgw"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
}

resource "azurerm_application_gateway" "hub" {
  name                = "${local.name_root}-appserv"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  sku {
    name = "Standard_v2"
    tier = "Standard_v2"
  }

  autoscale_configuration {
    min_capacity = 2
    max_capacity = 10
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.appgw.id]
  }

  gateway_ip_configuration {
    name      = "appgw-ip"
    subnet_id = azurerm_subnet.appgw.id
  }

  frontend_ip_configuration {
    name                 = "frontend"
    public_ip_address_id = azurerm_public_ip.appgw.id
  }

  frontend_port {
    name = "https"
    port = 443
  }

  ssl_certificate {
    name                = "hub"
    key_vault_secret_id = var.hub_certificate_secret_id
  }

  backend_address_pool {
    name = "appserv"
  }

  # The CA of the hub server certificate (bootstrap/azure-hub-cert.sh).
  dynamic "trusted_root_certificate" {
    for_each = var.hub_backend_ca_pem != "" ? [var.hub_backend_ca_pem] : []
    content {
      name = "hub-ca"
      data = trusted_root_certificate.value
    }
  }

  # Re-encrypt: the gateway ends client TLS and connects to appserv:8443 with TLS.
  # The server certificate is for host_name and is signed by the CA above.
  backend_http_settings {
    name                           = "appserv-https"
    cookie_based_affinity          = "Disabled"
    port                           = 8443
    protocol                       = "Https"
    request_timeout                = 30
    probe_name                     = "appserv-health"
    host_name                      = var.hub_domain
    trusted_root_certificate_names = var.hub_backend_ca_pem != "" ? ["hub-ca"] : []
  }

  probe {
    name                                      = "appserv-health"
    protocol                                  = "Https"
    path                                      = "/ready"
    interval                                  = 10
    timeout                                   = 5
    unhealthy_threshold                       = 3
    pick_host_name_from_backend_http_settings = true
    match {
      status_code = ["200"]
    }
  }

  http_listener {
    name                           = "https"
    frontend_ip_configuration_name = "frontend"
    frontend_port_name             = "https"
    protocol                       = "Https"
    ssl_certificate_name           = "hub"
  }

  # The gateway writes X-Forwarded-For entries as ip:port, which appserv cannot
  # read. This rule writes addresses only.
  rewrite_rule_set {
    name = "client-ip"

    rewrite_rule {
      name          = "forwarded-for"
      rule_sequence = 100

      request_header_configuration {
        header_name  = "X-Forwarded-For"
        header_value = "{var_add_x_forwarded_for_proxy}"
      }
    }
  }

  request_routing_rule {
    name                       = "hub"
    priority                   = 100
    rule_type                  = "Basic"
    http_listener_name         = "https"
    backend_address_pool_name  = "appserv"
    backend_http_settings_name = "appserv-https"
    rewrite_rule_set_name      = "client-ip"
  }

  lifecycle {
    precondition {
      condition     = var.hub_certificate_secret_id != ""
      error_message = "Set hub_certificate_secret_id — Azure has no zero-touch managed-cert primitive; bring your own certificate via Key Vault."
    }
    precondition {
      condition     = var.hub_backend_ca_pem != ""
      error_message = "Set hub_backend_ca_pem. First create the hub Key Vault (terraform apply -target=azurerm_key_vault.hub), then run `make hub-cert` and copy the value that it prints. See the README, Quick start."
    }
  }
}

output "appgw_ip" {
  value = azurerm_public_ip.appgw.ip_address
}

# ---------- internal Standard LB (SRPC :9443, TCP passthrough) ----------
# Internal: the SRPC control plane must not be internet-facing. Region services
# reach it from inside the VNet.
resource "azurerm_lb" "appserv_srpc" {
  name                = "${local.name_root}-appserv-srpc"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "Standard"

  frontend_ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.private.id
    private_ip_address_allocation = "Static"
    private_ip_address            = cidrhost(var.vnet_cidr_private, 10)
  }
}

resource "azurerm_lb_backend_address_pool" "appserv_srpc" {
  name            = "appserv"
  loadbalancer_id = azurerm_lb.appserv_srpc.id
}

# Probe traffic originates from 168.63.129.16 (service tag AzureLoadBalancer).
# The VirtualNetwork tag also holds that address, so firewall.tf allows it above
# the deny rule for the VNet.
resource "azurerm_lb_probe" "appserv_health" {
  name                = "appserv-srpc"
  loadbalancer_id     = azurerm_lb.appserv_srpc.id
  protocol            = "Tcp"
  port                = 9443
  interval_in_seconds = 10
  number_of_probes    = 3
}

resource "azurerm_lb_rule" "appserv_srpc" {
  name                           = "srpc"
  loadbalancer_id                = azurerm_lb.appserv_srpc.id
  protocol                       = "Tcp"
  frontend_port                  = 9443
  backend_port                   = 9443
  frontend_ip_configuration_name = "internal"
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.appserv_srpc.id]
  probe_id                       = azurerm_lb_probe.appserv_health.id
}

output "srpc_lb_ip" {
  value = azurerm_lb.appserv_srpc.frontend_ip_configuration[0].private_ip_address
}
