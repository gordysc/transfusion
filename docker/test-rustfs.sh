#!/bin/sh
set -eu
tmp=$(mktemp -d)
base="s3://transfusion/test-$(basename "$tmp")"
endpoint="http://$(docker compose port rustfs 9000)"
case "$endpoint" in http://127.0.0.1:*) ;; *) exit 1;; esac
cleanup() {
    rm -rf "$tmp"
    env -i PATH="$PATH" AWS_ACCESS_KEY_ID=transfusion AWS_SECRET_ACCESS_KEY=transfusion-local \
        AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
        aws --no-cli-pager --region us-east-1 --endpoint-url "$endpoint" s3 rm "$base/" --recursive --quiet
}
trap cleanup EXIT
client() { ./transfusion --rustfs "$@"; }
# Exercise the regular profile flow too, with a temporary AWS configuration.
printf '[profile sample]\nregion = us-east-1\nendpoint_url = %s\n' "$endpoint" > "$tmp/config"
printf '[sample]\naws_access_key_id = transfusion\naws_secret_access_key = transfusion-local\n' > "$tmp/credentials"
env -i HOME="$HOME" PATH="$PATH" AWS_CONFIG_FILE="$tmp/config" AWS_SHARED_CREDENTIALS_FILE="$tmp/credentials" \
    ./transfusion --profile sample ls s3://transfusion | grep -F welcome.txt
client mkdir "$base"
client mkdir "$base/empty"
client ls "$base" | grep -Fx 'empty/'
mkdir -p "$tmp/tree/sub" "$tmp/tree/empty"
printf 'sample\000data\n' > "$tmp/tree/sub/snow ☃.bin"
touch "$tmp/tree/zero"
ln -s /etc/hosts "$tmp/tree/link"
client put "$tmp/tree/sub/snow ☃.bin" "$base/single file"
client get "$base/single file" "$tmp/result"
cmp "$tmp/tree/sub/snow ☃.bin" "$tmp/result"
client -r put "$tmp/tree" "$base/tree"
client -r get "$base/tree" "$tmp/restored"
cmp "$tmp/tree/sub/snow ☃.bin" "$tmp/restored/sub/snow ☃.bin"
test -d "$tmp/restored/empty" && test -f "$tmp/restored/zero" && test ! -e "$tmp/restored/link" || exit 1
TRANSFUSION_RUSTFS_BINARY="$PWD/transfusion" TRANSFUSION_RUSTFS_TEST="$base" BLOOD_NO_VERDICT_CACHE=1 blood test -k 'RustFS desktop' --show-output
echo 'RustFS S3 integration passed'
