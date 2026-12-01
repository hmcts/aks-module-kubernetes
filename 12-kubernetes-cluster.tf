#--------------------------------------------------------------
# Kubernetes Cluster
#--------------------------------------------------------------

locals {
  node_resource_group = "${var.project}-${var.environment}-${var.cluster_number}-${var.service_shortname}-node-rg"
}

data "azurerm_resource_group" "genesis_rg" {
  name = "genesis-rg"
}

data "azurerm_user_assigned_identity" "aks" {
  name                = "aks-${var.environment}-mi"
  resource_group_name = data.azurerm_resource_group.genesis_rg.name
}

data "azurerm_user_assigned_identity" "kubelet_uami" {
  name                = "aks-kubelet-${var.environment}-mi"
  resource_group_name = data.azurerm_resource_group.genesis_rg.name

  count = var.kubelet_uami_enabled ? 1 : 0
}

resource "azurerm_kubernetes_cluster" "kubernetes_cluster" {
  location            = var.location
  resource_group_name = var.resource_group_name

  name = format("%s-%s-%s-%s",
    var.project,
    var.environment,
    var.cluster_number,
    var.service_shortname
  )

  node_resource_group   = local.node_resource_group
  image_cleaner_enabled = var.image_cleaner_enabled
  cost_analysis_enabled = var.cost_analysis_enabled


  oidc_issuer_enabled       = true
  workload_identity_enabled = true
  azure_policy_enabled      = var.azure_policy_enabled

  sku_tier = var.sku_tier
  node_provisioning_profile {
    mode = "Manual"
  }
  default_node_pool {
    name                         = var.enable_user_system_nodepool_split == true ? "system" : "nodepool"
    only_critical_addons_enabled = var.enable_user_system_nodepool_split == true ? true : false
    vm_size                      = var.kubernetes_cluster_agent_vm_size
    auto_scaling_enabled         = var.kubernetes_cluster_enable_auto_scaling
    max_pods                     = var.kubernetes_cluster_agent_max_pods
    os_disk_size_gb              = var.kubernetes_cluster_agent_os_disk_size
    type                         = var.kubernetes_cluster_agent_type
    vnet_subnet_id               = data.azurerm_subnet.aks.id
    max_count                    = var.kubernetes_cluster_agent_max_count
    min_count                    = var.kubernetes_cluster_agent_min_count
    os_disk_type                 = "Ephemeral"
    orchestrator_version         = var.kubernetes_cluster_version
    tags                         = var.tags
    zones                        = var.availability_zones

    upgrade_settings {
      max_surge                     = var.upgrade_max_surge
      drain_timeout_in_minutes      = var.drain_timeout_time
      node_soak_duration_in_minutes = var.node_soak_time
    }

  }

  dns_prefix = format("k8s-%s-%s-%s",
    var.project,
    var.environment,
    var.service_shortname,
  )

  identity {
    type         = "UserAssigned"
    identity_ids = [data.azurerm_user_assigned_identity.aks.id]
  }

  dynamic "kubelet_identity" {
    for_each = var.kubelet_uami_enabled != false ? [1] : []
    content {
      client_id                 = data.azurerm_user_assigned_identity.kubelet_uami[0].client_id
      object_id                 = data.azurerm_user_assigned_identity.kubelet_uami[0].principal_id
      user_assigned_identity_id = data.azurerm_user_assigned_identity.kubelet_uami[0].id
    }
  }

  dynamic "oms_agent" {
    for_each = var.oms_agent_enabled != false ? [1] : []
    content {
      log_analytics_workspace_id = var.log_workspace_id
      // Legacy auth for Log Analytics workspace has been retired.
      msi_auth_for_monitoring_enabled = true
    }
  }

  kubernetes_version = var.kubernetes_cluster_version

  linux_profile {
    admin_username = var.kubernetes_cluster_admin_username

    ssh_key {
      key_data = var.kubernetes_cluster_ssh_key
    }
  }

  network_profile {
    network_plugin    = var.kubernetes_cluster_network_plugin
    load_balancer_sku = var.kubernetes_cluster_load_balancer_sku
  }

  azure_active_directory_role_based_access_control {
    azure_rbac_enabled     = false
    admin_group_object_ids = [var.global_aks_admins_group_object_id, data.azurerm_key_vault_secret.aks_admin_group_id.value]
  }

  dynamic "key_vault_secrets_provider" {
    for_each = var.csi_driver_enabled != false ? [1] : []

    content {
      secret_rotation_enabled  = true
      secret_rotation_interval = "5m"
    }
  }

  tags = var.tags

  lifecycle {
    ignore_changes = [
      windows_profile,
      upgrade_override,
    ]
    precondition {
      // Error if enable_automatic_channel_upgrade_patch is true and the Kubernetes version includes the patch version
      condition     = var.enable_automatic_channel_upgrade_patch != true || can(regex("^1\\.\\d\\d$", var.kubernetes_cluster_version))
      error_message = "When automatic upgrades are enabled, kubernetes_cluster_version must only include major and minor versions, not the patch version e.g. 1.18 or 1.25"
    }
  }

  automatic_upgrade_channel = var.enable_automatic_channel_upgrade_patch == true ? "patch" : null
  node_os_upgrade_channel   = var.enable_node_os_channel_upgrade_nodeimage == true ? "NodeImage" : null

  dynamic "maintenance_window_node_os" {
    for_each = var.enable_node_os_channel_upgrade_nodeimage == true ? [1] : []
    content {
      frequency   = var.node_os_maintenance_window_config.frequency
      interval    = var.node_os_maintenance_window_config.interval
      duration    = var.node_os_maintenance_window_config.duration
      day_of_week = var.node_os_maintenance_window_config.frequency == "Weekly" ? var.node_os_maintenance_window_config.day_of_week : null
      start_time  = var.node_os_maintenance_window_config.start_time
      utc_offset  = var.node_os_maintenance_window_config.utc_offset
      start_date  = var.node_os_maintenance_window_config.start_date
    }
  }
}

resource "azurerm_role_assignment" "genesis_managed_identity_operator" {
  principal_id         = azurerm_kubernetes_cluster.kubernetes_cluster.kubelet_identity[0].object_id
  scope                = data.azurerm_user_assigned_identity.aks.id
  role_definition_name = "Managed Identity Operator"

  count = var.kubelet_uami_enabled ? 0 : 1
}

resource "azurerm_role_assignment" "node_infrastructure_update_scale_set" {
  principal_id = azurerm_kubernetes_cluster.kubernetes_cluster.kubelet_identity[0].object_id

  # https://github.com/hmcts/aks-module-kubernetes/pull/81
  # Semi hard-coded scope to remove dependency on getting the ID for the node resource group from the attributes
  # of the cluster resource causing role assignments to be recreated and sometimes having to be 
  # recreated manually.
  scope                = "/subscriptions/${data.azurerm_subscription.subscription.subscription_id}/resourceGroups/${local.node_resource_group}"
  role_definition_name = "Virtual Machine Contributor"
}

resource "azurerm_kubernetes_cluster_node_pool" "additional_node_pools" {
  for_each = { for np in var.additional_node_pools : np.name => np }

  name                  = each.value.name
  kubernetes_cluster_id = azurerm_kubernetes_cluster.kubernetes_cluster.id
  vm_size               = lookup(each.value, "vm_size", var.kubernetes_cluster_agent_vm_size)
  auto_scaling_enabled  = lookup(each.value, "enable_auto_scaling", var.kubernetes_cluster_enable_auto_scaling)
  mode                  = lookup(each.value, "mode", "User")
  priority              = lookup(each.value, "priority", "Regular")
  spot_max_price        = lookup(each.value, "spot_max_price", "-1")
  min_count             = each.value.min_count
  max_count             = each.value.max_count
  max_pods              = lookup(each.value, "max_pods", "30")
  os_type               = lookup(each.value, "os_type", "Linux")
  # A temporary change to set the os_sku as "AzureLinux" for the new azurelinux node pool only
  # Allowing os_sku to be set via variable for Windows node pools as well - 2019 is deprecated on AKS 1.33+
  os_sku                  = each.value.name == "azurelinux" ? try(each.value.os_sku, "AzureLinux") : each.value.name == "msnode" ? try(each.value.os_sku, null) : null
  os_disk_type            = "Ephemeral"
  eviction_policy         = each.value.name == "spotinstance" ? try(each.value.eviction_policy, "Delete") : null
  node_taints             = each.value.node_taints
  orchestrator_version    = var.kubernetes_cluster_version
  vnet_subnet_id          = data.azurerm_subnet.aks.id
  node_public_ip_enabled  = var.node_public_ip_enabled
  fips_enabled            = try(each.value.fips_enabled, var.fips_enabled)
  host_encryption_enabled = var.host_encryption_enabled
  tags                    = var.tags
  zones                   = var.availability_zones

  dynamic "upgrade_settings" {
    for_each = each.value.name != "spotinstance" ? [1] : []
    content {
      max_surge                     = var.upgrade_max_surge
      drain_timeout_in_minutes      = var.drain_timeout_time
      node_soak_duration_in_minutes = var.node_soak_time
    }
  }

  lifecycle {
    ignore_changes = [
      windows_profile,
    ]
    precondition {
      condition = (
        lookup(each.value, "os_type", "Linux") != "Windows" ||
        tonumber(split(".", var.kubernetes_cluster_version)[1]) < 37 ||
        try(each.value.os_sku, null) == "Windows2025"
      )
      error_message = "Windows node pools must set os_sku = \"Windows2025\" before the cluster can run Kubernetes 1.37 or later."
    }
  }

  dynamic "windows_profile" {
    for_each = each.value.name == "msnode" ? [1] : []
    content {
      outbound_nat_enabled = lookup(each.value, "outbound_nat_enabled", true)
    }
  }
  timeouts {
    update = "180m"
  }

}
