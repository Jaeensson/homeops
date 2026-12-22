resource "proxmox_download_file" "ubuntu_image" {
  content_type        = "import"
  datastore_id        = "local"
  node_name           = var.proxmox_node
  url                 = "https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img"
  file_name           = "ubuntu-24.04-resolute-server-cloudimg-amd64.qcow2"
  overwrite_unmanaged = true
  overwrite           = false
}

resource "proxmox_virtual_environment_file" "user_data" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.proxmox_node
  file_mode    = "0600"

  source_raw {
    file_name = "${var.vm_id}-user-data.yaml"
    data = templatefile("${path.module}/user-data.yaml.tftpl",
      {
        ssh_keys  = var.ssh_keys
        node_name = var.node_name
        ip        = var.ip
        extra_disks = [
          for i, d in var.extra_disks : {
            device      = "/dev/sd${element(["b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z"], i)}"
            mount_point = d.mount_point
          }
        ]
      }
    )
  }
}


resource "proxmox_virtual_environment_vm" "vm" {
  name            = var.node_name
  node_name       = var.proxmox_node
  vm_id           = var.vm_id
  keyboard_layout = "sv"

  agent {
    enabled = true
  }

  startup {
    order      = "1"
    up_delay   = "30"
    down_delay = "30"
  }

  operating_system {
    type = "l26"
  }

  cpu {
    cores = var.cpu_cores
    type  = var.cpu_type
  }

  memory {
    dedicated = var.ram_mb
  }

  disk {
    datastore_id = var.proxmox_storage
    interface    = "scsi0"
    import_from  = proxmox_download_file.ubuntu_image.id
    size         = var.system_disk_size_gb
  }

  dynamic "disk" {
    for_each = { for idx, d in var.extra_disks : "scsi${idx + 1}" => d }
    content {
      datastore_id = var.proxmox_storage
      interface    = disk.key
      size         = disk.value.size_gb
    }
  }

  network_device {
    bridge = var.network_bridge

  }

  lifecycle {
    ignore_changes = [
      tags,
      initialization,
      # Only used when the VM is created. Without this, a missing or re-downloaded
      # Ubuntu image shows up as a change to the running VM's disk.
      disk[0].import_from,
    ]
  }

  dynamic "usb" {
    for_each = var.usb_devices
    content {
      host = usb.value.host
      usb3 = usb.value.usb3
    }
  }

  hostpci {
    device = var.pci_device.device
    id     = var.pci_device.id
    pcie   = var.pci_device.pcie
    rombar = var.pci_device.rombar
    xvga   = var.pci_device.xvga
  }

  boot_order = [
    "scsi0",
    "ide2"
  ]

  initialization {
    datastore_id = var.proxmox_storage
    ip_config {
      ipv4 {
        address = "${var.ip}${var.network_netmask}"
        gateway = var.network_gateway
      }
    }

    dns {
      domain  = "egenitres.se"
      servers = var.network_dns
    }

    user_data_file_id = proxmox_virtual_environment_file.user_data.id
  }
}

resource "null_resource" "kubeconfig" {
  depends_on = [proxmox_virtual_environment_vm.vm]

  provisioner "remote-exec" {
    connection {
      type        = "ssh"
      user        = "root"
      host        = var.ip
      private_key = file(pathexpand(var.ssh_private_key_path))
    }
    inline = [
      "until systemctl is-active --quiet k3s; do echo 'Waiting for k3s...'; sleep 10; done"
    ]
  }

  provisioner "local-exec" {
    command = <<-EOT
      ssh -o StrictHostKeyChecking=no root@${var.ip} \
        'cat /etc/rancher/k3s/k3s.yaml' \
        | sed 's/127.0.0.1/${var.ip}/g' \
        > ${path.root}/../kubeconfig.yaml
    EOT
  }
}
