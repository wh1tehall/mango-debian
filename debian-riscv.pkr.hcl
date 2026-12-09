packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

# Run ./prepare-base.sh first, e.g.
#   ./prepare-base.sh -b files/u-boot-sunxi-with-spl-d1-nezha-clint.bin
# It builds the base image, Debian 13 (trixie) on a D1 SD card layout
# (boot loaders + cloud-init seed).
variable "base_image" {
  type    = string
  default = "base.img"
}

# Checksum of base_image, by default from the base_image.sha256 written by
# prepare-base.sh. The builder reads it already in packer validate, so
# "none" lets the template be validated before the base image exists.
variable "base_image_checksum" {
  type    = string
  default = ""
}

variable "kernel_url" {
  type    = string
  default = "https://github.com/wh1tehall/linux/releases/download/v7.3/linux-image-7.3.0_7.3.0-15_riscv64.deb"
}

# Board DTB shipped by the kernel package, installed where U-Boot loads it
# from (ESP:/dtb/<fdtfile>, fdtfile=allwinner/sun20i-d1-nezha.dtb)
variable "board_dtb" {
  type    = string
  default = "allwinner/sun20i-d1-nezha.dtb"
}

variable "custom_qemu" {
  type = string
  default = "/opt/qemu/qemu-d1-packer"
}

locals {
  output_directory = "output-debian-d1"
  vm_name          = "debian-13-d1.img"
  kernel_deb       = regex("[^/]+$", var.kernel_url)
}

source "qemu" "debian" {
  # Debian 13: RV64GC userspace, which the D1's C906 can run (Ubuntu 26.04
  # needs RVA23: B, V 1.0, ... and dies with SIGILL in ld.so)
  iso_url          = var.base_image
  iso_checksum     = var.base_image_checksum != "" ? var.base_image_checksum : "file:${var.base_image}.sha256"
  disk_image       = true
  use_backing_file = false
  skip_resize_disk = true

  # -- RISCV specific modifictions -- #
  qemu_binary  = var.custom_qemu
  machine_type = "allwinner-d1"
  accelerator  = "tcg"
  headless     = true
  cpus         = 1 # custom qemu machine supports only 1
  memory       = 2048
  # The D1 has no PCI/virtio: the image is the SD card on MMC0, booted by
  # the emulated boot ROM from its U-Boot SPL, and the netdev is attached to
  # the on-chip EMAC (the wrapper drops Packer's virtio-net device)
  qemuargs = [
    ["-drive", "if=sd,format=raw,file=${local.output_directory}/${local.vm_name}"],
    ["-netdev", "user,id=user.0,hostfwd=tcp::{{ .SSHHostPort }}-:22"],
    ["-net", "nic,netdev=user.0"],
    ["-serial", "file:packer-serial.log"],
    # The D1 cannot power itself off (no SBI shutdown device), but it can
    # reset through its watchdog; make that reset end QEMU instead
    ["-no-reboot"],
  ]
  # --- #

  format           = "raw"
  output_directory = local.output_directory
  vm_name          = local.vm_name

  ssh_username = "packer"
  ssh_password = "packer"
  # Emulated single C906: first boot with cloud-init takes a while
  ssh_timeout      = "90m"
  shutdown_timeout = "15m"
  # The build user goes away with the shutdown; sudo keeps running as root.
  # reboot, not poweroff: see -no-reboot above. systemd's shutdown sequence
  # stalls on this machine before it reaches reboot(2), so use sysrq: sync
  # (s), remount everything read-only (u), reboot (b). No plain sync after
  # u: pages dirtied meanwhile (journald) can no longer be written and sync
  # would block forever. s and u run asynchronously, hence the sleeps.
  shutdown_command = "sudo sh -c 'userdel -rf packer; rm -f /etc/sudoers.d/90-cloud-init-users; sync; echo s > /proc/sysrq-trigger; sleep 2; echo u > /proc/sysrq-trigger; sleep 3; echo b > /proc/sysrq-trigger'"
}

build {
  sources = ["source.qemu.debian"]

  provisioner "shell-local" {
    environment_vars = ["KERNEL_URL=${var.kernel_url}"]
    inline = [
      "wget $KERNEL_URL"
    ]
  }

  provisioner "file" {
    source      = local.kernel_deb
    destination = "/tmp/linux-image.deb"
    generated   = true
  }

  provisioner "file" {
    source      = "scripts/zz-d1-dtb"
    destination = "/tmp/zz-d1-dtb"
  }

  provisioner "shell" {
    environment_vars = ["BOARD_DTB=${var.board_dtb}"]
    inline = [
      "set -e",
      "cloud-init status --wait || true",

      # Full kernel log on the serial console (Debian boots with "quiet")
      "echo 'GRUB_CMDLINE_LINUX_DEFAULT=\"\"' | sudo tee /etc/default/grub.d/90-d1-console.cfg",

      # Keeps ESP:/dtb/<board dtb> in sync with the newest installed kernel
      "sudo install -m 0755 /tmp/zz-d1-dtb /etc/kernel/postinst.d/zz-d1-dtb",
      "echo \"BOARD_DTB=$BOARD_DTB\" | sudo tee /etc/default/d1-dtb",

      "sudo apt-get -o DPkg::Lock::Timeout=900 update",

      # D1 kernel; its postinst hooks build the initramfs, update GRUB (the
      # newest kernel is the default entry) and install the DTB
      "sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=900 -y install /tmp/linux-image.deb",
      # Kernel release and board DTB as shipped by the package
      "KVER=$(dpkg-deb -c /tmp/linux-image.deb | sed -n 's|.* \\./boot/vmlinuz-||p')",
      "PKG_DTB=$(dpkg-deb -c /tmp/linux-image.deb | sed -n \"s|.* \\./\\(.*$KVER/.*$BOARD_DTB\\)\\$|/\\1|p\")",
      "test -n \"$KVER\" && test -n \"$PKG_DTB\"",
      "echo \"kernel $KVER, DTB $PKG_DTB\"",
      # (the ESP is mounted umask=0077, hence sudo)
      "sudo cmp \"$PKG_DTB\" /boot/efi/dtb/$BOARD_DTB",
      "sudo grep -q \"vmlinuz-$KVER\" /boot/grub/grub.cfg",

      # your customisation here
      "sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=900 -y install rdma-core ibverbs-utils rdmacm-utils perftest",

      # Drop the build-time cloud-init seed (user-data.sample stays there for
      # the board's first boot), and reset cloud-init state
      "sudo mount /dev/disk/by-label/CIDATA /mnt",
      "sudo rm -f /mnt/user-data /mnt/meta-data",
      "sudo umount /mnt",
      "sudo rm -f /tmp/linux-image.deb /tmp/zz-d1-dtb",
      "sudo cloud-init clean --logs --machine-id",
    ]
  }
}
