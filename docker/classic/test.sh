#!/bin/sh
set -eu
tmp=$(mktemp -d)
compose() { docker compose -f docker/classic/compose.yaml -p transfusion-classic-test "$@"; }
cleanup() {
    compose down
    rm -rf "$tmp"
}
trap cleanup EXIT
compose up --build -d --wait
compose cp classic:/etc/ssl/apache2/server.pem "$tmp/ca.pem"
export TRANSFUSION_PASSWORD=transfusion
client() { ./transfusion --password "$@"; }
mkdir -p "$tmp/source/nested folder"
name='café & #100%.bin'
dd if=/dev/urandom of="$tmp/source/nested folder/$name" bs=1024 count=131 2>/dev/null
touch "$tmp/source/.hidden"
for server in ftp://dev@127.0.0.1:2121 ftps://dev@127.0.0.1:2121 ftpsi://dev@127.0.0.1:2990 \
              http://dev@127.0.0.1:8088/dav https://dev@127.0.0.1:8443/dav; do
    scheme=${server%%:*}
    echo "Testing $scheme"
    unset TRANSFUSION_CA_FILE
    case "$scheme" in
        ftps|ftpsi|https)
            if client ls "$server" 2>"$tmp/error"; then exit 1; fi
            grep -i 'certificate verify failed' "$tmp/error"
            export TRANSFUSION_CA_FILE="$tmp/ca.pem"
            ;;
    esac
    if TRANSFUSION_PASSWORD=wrong ./transfusion --password ls "$server"; then exit 1; fi
    base="$server/$scheme"
    client mkdir "$base"
    client put "$tmp/source/nested folder/$name" "$base/$name"
    printf %s "$TRANSFUSION_PASSWORD" | TRANSFUSION_PASSWORD=wrong TF_CLASSIC_STDIN=1 ./transfusion --password entries "$base" |
        python3 -c 'import json, sys; assert json.load(sys.stdin)[0]["name"] == sys.argv[1]' "$name"
    client ls "$base" | grep -Fx "$name"
    client get "$base/$name" "$tmp/copy"
    if client get "$base/missing" "$tmp/copy"; then exit 1; fi
    cmp "$tmp/source/nested folder/$name" "$tmp/copy"
    client clone-file "$base/$name" "$base/duplicate"
    client version-of "$base/duplicate" | python3 -c 'import json, sys; v = json.load(sys.stdin); assert v["etag"] and v["size"] == 131 * 1024, v'
    client move-file "$base/duplicate" "$base/moved"
    client get "$base/moved" "$tmp/duplicate"
    cmp "$tmp/source/nested folder/$name" "$tmp/duplicate"
    client remove-file "$base/moved"
    client -r put "$tmp/source" "$base/tree"
    client -r get "$base/tree" "$tmp/$scheme"
    diff -r "$tmp/source" "$tmp/$scheme"
done
