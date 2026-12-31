#!/bin/bash
#
# repack_system.sh
# Packs your MODIFIED system folder back into an EROFS image, using the
# same settings as the ORIGINAL image, then checks the result.
#
# Put these in one folder:
#   system.img                      the original image
#   config/system_fs_config         made by get_meta_fsck.sh
#   config/system_file_contexts     made by get_meta_fsck.sh
#   get_meta_fsck.sh                used here to check the new image
#   mkfs.erofs  fsck.erofs          from the erofs-tools download
#
# Run:
#   bash repack_system.sh MODIFIED_FOLDER system.img
#
# Output:
#   system_new.img
#
# Your modified folder and the original image are never changed.
#
# Optional, if the new image is too big:
#   LEVEL=12 bash repack_system.sh MODIFIED_FOLDER system.img


# ---------- Settings ----------

FOLDER="$1"
IMAGE="${2:-system.img}"

HERE="$PWD"
NEW="$HERE/system_new.img"
TMP="$HERE/repack_tmp"
FS_CONFIG="$HERE/config/system_fs_config"
FILE_CONTEXTS="$HERE/config/system_file_contexts"


# ---------- Helpers ----------

stop() {
    echo
    echo "ERROR: $1"
    exit 1
}

# Use a tool from this folder if present, otherwise the installed one
find_tool() {
    if [ -f "$HERE/$1" ]; then
        chmod +x "$HERE/$1"
        echo "$HERE/$1"
    else
        command -v "$1"
    fi
}

# Read one number from an image header: file, offset, size in bytes
num() {
    od -An -tu"$3" -j"$2" -N"$3" "$1" | tr -d ' \n'
}


# ---------- Step 1: check everything first ----------

echo "[1/7] Checking..."

[ -n "$FOLDER" ]        || stop "usage: bash repack_system.sh MODIFIED_FOLDER system.img"
[ -d "$FOLDER" ]        || stop "folder not found: $FOLDER"
[ -f "$IMAGE" ]         || stop "original image not found: $IMAGE"
[ -s "$FS_CONFIG" ]     || stop "missing: $FS_CONFIG"
[ -s "$FILE_CONTEXTS" ] || stop "missing: $FILE_CONTEXTS"
[ -f "$HERE/get_meta_fsck.sh" ] || stop "get_meta_fsck.sh must be in this folder"
[ ! -e "$NEW" ]         || stop "$NEW already exists. Rename or remove it first."
[ ! -e "$TMP" ]         || stop "$TMP already exists. Remove it first."

MKFS="$(find_tool mkfs.erofs)" || stop "mkfs.erofs not found"
FSCK="$(find_tool fsck.erofs)" || stop "fsck.erofs not found"

HELP="$("$MKFS" --help 2>&1)"
for OPT in --fs-config-file --file-contexts; do
    case "$HELP" in
        *"$OPT"*) ;;
        *) stop "$MKFS has no $OPT option. Use mkfs.erofs from the erofs-tools download, not the Ubuntu package." ;;
    esac
done  
 
[ "$(num "$IMAGE" 1024 4)" = "3774210530" ] ||
    stop "$IMAGE is not a raw EROFS image. If it is sparse, convert it with simg2img first."

sudo -v || stop "sudo is needed"
mkdir -p "$TMP" || stop "cannot create $TMP"
trap 'sudo rm -rf "$TMP"' EXIT


# ---------- Step 2: read the settings of the original image ----------

echo "[2/7] Reading the original settings..."

BLOCK=$((1 << $(num "$IMAGE" 1036 1)))
TIME=$(num "$IMAGE" 1048 8)
FEATURES=$(num "$IMAGE" 1104 4)
ALGORITHMS=$(num "$IMAGE" 1108 2)
SIZE=$(stat -c %s "$IMAGE")

U=$(od -An -tx1 -j1072 -N16 "$IMAGE" | tr -d ' \n')
UUID="${U:0:8}-${U:8:4}-${U:12:4}-${U:16:4}-${U:20:12}"

COMPRESSOR=""
CLUSTER=""

if [ $((FEATURES & 0x2)) -ne 0 ]; then
    # Newer header: a list of the algorithms in use
    if   [ $((ALGORITHMS & 1)) -ne 0 ]; then COMPRESSOR="lz4hc"
    elif [ $((ALGORITHMS & 2)) -ne 0 ]; then COMPRESSOR="lzma"
    elif [ $((ALGORITHMS & 4)) -ne 0 ]; then COMPRESSOR="deflate"
    elif [ $((ALGORITHMS & 8)) -ne 0 ]; then COMPRESSOR="zstd"
    fi

    if [ "$COMPRESSOR" = "lz4hc" ]; then
        # The lz4 settings come right after the header
        AFTER=$((1024 + 128 + 16 * $(num "$IMAGE" 1037 1)))
        BLOCKS=$(num "$IMAGE" $((AFTER + 4)) 2)
        [ "$BLOCKS" -gt 1 ] && CLUSTER=$((BLOCKS * BLOCK))
    elif [ -n "$COMPRESSOR" ]; then
        # Not stored for the other algorithms, so use a common value
        CLUSTER=65536
    fi
elif [ $((FEATURES & 0x1)) -ne 0 ] || [ "$ALGORITHMS" -ne 0 ]; then
    COMPRESSOR="lz4hc"
fi

# Turn on extra features only if the original image uses them
EXTRA=""
[ $((FEATURES & 0x10)) -ne 0 ] && EXTRA="$EXTRA,ztailpacking"
if [ $((FEATURES & 0x20)) -ne 0 ]; then
    # This bit is shared. A "packed" file number means fragments are used.
    if [ "$(num "$IMAGE" 1120 8)" != "0" ]; then
        EXTRA="$EXTRA,fragments"
    else
        EXTRA="$EXTRA,dedupe"
    fi
fi
EXTRA="${EXTRA#,}"

OPTIONS=(-b"$BLOCK" -T"$TIME" -U"$UUID")
[ -n "$COMPRESSOR" ] && OPTIONS+=(-z"$COMPRESSOR${LEVEL:+,level=$LEVEL}")
[ -n "$CLUSTER" ]    && OPTIONS+=(-C"$CLUSTER")
[ -n "$EXTRA" ]      && OPTIONS+=(-E"$EXTRA")

echo "      ${OPTIONS[*]}"


# ---------- Step 3: copy the modified folder ----------
# A clean copy without old labels or capabilities, because both are
# written from the config files.

echo "[3/7] Copying your modified folder..."

sudo cp -a --no-preserve=xattr "$FOLDER" "$TMP/files" || stop "copy failed"


# ---------- Step 4: compare the folder with the config files ----------

echo "[4/7] Comparing your folder with the config files..."

(cd "$TMP/files" && sudo find . -printf '%y /%P\n') > "$TMP/list"

if grep -q ' .*[[:space:]]' "$TMP/list"; then
    grep ' .*[[:space:]]' "$TMP/list" | head -5
    stop "these names contain spaces, which system_fs_config cannot store. Rename them."
fi

awk '{ print $2 }' "$TMP/list" | sort > "$TMP/have"
awk '{ print $1 }' "$FS_CONFIG" | sort -u > "$TMP/known"

comm -13 "$TMP/have" "$TMP/known" > "$TMP/removed"
comm -23 "$TMP/have" "$TMP/known" > "$TMP/added"

REMOVED=$(wc -l < "$TMP/removed")
ADDED=$(wc -l < "$TMP/added")
KNOWN=$(wc -l < "$TMP/known")

echo "      Removed: $REMOVED   Added: $ADDED"

[ $((REMOVED * 2)) -lt "$KNOWN" ] ||
    stop "more than half of the original files are missing. Is $FOLDER the right folder level? It should contain: $(awk -F/ 'NF == 2 && $2 != "" { print $2 }' "$TMP/known" | head -6 | tr '\n' ' ')"

cp "$FS_CONFIG" "$TMP/fs_config"
cp "$FILE_CONTEXTS" "$TMP/file_contexts"

# Added files get normal defaults and the label of their parent folder
if [ "$ADDED" -gt 0 ]; then
    awk -v FS_OUT="$TMP/fs_config" -v FC_OUT="$TMP/file_contexts" '
        FILENAME == ARGV[1] {
            path = $1
            gsub(/\\/, "", path)
            label[path] = $2
            next
        }
        FILENAME == ARGV[2] {
            type[$2] = $1
            next
        }
        {
            mode = "0644"
            if (type[$1] == "d") mode = "0755"
            if (type[$1] == "l") mode = "0777"
            print $1, 0, 0, mode >> FS_OUT

            parent = $1
            while (!(parent in label) && parent != "/") {
                sub(/\/[^\/]*$/, "", parent)
                if (parent == "") parent = "/"
            }
            if (parent in label) {
                escaped = $1
                gsub(/[\[\].+*?(){}^$|]/, "\\\\&", escaped)
                print escaped, label[parent] >> FC_OUT
                label[$1] = label[parent]
            }
            if (++count <= 30)
                print "      added: " $1 "  0 0 " mode "  " label[parent]
        }
    ' "$FILE_CONTEXTS" "$TMP/list" "$TMP/added"

    if grep -qE '/x?bin/' "$TMP/added"; then
        echo "      WARNING: you added programs. They usually need \"0 2000 0755\" and their"
        echo "      own label. Add lines for them to both config files and run this again."
    fi
fi


# ---------- Step 5: build the new image ----------

echo "[5/7] Building the new image..."

sudo "$MKFS" "${OPTIONS[@]}" \
    --fs-config-file="$TMP/fs_config" \
    --file-contexts="$TMP/file_contexts" \
    "$TMP/new.img" "$TMP/files" > "$TMP/mkfs.log" 2>&1 || {
        tail -5 "$TMP/mkfs.log"
        stop "mkfs.erofs failed"
    }

sudo chown "$(id -u):$(id -g)" "$TMP/new.img"

# The TV kernel must support every feature of the new image
NEW_FEATURES=$(num "$TMP/new.img" 1104 4)
[ $((NEW_FEATURES & ~FEATURES)) -eq 0 ] ||
    stop "the new image uses a feature the original does not ($NEW_FEATURES, original $FEATURES), so the TV may not read it"


# ---------- Step 6: check the new image ----------
# Extract it again and compare everything with what we wanted.

echo "[6/7] Checking the new image..."

mkdir "$TMP/check"
cp "$HERE/get_meta_fsck.sh" "$TMP/check/"
cp "$FSCK" "$TMP/check/fsck.erofs"

(cd "$TMP/check" && bash get_meta_fsck.sh "$TMP/new.img") > "$TMP/check.log" 2>&1 || {
    tail -5 "$TMP/check.log"
    stop "the new image could not be read back"
}

sudo diff -r --no-dereference "$TMP/files" "$TMP/check/system_extracted" > "$TMP/diff" 2>&1 || {
    head -5 "$TMP/diff"
    stop "file contents differ in the new image"
}

# Same style for both sides: no backslashes, no leading zeros
clean_fs() {
    awk '
        FILENAME == ARGV[1] { have[$1] = 1; next }
        $1 in have {
            mode = $4; caps = $5
            sub(/^0+/, "", mode)
            sub(/0x0*/, "0x", caps)
            line[$1] = $1 " " $2 " " $3 " " mode " " tolower(caps)
        }
        END { for (p in line) print line[p] }
    ' "$TMP/have" "$1" | sort
}
clean_fc() {
    awk '
        FILENAME == ARGV[1] { have[$1] = 1; next }
        { gsub(/\\/, "", $1) }
        $1 in have { line[$1] = $1 " " $2 }
        END { for (p in line) print line[p] }
    ' "$TMP/have" "$1" | sort
}

clean_fs "$TMP/fs_config"                          > "$TMP/fs_want"
clean_fs "$TMP/check/config/system_fs_config"      > "$TMP/fs_got"
clean_fc "$TMP/file_contexts"                      > "$TMP/fc_want"
clean_fc "$TMP/check/config/system_file_contexts"  > "$TMP/fc_got"

diff "$TMP/fs_want" "$TMP/fs_got" > "$TMP/diff" || {
    head -5 "$TMP/diff"
    stop "owners, modes or capabilities differ in the new image"
}
diff "$TMP/fc_want" "$TMP/fc_got" > "$TMP/diff" || {
    head -5 "$TMP/diff"
    stop "SELinux labels differ in the new image"
}


# ---------- Step 7: size ----------

echo "[7/7] Checking the size..."

NEW_SIZE=$(stat -c %s "$TMP/new.img")

# Fill up with zeros to the exact original size
[ "$NEW_SIZE" -le "$SIZE" ] && truncate -s "$SIZE" "$TMP/new.img"
mv "$TMP/new.img" "$NEW"

echo
echo "Files checked:   $(wc -l < "$TMP/have")"
echo "Original image:  $SIZE bytes"
echo "New data:        $NEW_SIZE bytes"
echo "Created:         $NEW"

if [ "$NEW_SIZE" -gt "$SIZE" ]; then
    echo
    echo "WARNING: the new image is $((NEW_SIZE - SIZE)) bytes BIGGER than the original."
    echo "Do not flash it unless the partition is large enough."
    [ "$COMPRESSOR" = "lz4hc" ] && echo "You can try stronger compression: put LEVEL=12 before the command."
    echo "Removing more files also helps."
fi

if [ "$(tail -c 64 "$IMAGE" | head -c 4 | tr -d '\0')" = "AVBf" ]; then
    echo
    echo "WARNING: the original image is protected by Android Verified Boot (AVB)."
    echo "The TV will probably refuse the new image unless verification is disabled"
    echo "or the image is signed again. Sort this out before flashing."
fi
