resource "talos_machine_secrets" "this" {
  talos_version = "v1.12.0"
}

resource "random_uuid" "nodes" {
  for_each = toset(keys({ for name, node in var.nodes : name => node if node.generate_uuid }))
}

resource "talos_image_factory_schematic" "this" {
  for_each = var.nodes
  schematic = yamlencode(
    {
      customization = {
        meta = can(random_uuid.nodes[each.key]) ? [
          {
            key : 15, // 0x0f: the SystemInformation UUID
            value : random_uuid.nodes[each.key].id,
          }
        ] : null
        extraKernelArgs = concat(
          [
            "sysctl.net.ipv6.conf.default.stable_secret=${var.stable_secret}",
          ],
          each.value.kernel_args,
        )
        systemExtensions = {
          officialExtensions = concat([
            "siderolabs/intel-ucode",
            "siderolabs/tailscale",
            ],
            each.value.extensions,
          ),
        }
      }
    }
  )
}

data "talos_image_factory_urls" "this" {
  for_each      = talos_image_factory_schematic.this
  talos_version = var.talos_version
  schematic_id  = each.value.id
  platform      = "metal"
}

locals {
  image_uri = {
    for node, schematic in talos_image_factory_schematic.this
    : node => "factory.talos.dev/installer-secureboot/${schematic.id}:${var.talos_version}"
  }
  tailscale_cidrs = [
    "100.64.0.0/10",
    "fd7a:115c:a1e0::/64",
  ]
}

locals {
  // shared between both but we can't get rid of the each references
  common_patches_by_node = {
    for name, node in var.nodes
    : name => [
      templatefile(
        "${path.module}/files/base.yaml.tmpl",
        {
          dns_loadbalancer_hostname = local.dns_loadbalancer_hostname
          hostname                  = local.hostnames[name]
          tailscale_fqdn            = "${local.hostnames[name]}.${var.tailnet_name}"
        }
      ),
      file("${path.module}/files/node-ips.yaml.tmpl"),
      templatefile("${path.module}/files/hostname.yaml.tmpl", {
        hostname = local.hostnames[name]
      }),
      file("${path.module}/files/nameservers.yaml"),
      templatefile("${path.module}/files/kube-network.yaml.tmpl", {
        pod_subnets     = var.pod_subnets,
        service_subnets = var.service_subnets,
      }),
      file("${path.module}/files/no-discovery.yaml"),
      file("${path.module}/files/no-cni.yaml"),
      templatefile("${path.module}/files/install.yaml.tmpl", {
        image         = local.image_uri[name]
        disk_selector = join(" && ", [for prop, value in node.disk_selector : "disk.${prop} == '${value}'"]),
      }),
      templatefile("${path.module}/files/tailscale.yaml.tmpl", {
        tailscale_key = contains(keys(local.control_plane_nodes), name) ? tailscale_tailnet_key.unsigned-cp[name].key : tailscale_tailnet_key.unsigned-worker[name].key
      }),
      templatefile("${path.module}/files/encrypt-kms.patch.yaml.tmpl", {
        kms_endpoint = var.kms_endpoint
      }),
      templatefile("${path.module}/files/hubble-peer-rules.yaml.tmpl", {
        pod_subnets = var.pod_subnets,
        node_ips    = local.tailscale_cidrs,
      }),
      templatefile("${path.module}/files/cilium-health.yaml.tmpl", {
        node_ips = local.tailscale_cidrs,
      }),
      file("${path.module}/files/services-ingress.yaml"),
      file("${path.module}/files/watchdog.yaml"),
      templatefile("${path.module}/files/mayastor-rules.yaml.tmpl", {
        node_ips    = local.tailscale_cidrs,
        pod_subnets = var.pod_subnets,
      }),
      contains(var.mayastor_io_engine_nodes, name) ? [
        file("${path.module}/files/mayastor.patch.yaml"),
        templatefile("${path.module}/files/mayastor-io-engine-rules.yaml.tmpl", {
          node_ips    = local.tailscale_cidrs,
          pod_subnets = var.pod_subnets,
        }),
        file("${path.module}/files/openebs.patch.yaml"),
        file("${path.module}/files/mayastor-io-node-ephemeral-config.yaml"),
        templatefile("${path.module}/files/openebs-diskpool-volume.yaml", {
          kms_endpoint = var.kms_endpoint
          name         = var.openebs_diskpool_volume_name
        }),
      ] : [],
      templatefile("${path.module}/files/metallb-rules.yaml.tmpl", {
        node_ips = local.tailscale_cidrs,
      }),
      templatefile("${path.module}/files/metrics-network-rules.yaml.tmpl", {
        node_ips    = local.tailscale_cidrs,
        pod_subnets = var.pod_subnets,
      }),
      [for device in node.network_devices : templatefile("${path.module}/files/eth-tailscale-optimizations.yaml.tmpl", {
        device = device
      })],
      file("${path.module}/files/unprivileged-ports.yaml"),
      file("${path.module}/files/user-namespaces.yaml"),
      contains(node.tags, "media-volume") ? [
        templatefile("${path.module}/files/media-volume.yaml", {
          kms_endpoint = var.kms_endpoint
        }),
        file("${path.module}/files/zfs.yaml"),
        file("${path.module}/files/nfsd.yaml"),
      ] : [],
      contains(node.tags, "backup-volume") ? [
        templatefile("${path.module}/files/backup-volume.yaml", {
          kms_endpoint = var.kms_endpoint
        }),
      ] : [],
      contains(node.tags, "xe-sriov") ? [
        templatefile("${path.module}/files/xe-sriov_numvfs.yaml", { device = "0xa780", pci_bus = 2, vfio_pci_num = 2, total_num = 3 }),
      ] : [],
      file("${path.module}/files/shutdown-by-pod-priority.yaml"),
      file("${path.module}/files/nftables-buffer-space-fix.yaml"),
      length(tls_self_signed_cert.image_cache_serve) > 0 ? [templatefile("${path.module}/files/image-cache-ca.yaml.tmpl", {
        ca = tls_self_signed_cert.image_cache_serve[0].cert_pem,
      })] : [],
      file("${path.module}/files/image-verification.yaml"),
      # Once dnscrypt-proxy is no longer hostNetwork this can be removed
      templatefile("${path.module}/files/dnscrypt-ui.yaml.tmpl", {
        node_ips = local.tailscale_cidrs,
      }),
      contains(node.tags, "serial-modem") ? [
        file("${path.module}/files/serial-modem.yaml"),
        file("${path.module}/files/cri-device-ownership.yaml"),
      ] : [],
    ] if contains(keys(merge(local.control_plane_nodes, local.worker_nodes)), name)
  }
}

ephemeral "talos_machine_configuration" "control_plane_nodes" {
  for_each         = local.control_plane_nodes
  cluster_name     = var.cluster_name
  cluster_endpoint = local.cluster_endpoint
  machine_type     = "controlplane"
  machine_secrets  = talos_machine_secrets.this.machine_secrets
  talos_version    = var.talos_version
  config_patches = flatten([
    local.common_patches_by_node[each.key],
    file("${path.module}/files/cp-config.yaml"),
    templatefile("${path.module}/files/service-account-issuer.yaml.tmpl", {
      issuer = var.cluster_service_account_issuer,
    }),
    templatefile("${path.module}/files/inline-manifests.yaml.tmpl", {
      manifests = {
        "oidc-cluster-admin" = file("${path.module}/files/oidc-cluster-admin.yaml"),
      }
    }),
    templatefile("${path.module}/files/cp-k8s-version.yaml", {
      version = "v1.37.4",
    }),
    file("${path.module}/files/permissive-admission.yaml"),
    file("${path.module}/files/workloads-on-control.yaml"),
    templatefile("${path.module}/files/cp-network-rules.yaml.tmpl", {
      pod_subnets            = var.pod_subnets,
      control_plane_node_ips = local.tailscale_cidrs,
      node_ips               = local.tailscale_cidrs,
    }),
    file("${path.module}/files/talos-api-kube-system.yaml"),
    templatefile("${path.module}/files/authn-config.yaml.tmpl", {
      cluster_oidc_issuer    = "https://${var.cluster_oidc_issuer_host}",
      cluster_oidc_client_id = var.cluster_oidc_client_id,
    }),
    templatefile("${path.module}/files/kube-services-metrics-ingress.yaml.tmpl", {
      pod_subnets = var.pod_subnets,
    }),
  ])
}

ephemeral "talos_machine_configuration" "worker_nodes" {
  for_each         = local.worker_nodes
  cluster_name     = var.cluster_name
  cluster_endpoint = local.cluster_endpoint
  machine_type     = "worker"
  machine_secrets  = talos_machine_secrets.this.machine_secrets
  talos_version    = var.talos_version
  config_patches = flatten([
    local.common_patches_by_node[each.key],
    templatefile("${path.module}/files/worker-network-rules.yaml.tmpl", {
      node_ips = local.tailscale_cidrs,
    }),
  ])
}

locals {
  extra_hosts_patch = templatefile(
    "${path.module}/files/extra-hosts.yaml.tmpl",
    {
      extra_hosts = [
        for dev in merge(data.tailscale_device.cp, data.tailscale_device.worker)
        : { ip = dev.addresses[1], aliases = [dev.hostname] }
      ],
    }
  )
}

ephemeral "talos_machine_configuration" "control_plane_nodes_final" {
  for_each         = local.control_plane_nodes
  cluster_name     = ephemeral.talos_machine_configuration.control_plane_nodes[each.key].cluster_name
  cluster_endpoint = ephemeral.talos_machine_configuration.control_plane_nodes[each.key].cluster_endpoint
  machine_type     = ephemeral.talos_machine_configuration.control_plane_nodes[each.key].machine_type
  machine_secrets  = ephemeral.talos_machine_configuration.control_plane_nodes[each.key].machine_secrets
  talos_version    = ephemeral.talos_machine_configuration.control_plane_nodes[each.key].talos_version
  config_patches = flatten([
    ephemeral.talos_machine_configuration.control_plane_nodes[each.key].config_patches,
    local.extra_hosts_patch,
  ])
}

ephemeral "talos_machine_configuration" "worker_nodes_final" {
  for_each         = local.worker_nodes
  cluster_name     = ephemeral.talos_machine_configuration.worker_nodes[each.key].cluster_name
  cluster_endpoint = ephemeral.talos_machine_configuration.worker_nodes[each.key].cluster_endpoint
  machine_type     = ephemeral.talos_machine_configuration.worker_nodes[each.key].machine_type
  machine_secrets  = ephemeral.talos_machine_configuration.worker_nodes[each.key].machine_secrets
  talos_version    = ephemeral.talos_machine_configuration.worker_nodes[each.key].talos_version
  config_patches = flatten([
    ephemeral.talos_machine_configuration.worker_nodes[each.key].config_patches,
    local.extra_hosts_patch,
  ])
}
