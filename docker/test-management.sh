#!/bin/sh
set -eu
name="tf-actions-$(uuidgen)"
endpoint="http://$(docker compose port rustfs 9000)"
case "$endpoint" in http://127.0.0.1:*) ;; *) exit 1;; esac
cleanup() {
    docker compose exec -T sftp rmdir "/data/home/files/$name-dir" || true
    env -i PATH="$PATH" AWS_ACCESS_KEY_ID=transfusion AWS_SECRET_ACCESS_KEY=transfusion-local \
        AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
        aws --no-cli-pager --region us-east-1 --endpoint-url "$endpoint" s3api delete-object \
        --bucket transfusion --key "$name-dir/" >/dev/null
}
trap cleanup EXIT
TF_MANAGE_BINARY="$PWD/transfusion" TF_MANAGE_NAME="$name" BLOOD_NO_VERDICT_CACHE=1 \
    blood test -k 'manage disposable' --show-output
