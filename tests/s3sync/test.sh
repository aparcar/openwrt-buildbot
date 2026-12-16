#!/bin/sh
# Tests for scripts/s3sync.sh against a local S3 server.
# Needs rclone and moto_server (pip install "moto[server]").

# checks are passed as strings and evaluated later, on purpose
# shellcheck disable=SC2016,SC2034

set -eu

here=$(cd "$(dirname "$0")" && pwd)
sync="$here/../../scripts/s3sync.sh"
work=$(mktemp -d)
port=${S3SYNC_TEST_PORT:-5599}
fails=0

moto_server -p "$port" > "$work/moto.log" 2>&1 &
moto=$!
trap 'kill $moto 2>/dev/null; rm -rf "$work"' EXIT

export AWS_ENDPOINT_URL="http://127.0.0.1:$port"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1
export NO_PROXY="127.0.0.1${NO_PROXY:+,$NO_PROXY}" no_proxy="127.0.0.1${no_proxy:+,$no_proxy}"
export RCLONE_S3_PROVIDER=Other RCLONE_S3_ENV_AUTH=true
export RCLONE_S3_ENDPOINT="$AWS_ENDPOINT_URL" RCLONE_S3_REGION=us-east-1

i=0
until rclone mkdir :s3:test-bucket 2>/dev/null; do
	i=$((i + 1))
	[ $i -lt 50 ] || { echo "S3 test server did not start"; cat "$work/moto.log"; exit 1; }
	sleep 0.2
done

# read an object, prints nothing if it is missing
get() { rclone cat ":s3:test-bucket/$1" 2>/dev/null || true; }
exists() { [ -n "$(rclone lsf ":s3:test-bucket/$1" 2>/dev/null)" ]; }

ok() { echo "ok - $1"; }
fail() { echo "not ok - $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

# a small build output tree like bin/targets/<t>/<st>
build() {
	b="$work/bin"
	rm -rf "$b"
	mkdir -p "$b/packages" "$b/kmods/$1"
	printf 'image %s\n' "$2" > "$b/openwrt-x86-64-generic.img"
	printf 'unchanged\n' > "$b/openwrt-x86-64-generic.manifest"
	printf 'pkg a\n' > "$b/packages/a_1.0.apk"
	printf 'index %s\n' "$2" > "$b/packages/packages.adb"
	printf 'kmod %s\n' "$1" > "$b/kmods/$1/kmod-foo.apk"
	printf 'kmod index %s\n' "$1" > "$b/kmods/$1/packages.adb"
	(cd "$b" && find . -type f ! -name 'sha256sums*' | sed 's|^\./||' | sort |
		xargs sha256sum | sed 's/  / */' > sha256sums)
	printf 'signature\n' > "$b/sha256sums.sig"
}

run() {
	"$sync" "$@" > "$work/log" 2>&1 || { cat "$work/log"; return 1; }
}

copied() { grep -c ': Copied' "$work/log" || true; }
uploaded() { grep ': Copied' "$work/log" | grep -vc 'server-side' || true; }
order() { grep ': Copied' "$work/log" | sed 's/.*INFO  : \([^:]*\):.*/\1/'; }

echo "# in-place"
remote=s3://test-bucket/snapshots/targets/x86/64
r=snapshots/targets/x86/64
build 6.12.1 one
run "$work/bin" "$remote"
check "initial upload copies all 8 files and the history entry" '[ "$(copied)" -eq 9 ]'
check "data before indexes" \
	'[ "$(order | grep -n packages.adb | head -1 | cut -d: -f1)" -gt "$(order | grep -n a_1.0.apk | cut -d: -f1)" ]'
check "sha256sums last" '[ "$(order | tail -1)" = sha256sums ] || [ "$(order | tail -1)" = sha256sums.sig ]'

touch "$work/bin/"*
run "$work/bin" "$remote"
check "unchanged build is skipped" 'grep -q "identical, nothing to upload" "$work/log"'

build 6.12.1 two
run "$work/bin" "$remote"
check "changed build uploads image, index and sums only" '[ "$(copied)" -eq 4 ]'
check "unchanged manifest not uploaded" '! order | grep -q manifest'
check "remote image updated" '[ "$(get $r/openwrt-x86-64-generic.img)" = "image two" ]'

echo "# history"
check "every published sha256sums kept by hash" '[ "$(rclone lsf :s3:test-bucket/$r/.sums/ | wc -l)" -eq 2 ]'
h=$(sha256sum < "$work/bin/sha256sums" | cut -d' ' -f1)
check "history entry matches sha256sums" '[ "$(get $r/.sums/$h)" = "$(get $r/sha256sums)" ]'
mime() { rclone lsjson --stat ":s3:test-bucket/$1" 2>/dev/null | sed -n 's/.*"MimeType": *"\([^"]*\)".*/\1/p'; }
check "packages.adb is not guessed as Ada source" '[ "$(mime $r/packages/packages.adb)" = application/octet-stream ]'
check "sha256sums is text" '[ "$(mime $r/sha256sums)" = text/plain ]'

echo "# sources"
mkdir -p "$work/dl"
printf aaa > "$work/dl/a.tar.xz"
printf bbb > "$work/dl/b.tar.xz"
printf AAA | rclone rcat :s3:test-bucket/sources/a.tar.xz
printf 'a.tar.xz\nb.tar.xz\n' > "$work/list"
run "$work/dl" s3://test-bucket/sources "$work/list"
check "same size source not replaced" '[ "$(get sources/a.tar.xz)" = AAA ]'
check "missing source uploaded" '[ "$(get sources/b.tar.xz)" = bbb ]'

if [ "$fails" -ne 0 ]; then
	echo "$fails failed"
	exit 1
fi
echo "all tests passed"
