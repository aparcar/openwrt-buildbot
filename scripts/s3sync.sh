#!/bin/sh
# Upload build output to S3 with rclone, transferring only what changed.
#
#   s3sync.sh LOCAL_DIR s3://bucket/prefix
#   s3sync.sh LOCAL_DIR s3://bucket/prefix FILES_FROM
#
# Change detection is left to rclone: with --checksum it compares size and
# MD5 of every local file with the object listing (the ETag, or the
# md5chksum metadata rclone stores on multipart uploads). File times are
# ignored, so a fresh build of unchanged files uploads nothing.
#
# The layout follows the Debian archive: files are only added or replaced,
# never deleted here, and the indexes describing them switch last. Uploads
# run in three passes, so a client never gets an index listing a file that
# is not there yet:
#   1. data files (images, packages, ...)
#   2. indexes in subdirectories and their signatures (Packages*,
#      packages.adb*, index.json, profiles.json, kmods/*/sha256sums*)
#   3. a copy of sha256sums named by its hash, PREFIX/.sums/<sha256>, then
#      the top level sha256sums and its signatures
# Files dropped from a build stay, so clients holding an older index can
# still download what it names. The .sums/ copies record every published
# sha256sums, so a separate cleanup with a key that may delete can remove
# files no index from its grace period lists (Debian keeps them 36 hours).
# If the remote sha256sums equals the local one, nothing is done.
#
# The FILES_FROM form uploads the files named in FILES_FROM that are missing
# remotely or differ in size, like rsync --size-only, without listing the
# bucket. It is meant for the large, append-only source archive bucket.
#
# Endpoint and credentials come from AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID,
# AWS_SECRET_ACCESS_KEY and AWS_DEFAULT_REGION. A destination that is not an
# s3:// URL is passed to rclone as is.

set -eu

[ $# -eq 2 ] || [ $# -eq 3 ] || { sed -n '4,5p' "$0" | sed 's/^#   //' >&2; exit 1; }

dir=${1%/}
remote=${2%/}
case "$remote" in s3://*) remote=":s3:${remote#s3://}" ;; esac

export RCLONE_S3_PROVIDER="${RCLONE_S3_PROVIDER:-Other}"
export RCLONE_S3_ENV_AUTH=true
export RCLONE_S3_NO_CHECK_BUCKET=true
export RCLONE_S3_ENDPOINT="${AWS_ENDPOINT_URL:-${RCLONE_S3_ENDPOINT:-}}"
export RCLONE_S3_REGION="${AWS_DEFAULT_REGION:-${RCLONE_S3_REGION:-}}"

# source archives and .sums/<hash> never change under their name, build
# output may be replaced by the next build
IMMUTABLE="Cache-Control: public, max-age=31536000, immutable"
SHORT="Cache-Control: public, max-age=60, stale-while-revalidate=300, stale-if-error=86400"

# rclone guesses types from the extension (packages.adb would become Ada
# source), so the few names that matter get theirs explicitly
TEXT="Content-Type: text/plain"
BINARY="Content-Type: application/octet-stream"

rc() {
	rclone --transfers 16 --checkers 32 --stats 60s --stats-one-line -v "$@"
}

# only the files named in $1, without listing the bucket
copy_list() {
	list=$1
	shift
	[ -s "$list" ] || return 0
	rc copy --checksum --no-traverse --files-from-raw "$list" "$@" \
		"$dir/" "$remote/"
}

# indexes below the top level, find(1) predicates narrow the selection
list_indexes() {
	(cd "$dir" && find . -type f \( -name 'Packages*' -o -name 'packages.adb*' \
		-o -name index.json -o -name profiles.json -o -name 'sha256sums*' \) \
		! -path './sha256sums*' "$@" | sed 's|^\./||' | sort)
}

if [ $# -eq 3 ]; then
	rc copy --files-from-raw "$3" --size-only --no-traverse \
		--header-upload "$IMMUTABLE" "$dir/" "$remote/"
	exit 0
fi

[ -s "$dir/sha256sums" ] || { echo "$dir/sha256sums missing or empty" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if rclone cat "$remote/sha256sums" > "$tmp/remote-sha256sums" 2>/dev/null &&
   cmp -s "$tmp/remote-sha256sums" "$dir/sha256sums"; then
	echo "remote sha256sums is identical, nothing to upload"
	exit 0
fi

# 1. data
rc copy --checksum --fast-list \
	--filter '- Packages*' --filter '- packages.adb*' \
	--filter '- index.json' --filter '- profiles.json' \
	--filter '- sha256sums*' --header-upload "$SHORT" "$dir/" "$remote/"

# 2. indexes below the top level
list_indexes -name '*.adb' > "$tmp/adb"
list_indexes \( -name Packages -o -name sha256sums \) > "$tmp/text"
list_indexes ! -name '*.adb' ! -name Packages ! -name sha256sums > "$tmp/other"
copy_list "$tmp/adb" --header-upload "$SHORT" --header-upload "$BINARY"
copy_list "$tmp/text" --header-upload "$SHORT" --header-upload "$TEXT"
copy_list "$tmp/other" --header-upload "$SHORT"

# 3. the history entry first, so the cleanup knows every published version
hash=$(sha256sum "$dir/sha256sums" | cut -d' ' -f1)
rc copyto --checksum --header-upload "$IMMUTABLE" --header-upload "$TEXT" \
	"$dir/sha256sums" "$remote/.sums/$hash"

(cd "$dir" && find . -maxdepth 1 -type f -name 'sha256sums*' |
	sed 's|^\./||' | sort) > "$tmp/sums"
copy_list "$tmp/sums" --header-upload "$SHORT" --header-upload "$TEXT"
