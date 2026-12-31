#!/bin/bash
#
# get_meta_fsck.sh
# Creates system_fs_config and system_file_contexts from an ORIGINAL
# EROFS image, using only fsck.erofs and standard Linux tools.
# No mount, no Python, no extract.erofs.
#
# Needs:
#   fsck.erofs 1.8.2 or newer (in this folder, or installed)
#   sudo apt install attr
#
# Run:
#   bash get_meta_fsck.sh system.img
#
# Output:
#   system_extracted/              extracted files
#   config/system_fs_config
#   config/system_file_contexts


# ---------- Settings ----------

IMAGE="${1:-system.img}"
NAME="system"

EXTRACTED="$PWD/${NAME}_extracted"
OUT="$PWD/config"
TMP="$PWD/${NAME}_meta_tmp"

FS_CONFIG="$OUT/${NAME}_fs_config"
FILE_CONTEXTS="$OUT/${NAME}_file_contexts"


# ---------- Helper ----------

stop() {
    echo "ERROR: $1"
    exit 1
}


# ---------- Step 1: check everything first ----------

echo "[1/6] Checking..."

[ -f "$IMAGE" ] || stop "image not found: $IMAGE"

# Use fsck.erofs from this folder if present, otherwise the installed one
if [ -f ./fsck.erofs ]; then
    chmod +x ./fsck.erofs
    FSCK="$PWD/fsck.erofs"
else
    FSCK="$(command -v fsck.erofs)" || stop "fsck.erofs not found"
fi

"$FSCK" --help 2>&1 | grep -q "xattrs" ||
    stop "$FSCK is too old (no --xattrs option). Version 1.8.2 or newer is needed."

command -v getfattr >/dev/null || stop "getfattr not found. Run: sudo apt install attr"
command -v setfattr >/dev/null || stop "setfattr not found. Run: sudo apt install attr"

# Android sparse images start with the bytes 3a ff 26 ed
MAGIC="$(od -An -tx1 -N4 "$IMAGE" | tr -d ' ')"
[ "$MAGIC" != "3aff26ed" ] ||
    stop "this is a sparse image. Convert it first: simg2img $IMAGE system_raw.img"

[ ! -e "$EXTRACTED" ] || stop "$EXTRACTED already exists. Rename or remove it first."
[ ! -e "$TMP" ]       || stop "$TMP already exists. Remove it first."

sudo -v || stop "sudo is needed"
mkdir -p "$TMP" "$OUT" || stop "cannot create folders here"

# Always remove the temporary folder at the end
trap 'sudo rm -rf "$TMP"' EXIT


# ---------- Step 2: extract files, owners, modes and SELinux labels ----------

echo "[2/6] Extracting the image..."

sudo "$FSCK" --extract="$EXTRACTED" --preserve --xattrs "$IMAGE" ||
    stop "extraction failed"


# ---------- Step 3: extract again, only to read the capabilities ----------
# fsck.erofs changes the owner after writing capabilities, and Linux
# clears capabilities when the owner changes. This copy keeps them.

echo "[3/6] Reading capabilities..."

sudo "$FSCK" --extract="$TMP/caps" --no-preserve --xattrs "$IMAGE" ||
    stop "second extraction failed"

(cd "$TMP/caps" && sudo getfattr -R -P -h -e hex -n security.capability . 2>/dev/null) > "$TMP/caps.txt"


# ---------- Step 4: put the capabilities back ----------

echo "[4/6] Restoring capabilities..."

(cd "$EXTRACTED" && sudo setfattr -h --restore="$TMP/caps.txt") ||
    stop "could not restore capabilities"


# ---------- Step 5: create system_fs_config ----------
# Format: path uid gid mode [capabilities=0x...]

echo "[5/6] Creating ${NAME}_fs_config..."

awk '
    # Convert 4 little-endian bytes to a normal hex number
    function le(s) {
        return substr(s,7,2) substr(s,5,2) substr(s,3,2) substr(s,1,2)
    }

    # Line with the file name
    /^# file: / {
        path = substr($0, 9)
        sub(/^\.\/?/, "", path)
    }

    # Line with the capability value
    /^security.capability=0x/ {
        hex = substr($0, 23)
        print "/" path, "0x" le(substr(hex,25,8)) le(substr(hex,9,8))
    }
' "$TMP/caps.txt" > "$TMP/caps.list"

cd "$EXTRACTED" || exit 1

sudo find . -printf '/%P %U %G %04m\n' | awk '
    # First input: the capabilities list
    FILENAME == ARGV[1] {
        caps[$1] = $2
        next
    }

    # Second input: the file list from find
    {
        if ($1 in caps)
            print $0 " capabilities=" caps[$1]
        else
            print $0
    }
' "$TMP/caps.list" - > "$FS_CONFIG"


# ---------- Step 6: create system_file_contexts ----------
# Format: escaped_path selinux_label

echo "[6/6] Creating ${NAME}_file_contexts..."

sudo getfattr -R -P -h -e text -n security.selinux . 2>/dev/null | awk '
    # Line with the file name (escape special characters)
    /^# file: / {
        path = substr($0, 9)
        sub(/^\.\/?/, "", path)
        gsub(/[\[\].+*?(){}^$|]/, "\\\\&", path)
    }

    # Line with the SELinux label
    /^security.selinux="/ {
        label = substr($0, 19)
        sub(/(\\000)?"$/, "", label)
        print "/" path, label
    }
' > "$FILE_CONTEXTS"


# ---------- Result ----------

FILES=$(wc -l < "$FS_CONFIG")
LABELS=$(wc -l < "$FILE_CONTEXTS")
CAPS=$(grep -c "capabilities=" "$FS_CONFIG")

echo
echo "Files and folders:    $FILES"
echo "With SELinux label:   $LABELS"
echo "With capabilities:    $CAPS"
echo
echo "Created: $FS_CONFIG"
echo "Created: $FILE_CONTEXTS"

if [ "$LABELS" -eq 0 ]; then
    stop "no SELinux labels found. Use a Linux disk (ext4), not NTFS or FAT."
elif [ "$LABELS" -ne "$FILES" ]; then
    echo "WARNING: $((FILES - LABELS)) entries have no SELinux label."
fi
