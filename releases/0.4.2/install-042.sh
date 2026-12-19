#!/bin/bash
# Upgrade only an existing, dedicated Iommu 0.4.1 installation from Zorin.
set -Eeuo pipefail
trap 'echo "Iommu 0.4.2 stopped at line $LINENO. Check the mounted 0.4.1 volume and GRUB." >&2' ERR
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
[[ $EUID = 0 && $# = 2 ]] || { echo 'Usage: sudo bash install-042.sh PACKAGE MOUNTED_IOMMU'; exit 2; }
src=$(realpath -e "$1")
data=$(realpath -e "$2")
[[ -f "$src" && "$data" != / ]]
[[ $(findmnt -rn -M "$data" -o FSTYPE) = ext4 ]]
[[ $(findmnt -rn -M "$data" -o FSROOT) = / ]]
[[ $(findmnt -rn -M "$data" -o LABEL) = IOMMU_040_DATA ]]
[[ ,$(findmnt -rn -M "$data" -o OPTIONS), = *,rw,* ]]
dev=$(findmnt -rn -M "$data" -o SOURCE)
[[ -b "$dev" ]]
[[ $(blkid -c /dev/null -t LABEL=IOMMU_040_DATA -o device) = "$dev" ]]
uuid=$(blkid -s UUID -o value "$dev")
[[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ ]]
[[ $(stat -c %u "$data") = 0 && -z $(find "$data" -maxdepth 0 -perm /022 -print) ]]
[[ -f "$data/.iommu-disk" && ! -L "$data/.iommu-disk" && $(cat "$data/.iommu-disk") = PROFILE ]]
[[ -d "$data/boot" && ! -L "$data/boot" && $(stat -c %u "$data/boot") = 0 && -z $(find "$data/boot" -maxdepth 0 -perm /022 -print) ]]
base="$data/boot/iommu-0.4.1"
[[ -d "$base" && ! -L "$base" && $(stat -c %u "$base") = 0 && -z $(find "$base" -maxdepth 0 -perm /022 -print) ]]
for f in vmlinuz initrd; do [[ -f "$base/$f" && ! -L "$base/$f" ]]; done
(( $(df -B1 --output=avail "$data" | tail -1) > 500000000 )) || { echo "Need 500 MB free on Iommu"; exit 1; }
[[ -f /etc/os-release ]] && grep -Eq '^ID="?zorin"?$' /etc/os-release
[[ -f /boot/grub/grub.cfg && -d /etc/grub.d ]]
command -v update-grub >/dev/null
command -v grub-script-check >/dev/null
target="$data/boot/iommu-0.4.2"
entry=/etc/grub.d/41_iommu_042
[[ ! -e "$target" && ! -L "$target" && ! -e "$entry" && ! -L "$entry" ]]
umask 077
tmp=$(mktemp -d)
stage=''
entrytmp=''
cleanup() {
    rm -rf -- "$tmp"
    if [[ -n "$stage" ]]; then rm -rf -- "$stage"; fi
    if [[ -n "$entrytmp" ]]; then rm -f -- "$entrytmp"; fi
}
trap cleanup EXIT
cat >"$tmp/key.pem" <<'PEM'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEA+i5p/LdlRvYEOVlxr32RYlFOOyoSzBmkEwfl0WA4LbY=
-----END PUBLIC KEY-----
PEM
# Work on a private copy and never execute code from the envelope.
python3 -I - "$src" "$tmp" <<'PY'
import os, pathlib, shutil, sys
src, out = map(pathlib.Path, sys.argv[1:])
magic = b"IOMMU-UPD2\n"
with src.open("rb") as f:
    size = os.fstat(f.fileno()).st_size
    if not 80 < size <= 64_000_000 or f.read(len(magic)) != magic:
        raise SystemExit("Invalid UPD2")
    sig = f.read(64)
    version = f.readline(25)
    if version != b"0.4.2\n" or f.read(4) != b"\x7fELF":
        raise SystemExit("Invalid 0.4.2 envelope")
    f.seek(len(magic)+64)
    (out/"sig").write_bytes(sig)
    with (out/"signed").open("xb") as dest:
        dest.write(magic)
        left = size - f.tell()
        while left:
            buf = f.read(min(left, 1024*1024))
            if not buf:
                raise SystemExit("Short read")
            dest.write(buf)
            left -= len(buf)
        if f.read(1):
            raise SystemExit("Package changed")
PY
openssl pkeyutl -verify -pubin -inkey "$tmp/key.pem" -rawin -in "$tmp/signed" -sigfile "$tmp/sig"
findmnt -M "$data" -o TARGET,SOURCE,FSTYPE,LABEL,SIZE,AVAIL
echo 'The existing boot pair and EFI entries will be retained.'
stage=$(mktemp -d "$data/boot/.iommu-042-XXXXXX")
python3 -I - "$tmp" "$base" "$stage" <<'PYTHON'
import hashlib, pathlib, shutil, sys, zipfile
p, base, stage = map(pathlib.Path,sys.argv[1:])
def digest(f):
    h = hashlib.sha256()
    for chunk in iter(lambda: f.read(1024*1024), b""):
        h.update(chunk)
    return h.hexdigest()
with zipfile.ZipFile(p/"signed") as z:
    names = z.infolist()
    if sorted(x.filename for x in names) != ["BASE.sha256", "VERSION", "overlay.cpio"]:
        raise SystemExit("Invalid boot delta")
    if any(x.compress_type != zipfile.ZIP_STORED or not 0 < x.file_size <= 64_000_000 for x in names):
        raise SystemExit("Invalid member")
    if z.read("VERSION") != b"0.4.2\n":
        raise SystemExit("Version mismatch")
    expected = z.read("BASE.sha256").decode("ascii").splitlines()
    for i,name in enumerate(("initrd", "vmlinuz")):
        dest=stage/name
        with (base/name).open("rb") as f, dest.open("xb") as out:
            shutil.copyfileobj(f, out)
        with dest.open("rb") as f:
            if expected[i] != digest(f)+"  "+name:
                raise SystemExit("Unexpected 0.4.1 base: "+name)
    with (stage/"initrd").open("ab") as out, z.open("overlay.cpio") as overlay:
        out.write(bytes(-out.tell() % 4))
        shutil.copyfileobj(overlay, out)
PYTHON
sync -f "$stage"
cat > "$tmp/menu" <<EOF
menuentry 'Iommu 0.4.2 - Yetta' {
    search --no-floppy --fs-uuid --set=root $uuid
    linux /boot/iommu-0.4.2/vmlinuz console=tty0 iommu.profile iommu.installed
    initrd /boot/iommu-0.4.2/initrd
}
menuentry 'Iommu 0.4.2 - Basic graphics' {
    search --no-floppy --fs-uuid --set=root $uuid
    linux /boot/iommu-0.4.2/vmlinuz console=tty0 nomodeset iommu.profile iommu.installed
    initrd /boot/iommu-0.4.2/initrd
}
menuentry 'Iommu 0.4.2 - Text recovery (no profile)' {
    search --no-floppy --fs-uuid --set=root $uuid
    linux /boot/iommu-0.4.2/vmlinuz console=tty0 iommu.boot-recovery
    initrd /boot/iommu-0.4.2/initrd
}
EOF
grub-script-check "$tmp/menu"
entrytmp=$(mktemp /etc/grub.d/.iommu-042-XXXXXX)
{ printf '%s\n' '#!/bin/sh' "cat <<'IOMMU_MENU'"; cat "$tmp/menu"; printf '%s\n' IOMMU_MENU; } >"$entrytmp"
chmod 755 "$entrytmp"
mv -T -- "$stage" "$target"
stage=''
sync -f "$data"
mv -T -- "$entrytmp" "$entry"
entrytmp=''
if ! update-grub; then
    rm -f -- "$entry"
    # Only remove files just installed by this invocation.
    rm -f -- "$target/initrd" "$target/vmlinuz"
    rmdir "$target"
    echo 'GRUB configuration generation failed. Existing boot pair retained; do not reboot yet.' >&2
    exit 1
fi
grep -Fq "Iommu 0.4.2 - Yetta" /boot/grub/grub.cfg || { echo 'Missing GRUB entry, check GRUB configuration'; exit 1; }
echo 'Installed 0.4.2 alongside the previous version. Select Iommu 0.4.2 in the Zorin GRUB menu.'
