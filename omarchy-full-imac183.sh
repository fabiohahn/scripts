{
  "collapse-filter": false,
  "collapse-filter": true,
  "search": "",
  "showTags": false,
  "showAttachments": false,
  "hideUnresolved": false,
  "showOrphans": false,
  "showOrphans": true,
  "collapse-color-groups": false,
  "colorGroups": [],
  "collapse-display": true,
  "linkStrength": 1,
  "linkDistance": 250,
  "scale": 1.7199524070820023,
  "scale": 1.3120751332075165,
  "close": true
}
#!/usr/bin/env bash
set -euo pipefail

# ==========================================================
# Omarchy/Arch "full desktop" dual-boot installer for iMac18,3
# - Keeps macOS intact (true dual-boot)
# - Installs GNOME (Wayland), PipeWire, AMD GPU stack, Broadcom Wi-Fi (wl dkms)
# - Flatpak + GNOME Software, Docker, dev tools
#
# Usage (from Live USB):
#   sudo bash omarchy-full-imac183.sh \
#     --efi /dev/nvme0n1p1 \
#     --root /dev/nvme0n1p4 \
#     --username fabio \
#     --hostname imac-omarchy \
#     --swap-gb 8
#
# Notes:
# - EFI is the existing FAT32 system partition (usually p1).
# - ROOT is the empty partition you created in macOS Disk Utility.
# - Script formats ONLY the ROOT partition (ext4). macOS is untouched.
# ==========================================================

EFI_PART=""
ROOT_PART=""
USERNAME="archuser"
HOSTNAME="arch-imac"
SWAP_GB="0"                 # creates a swapfile of this size (GB) after install
TZ="Australia/Brisbane"
LOCALE="en_AU.UTF-8"
ADDITIONAL_LOCALES=("en_US.UTF-8")
INSTALL_GNOME="yes"
INSTALL_GRUB="yes"          # use rEFInd instead? set to "no" and install from macOS later
PACSTRAP_PKGS="
  base linux linux-firmware linux-headers
  networkmanager vim sudo bash-completion
  pciutils usbutils lshw
  dkms
  intel-ucode                     # CPU microcode (iMac18,3 is Intel)
"

usage() {
  cat <<EOF
Usage:
  sudo bash $0 --efi /dev/XXXp1 --root /dev/XXXpY --username <user> [--hostname <name>] [--swap-gb N]

Required:
  --efi           EFI System Partition (existing FAT32, usually p1)
  --root          Linux root partition TO FORMAT (ext4)

Optional:
  --username      Your Linux username (default: archuser)
  --hostname      Hostname (default: arch-imac)
  --swap-gb       Create swapfile with N gigabytes (default: 0 = no swap)

This is a TRUE dual-boot: macOS is NOT touched or formatted.
EOF
  exit 1
}

# Parse args
while [[ $# -gt 0 ]]; do
  case "$1" in
    --efi) EFI_PART="$2"; shift 2;;
    --root) ROOT_PART="$2"; shift 2;;
    --username) USERNAME="$2"; shift 2;;
    --hostname) HOSTNAME="$2"; shift 2;;
    --swap-gb) SWAP_GB="$2"; shift 2;;
    *) echo "Unknown arg: $1"; usage;;
  esac
done

[[ -z "$EFI_PART" || -z "$ROOT_PART" ]] && usage

cat <<SUM
=== PLAN SUMMARY ===
 EFI partition     : $EFI_PART  (will be MOUNTED, not formatted)
 Linux root        : $ROOT_PART (WILL be formatted ext4)
 Username          : $USERNAME
 Hostname          : $HOSTNAME
 Swapfile (GB)     : $SWAP_GB
 Timezone          : $TZ
 Locale            : $LOCALE
 Desktop           : GNOME (Wayland)
 Bootloader        : GRUB (detects macOS)
SUM

read -rp "Proceed with installation? (yes/no): " CONFIRM
[[ "$CONFIRM" != "yes" ]] && { echo "Aborted."; exit 1; }

# Sanity checks
[[ -b "$EFI_PART" ]] || { echo "EFI partition not found: $EFI_PART"; exit 1; }
[[ -b "$ROOT_PART" ]] || { echo "Root partition not found: $ROOT_PART"; exit 1; }

echo ">>> Formatting ROOT as ext4 (macOS untouched)…"
mkfs.ext4 -F "$ROOT_PART"

echo ">>> Mounting ROOT at /mnt…"
mount "$ROOT_PART" /mnt

echo ">>> Mounting existing EFI at /mnt/boot/efi…"
mkdir -p /mnt/boot/efi
mount "$EFI_PART" /mnt/boot/efi

echo ">>> Installing base system with pacstrap…"
# shellcheck disable=SC2086
pacstrap /mnt $PACSTRAP_PKGS

echo ">>> Generating fstab…"
genfstab -U /mnt >> /mnt/etc/fstab

echo ">>> Writing post-chroot setup script…"
cat >/mnt/root/_post_chroot.sh <<'CHROOT'
#!/usr/bin/env bash
set -euo pipefail

# ===== Variables passed via env by outer script =====
: "${HOSTNAME:?}"
: "${USERNAME:?}"
: "${TZ:?}"
: "${LOCALE:?}"
: "${ADD_LOCALES:?}"
: "${INSTALL_GNOME:?}"
: "${INSTALL_GRUB:?}"
: "${SWAP_GB:=0}"

echo ">>> Timezone & clock"
ln -sf "/usr/share/zoneinfo/${TZ}" /etc/localtime
hwclock --systohc

echo ">>> Locales"
# Prepare locale.gen entries
{
  echo "${LOCALE} UTF-8"
  for L in ${ADD_LOCALES}; do
    echo "${L} UTF-8"
  done
} | sort -u > /tmp/desired-locales
# merge into /etc/locale.gen (avoid duplicates)
grep -E '^[^#].*UTF-8' /etc/locale.gen || true
cp /etc/locale.gen /etc/locale.gen.bak
awk 'FNR==NR{a[$0];next} {if($0 ~ /^[^#]/ || ($0 ~ /^#/ && !(($0 ~ /^#?/) && ($0 in a)))) print $0} END{for(k in a) print k}' /tmp/desired-locales /etc/locale.gen.bak > /etc/locale.gen
locale-gen
echo "LANG=${LOCALE}" > /etc/locale.conf

echo ">>> Hostname & /etc/hosts"
echo "${HOSTNAME}" > /etc/hostname
cat >/etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
EOF

echo ">>> Create root password"
passwd

echo ">>> Create user '${USERNAME}' and grant sudo"
useradd -m -G wheel,video,audio,storage,lp,sys,network,docker "${USERNAME}" || usermod -aG wheel,video,audio,storage,lp,sys,network,docker "${USERNAME}"
passwd "${USERNAME}"
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

echo ">>> Enable core services"
systemctl enable NetworkManager
systemctl enable fstrim.timer || true

if [[ "${SWAP_GB}" != "0" ]]; then
  echo ">>> Creating swapfile: ${SWAP_GB}G"
  fallocate -l "${SWAP_GB}G" /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  echo "/swapfile none swap defaults 0 0" >> /etc/fstab
fi

echo ">>> Install desktop, audio, GPU, laptop niceties, tools"
pacman -Sy --noconfirm \
  gnome gdm \
  pipewire pipewire-alsa pipewire-pulse wireplumber \
  mesa vulkan-radeon lib32-mesa lib32-vulkan-radeon opencl-mesa \
  mbpfan brightnessctl \
  bluez bluez-utils \
  flatpak gnome-software packagekit-gtk3 gnome-software-packagekit-plugin \
  firefox \
  git curl wget zip unzip htop neofetch \
  rsync openssh \
  reflector

# Broadcom Wi-Fi (wl dkms) — used in many 2017 iMacs
echo ">>> Installing Broadcom Wi-Fi (wl dkms)"
pacman -Sy --noconfirm broadcom-wl-dkms
echo wl > /etc/modules-load.d/wl.conf || true

echo ">>> Enable display/login & services"
systemctl enable gdm
systemctl enable bluetooth
systemctl enable mbpfan

echo ">>> Docker (engine + compose plugin)"
pacman -Sy --noconfirm docker docker-compose
systemctl enable docker
# user added to docker group above (will be effective next login)

echo ">>> Improve GRUB macOS detection (if using GRUB)"
if [[ "${INSTALL_GRUB}" == "yes" ]]; then
  pacman -Sy --noconfirm grub efibootmgr os-prober
  mkdir -p /boot/efi || true
  # Ensure os-prober is allowed by GRUB (Arch disables by default)
  if grep -q '^GRUB_DISABLE_OS_PROBER=' /etc/default/grub; then
    sed -i 's/^GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub
  else
    echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
  fi
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB
  os-prober || true
  grub-mkconfig -o /boot/grub/grub.cfg
fi

echo ">>> Flatpak defaults (Flathub)"
flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true

echo ">>> Wayland on GNOME is default on Arch; nothing to change."

echo ">>> Small quality-of-life: fastest mirrors (optional)"
reflector --country AU --age 24 --protocol https --sort rate --save /etc/pacman.d/mirrorlist || true

echo ">>> Done inside chroot."
CHROOT

chmod +x /mnt/root/_post_chroot.sh

echo ">>> Passing environment into chroot and running setup…"
arch-chroot /mnt env \
  HOSTNAME="$HOSTNAME" \
  USERNAME="$USERNAME" \
  TZ="$TZ" \
  LOCALE="$LOCALE" \
  ADD_LOCALES="${ADDITIONAL_LOCALES[*]}" \
  INSTALL_GNOME="$INSTALL_GNOME" \
  INSTALL_GRUB="$INSTALL_GRUB" \
  SWAP_GB="$SWAP_GB" \
  /root/_post_chroot.sh

echo ">>> Cleanup"
rm -f /mnt/root/_post_chroot.sh

echo ">>> Unmounting and finishing…"
umount -R /mnt || true
echo
echo "=========================================================="
echo "  Installation complete."
echo "  Reboot, and you should see GRUB with both Omarchy and macOS."
echo "  (Holding ⌥ at chime still shows the Apple boot picker.)"
echo
echo "  First-boot checks:"
echo "   - Wi-Fi: if missing, run 'sudo modprobe wl' once."
echo "   - Fans: 'systemctl status mbpfan' (then 'sensors')."
echo "   - Audio: PipeWire should be active by default."
echo "   - Docker: 'sudo systemctl status docker', then relogin to use 'docker' without sudo."
echo "=========================================================="
