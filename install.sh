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
EFI=${DISK}p1
ROOT=${DISK}p2

#sfdisk /dev/nvme0n1 <<EOF # TODO change to manual
#4G, U
#, L
#EOF
parted -s "$DISK" mklabel gpt
# EFI - 1 GiB
parted -s "$DISK" mkpart "EFI" fat32 1MiB 1025MiB
parted -s "$DISK" set 1 esp on

# Root - remaining space
parted -s "$DISK" mkpart "Arch" btrfs 1025MiB 100%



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

genfstab -U /mnt >> /mnt/etc/fstab

# Enter installed system
cat > /mnt/root/chroot.sh <<'EOF'
set -e

# Time
ln -sf /usr/share/zoneinfo/Europe/Moscow /etc/localtime
hwclock --systohc

# Text editor
pacman -S --needed --noconfirm neovim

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
pacman -S --needed --noconfirm networkmanager
systemctl enable NetworkManager

# Root password
passwd root

# User
pacman -S --noconfirm sudo

useradd -m -G wheel -s /bin/bash equa
passwd equa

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



# --------- LIMINE --- TODO
pacman -S --noconfirm limine efibootmgr

DISK=/dev/nvme0n1       # TODO replace X
ROOT=${DISK}p2

# Install EFI executable
mkdir -p /boot/EFI/limine

cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/

# Register bootloader if correct entry doesn't already exist
efibootmgr -c -d $DISK -p 7 -L "Arch Linux" \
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
pacman -S --noconfirm zram-generator

cat > /etc/systemd/zram-generator.conf <<ZRAM_EOF
[zram0]
zram-size = 8192
compression-algorithm = zstd
ZRAM_EOF
EOF
arch-chroot /mnt /bin/bash /root/chroot.sh
rm /mnt/root/chroot.sh



# --------- FIRST BOOT ---
umount -R /mnt
reboot
