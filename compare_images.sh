#!/bin/bash
#
# compare_images.sh
# Shows what is really different between two EROFS images:
# header settings, files, owners, modes, capabilities and SELinux labels.
#
# Needs in this folder: get_meta_fsck.sh  fsck.erofs
#
# Run:
#   bash compare_images.sh system.img system_new.img


OLD="$1"
NEW="$2"
HERE="$PWD"
TMP="$HERE/compare_tmp"

stop() {
    echo "ERROR: $1"
    exit 1
}

# Print a list: title, file with the lines
show() {
    echo "$1: $(wc -l < "$2")"
    head -40 "$2" | sed 's/^/    /'
}


# ---------- Step 1: check everything first ----------

[ -f "$OLD" ] && [ -f "$NEW" ] || stop "usage: bash compare_images.sh system.img system_new.img"
[ -f get_meta_fsck.sh ] || stop "get_meta_fsck.sh must be in this folder"
[ ! -e "$TMP" ] || stop "$TMP already exists. Remove it first."

if cmp -s "$OLD" "$NEW"; then
    echo "The two images are IDENTICAL, byte for byte."
    exit 0
fi

sudo -v || stop "sudo is needed"
mkdir -p "$TMP/old" "$TMP/new"
trap 'sudo rm -rf "$TMP"' EXIT


# ---------- Step 2: compare the headers ----------

field() {
    od -An -t"$4" -j"$2" -N"$3" "$1" | tr -d ' \n'
}
header() {
    printf '    %-22s %-34s %s\n' "$1" "$(field "$OLD" "$2" "$3" "$4")" "$(field "$NEW" "$2" "$3" "$4")"
}

echo "Header                     ORIGINAL                           NEW"
printf '    %-22s %-34s %s\n' "file size" "$(stat -c %s "$OLD")" "$(stat -c %s "$NEW")"
header "used blocks"      1060 4  u4
header "number of files"  1040 8  u8
header "timestamp"        1048 8  u8
header "UUID"             1072 16 x1
header "features"         1104 4  x4
header "optional features" 1032 4 x4
echo


# ---------- Step 3: extract both images ----------

echo "Extracting both images, please wait..."

for SIDE in old new; do
    cp get_meta_fsck.sh "$TMP/$SIDE/"
    [ -f fsck.erofs ] && cp fsck.erofs "$TMP/$SIDE/"
done
OLD="$(realpath "$OLD")"
NEW="$(realpath "$NEW")"
(cd "$TMP/old" && bash get_meta_fsck.sh "$OLD") > "$TMP/log" 2>&1 || { tail -3 "$TMP/log"; stop "cannot read $OLD"; }
(cd "$TMP/new" && bash get_meta_fsck.sh "$NEW") > "$TMP/log" 2>&1 || { tail -3 "$TMP/log"; stop "cannot read $NEW"; }
echo


# ---------- Step 4: compare the files ----------

for SIDE in old new; do
    awk '{ print $1 }' "$TMP/$SIDE/config/system_fs_config" | sort > "$TMP/$SIDE/names"
    sort "$TMP/$SIDE/config/system_fs_config"     > "$TMP/$SIDE/fs"
    sort "$TMP/$SIDE/config/system_file_contexts" > "$TMP/$SIDE/fc"
done

comm -23 "$TMP/old/names" "$TMP/new/names" > "$TMP/removed"
comm -13 "$TMP/old/names" "$TMP/new/names" > "$TMP/added"

(cd "$TMP" && sudo diff -rq --no-dereference old/system_extracted new/system_extracted) 2>&1 |
    grep -v '^Only in ' | sed 's|old/system_extracted||; s| and new/system_extracted[^ ]*||' > "$TMP/changed"

# Owners, modes, capabilities and labels, only for files in both images
for KIND in fs fc; do
    awk '
        FILENAME == ARGV[1] { old[$1] = $0; next }
        ($1 in old) && old[$1] != $0 { print "was: " old[$1] "   now: " $0 }
    ' "$TMP/old/$KIND" "$TMP/new/$KIND" > "$TMP/$KIND.diff"
done

show "Removed files"                         "$TMP/removed"
show "Added files"                           "$TMP/added"
show "Files with different content"          "$TMP/changed"
show "Different owner, mode or capabilities" "$TMP/fs.diff"
show "Different SELinux label"               "$TMP/fc.diff"
echo

if [ -s "$TMP/removed" ] || [ -s "$TMP/added" ] || [ -s "$TMP/changed" ] ||
   [ -s "$TMP/fs.diff" ] || [ -s "$TMP/fc.diff" ]; then
    echo "RESULT: the lists above are the real differences. They should match your own changes."
else
    echo "RESULT: same files, owners, modes, capabilities and labels."
    echo "Only the way the data is packed is different."
fi
