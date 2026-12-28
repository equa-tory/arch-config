#!/bin/bash
set -Eeuo pipefail
trap 'echo "Error at line $LINENO: $BASH_COMMAND" >&2' ERR

PACKAGES=(
    base
    linux
    linux-firmware
    intel-ucode
    btrfs-progs
    snapper
)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"



# --------- LOCAL MIRROR ---
read -rp "Own mirror - ex. http://192.168.1.50:3142 (Enter to skip): " LOCAL_MIRROR
LOCAL_MIRROR="http://192.168.1.50:3142"
if [[ -n "$LOCAL_MIRROR" ]]; then
    cp /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.bak
    echo "Server = ${LOCAL_MIRROR}/\$repo/os/\$arch" > /etc/pacman.d/mirrorlist
    cat /etc/pacman.d/mirrorlist.bak >> /etc/pacman.d/mirrorlist
fi

pacman -Sy --noconfirm archlinux-keyring # Update package databases and keys

# Optional troubleshooting for broken keyring (if old iso)
# pacman-key --init
# pacman-key --populate archlinux
# pacman-key --refresh-keys
#
read -rp "Initialize/populate keyring? (y/N): " INIT_KEYRING

if [[ "$INIT_KEYRING" =~ ^[Yy]$ ]]; then
    pacman-key --init
    pacman-key --populate archlinux
fi



# --------- PARTITIONING --- TODO - input variable
DISK=/dev/nvme0n1 # TODO input drive
EFI=${DISK}p1 # !!! TODO Change to be UUID not name
ROOT=${DISK}p2 # !!! TODO same /\

parted -s "$DISK" mklabel gpt
# EFI - 4 GiB
parted -s "$DISK" mkpart "EFI" fat32 1MiB 4097MiB
parted -s "$DISK" set 1 esp on

# Root - remaining space
parted -s "$DISK" mkpart "Arch" btrfs 4097MiB 100%



# --------- FORMATTING ---
mkfs.fat -F 32 $EFI
mkfs.btrfs -f -L Arch $ROOT



# --------- BTRFS ---
mount $ROOT /mnt

btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@cache
btrfs subvolume create /mnt/@log
btrfs subvolume create /mnt/@snapshots

umount /mnt


OPTS=noatime,compress=zstd:3

mount -o $OPTS,subvol=@ $ROOT /mnt

mount --mkdir -o $OPTS,subvol=@home $ROOT /mnt/home
mount --mkdir -o $OPTS,subvol=@cache $ROOT /mnt/var/cache
mount --mkdir -o $OPTS,subvol=@log $ROOT /mnt/var/log
mount --mkdir -o $OPTS,subvol=@snapshots $ROOT /mnt/.snapshots

mount --mkdir $EFI /mnt/boot



# --------- Arch Install ---
pacstrap -K /mnt "${PACKAGES[@]}" intel-ucode
cp "$SCRIPT_DIR"/limine-snapper-sync-*.pkg.tar.zst /mnt/root/

genfstab -U /mnt >> /mnt/etc/fstab

# Enter installed system
cat > /mnt/root/chroot.sh <<'EOF'
set -Eeuo pipefail
trap 'echo "Chroot error at line $LINENO: $BASH_COMMAND" >&2' ERR

DISK=$1
EFI=$2
ROOT=$3
EFI_PART=$(cat "/sys/class/block/${EFI##*/}/partition")

# Time
ln -sf /usr/share/zoneinfo/Europe/Moscow /etc/localtime
hwclock --systohc

# Text editor
time pacman -S --needed --noconfirm neovim

# Localization
#nvim /etc/locale.gen
sed -i '/^#en_US.UTF-8/s/^#//' /etc/locale.gen
sed -i '/^#ru_RU.UTF-8/s/^#//' /etc/locale.gen

locale-gen

echo "LANG=en_US.UTF-8" > /etc/locale.conf
echo "KEYMAP=us" > /etc/vconsole.conf

# Hostname
read -rp "Hostname (Enter to \"arch\"): " HOSTNAME
if [[ -n "$HOSTNAME" ]]; then
    echo ${HOSTNAME} > /etc/hostname
else
    echo "arch" > /etc/hostname
fi

# Network
time pacman -S --needed --noconfirm networkmanager
systemctl enable NetworkManager

# Root password
passwd root

# User
time pacman -S --noconfirm sudo

useradd -m -G wheel -s /bin/bash equa # TODO change to input username
passwd equa # TODO

sed -i '/^# %wheel ALL=(ALL:ALL) ALL/s/^# //' /etc/sudoers

mkinitcpio -P



# --------- SNAPPER ---
# Initial config
umount /.snapshots
rmdir /.snapshots

snapper --no-dbus -c root create-config /

# Remove automatically created empty subvolume
btrfs subvolume delete /.snapshots

# Mount our existing @snapshots
mkdir /.snapshots
mount /.snapshots
chmod 750 /.snapshots

# Snapper configuration
snapper --no-dbus -c root set-config \
    NUMBER_CLEANUP=yes \
    NUMBER_LIMIT=10 \
    NUMBER_LIMIT_IMPORTANT=0 \
    TIMELINE_CREATE=no \
    TIMELINE_CLEANUP=no

# Automatic cleanup
systemctl enable snapper-cleanup.timer

# Monthly Btrfs integrity check
systemctl enable btrfs-scrub@-.timer

# Weekly SSD TRIM
systemctl enable fstrim.timer



# --------- LIMINE ---
time pacman -S --noconfirm limine efibootmgr

# Install EFI executable
mkdir -p /boot/EFI/limine
cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/

# Fallback bootloader
mkdir -p /boot/EFI/BOOT
cp /boot/EFI/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI

# Register bootloader if correct entry doesn't already exist
efibootmgr -c -d "$DISK" -p "$EFI_PART" -L "Arch Linux" \
    -l '\EFI\limine\BOOTX64.EFI'

# Get root filesystem UUID
UUID=$(blkid -s UUID -o value $ROOT)

# Limine configuration
cat > /boot/limine.conf <<LIMINE_EOF
timeout: 3

/Arch Linux
    //Linux
        protocol: linux
        path: boot():/vmlinuz-linux
        module_path: boot():/initramfs-linux.img
        cmdline: root=UUID=$UUID rootflags=subvol=/@ rw

    //Snapshots
LIMINE_EOF

mkdir -p /etc/kernel

echo "root=UUID=$UUID rootflags=subvol=/@ rw" > /etc/kernel/cmdline



# --------- ZRAM ---
time pacman -S --noconfirm zram-generator

cat > /etc/systemd/zram-generator.conf <<ZRAM_EOF
[zram0]
zram-size = 8192
compression-algorithm = zstd
ZRAM_EOF

# ========= INSIDE INIT THINGS =========


# --------- GIT + YAY --- TODO - git username email
time sudo pacman -S --noconfirm --needed git base-devel

runuser -u equa -- git config --global user.name "equa-tory" # TODO
runuser -u equa -- git config --global user.email "76480990+equa-tory@users.noreply.github.com" # TODO

runuser --pty -l equa -c '
    set -Eeuo pipefail

    mkdir -p ~/git
    cd ~/git
    git clone https://aur.archlinux.org/yay-bin.git
    cd yay-bin
    makepkg -si --noconfirm
'



# --------- LIMINE SNAPSHOTS ---
#runuser --pty -u equa -- yay -S --noconfirm limine-snapper-sync
pacman -U --noconfirm /root/limine-snapper-sync-*.pkg.tar.zst
rm /root/limine-snapper-sync-*.pkg.tar.zst

sudo systemctl enable limine-snapper-sync.service



# --------- NVIDIA --- TODO - later make selection or detection nvidia/amd
time sudo pacman -Syu --noconfirm nvidia-open nvidia-utils

# sudo reboot # IDK if is required in chroot probably not



# --------- HYPRLAND ---
# fonts hyprland kitty
time sudo pacman -S --noconfirm hyprland kitty xorg-xwayland ttf-jetbrains-mono-nerd xdg-desktop-portal-hyprland xdg-desktop-portal-gtk



# --------- DESKTOP ---
# Home directories
time sudo pacman -S --noconfirm xdg-user-dirs
runuser -u equa -- xdg-user-dirs-update

# Sound
time sudo pacman -S --noconfirm pipewire pipewire-alsa pipewire-pulse wireplumber pavucontrol

# Bluetooth
time sudo pacman -S --noconfirm bluez bluez-utils
sudo systemctl enable bluetooth

#sudo pacman -S --noconfirm thunar gvfs gvfs-smb smbclient cifs-utils # File manager + Samba
time sudo pacman -S --noconfirm yazi gvfs gvfs-smb smbclient cifs-utils # File manager + Samba
time sudo pacman -S --noconfirm wl-clipboard grim slurp mako # Clipboard + screenshots + notifications
time sudo pacman -S --noconfirm hyprpaper # Wallpaper
#runuser --pty -u equa -- yay -S --noconfirm helium-browser-bin # Browser


# Steam
sed -i '/^#\[multilib\]$/,+1 s/^#//' /etc/pacman.conf
time sudo pacman -Syu --noconfirm steam lib32-nvidia-utils



# ========= AFTERMATH =========
# --------- SSH ---
time sudo pacman -S --noconfirm openssh
runuser -u equa -- ssh-keygen -t ed25519 -C "equa"
sudo systemctl enable sshd



# --------- DARK SYSTEM THEME ---
time sudo pacman -S --needed --noconfirm gsettings-desktop-schemas dconf

mkdir -p /etc/dconf/profile /etc/dconf/db/local.d

cat > /etc/dconf/profile/user <<'PROFILE_EOF'
user-db:user
system-db:local
PROFILE_EOF

cat > /etc/dconf/db/local.d/00-theme <<'THEME_EOF'
[org/gnome/desktop/interface]
color-scheme='prefer-dark'
gtk-theme='Adwaita-dark'
THEME_EOF

dconf update


# --------- WAYBRIDGE ---
runuser -l equa -c '
    set -Eeuo pipefail

    cd ~/git
    git clone https://github.com/equa-tory/waybridge
'



# --------- AUTOLOGIN TTY1 ---
sudo mkdir -p /etc/systemd/system/getty@tty1.service.d

sudo tee /etc/systemd/system/getty@tty1.service.d/autologin.conf > /dev/null <<'TTY_EOF'
[Service]
ExecStart=
ExecStart=-/usr/bin/agetty --autologin equa --noclear %I $TERM
TTY_EOF



# --------- AUTOLOGIN HYPRLAND ---
cat >> /home/equa/.bash_profile <<'HL_EOF'

if [[ -z "${WAYLAND_DISPLAY:-}" && "${XDG_VTNR:-}" == "1" ]]; then
    exec start-hyprland
fi
HL_EOF

chown equa:equa /home/equa/.bash_profile



# --------- AUTOMATIC SNAPSHOTS ---
time sudo pacman -S --noconfirm snap-pac
sudo snapper --no-dbus create -d "Fresh Arch installation" -c number # Create first manual snapshot
EOF
arch-chroot /mnt /bin/bash /root/chroot.sh "$DISK" "$EFI" "$ROOT"
rm /mnt/root/chroot.sh



# --------- FIRST BOOT ---
umount -R /mnt
reboot
