#!/bin/sh
set -eu
command -v aws >/dev/null || { echo "Install AWS CLI v2 first (brew install awscli)." >&2; exit 1; }
host=$(docker compose port rustfs 9000)
case "$host" in 127.0.0.1:*) ;; *) echo "Expected a loopback RustFS port" >&2; exit 1;; esac
endpoint="http://$host"
local_aws() {
    env -i PATH="$PATH" AWS_ACCESS_KEY_ID=transfusion AWS_SECRET_ACCESS_KEY=transfusion-local \
        AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
        aws --no-cli-pager --region us-east-1 --endpoint-url "$endpoint" "$@"
}
local_aws s3api head-bucket --bucket transfusion >/dev/null 2>/dev/null ||
    local_aws s3api create-bucket --bucket transfusion >/dev/null
if ! local_aws s3api head-object --bucket transfusion --key welcome.txt >/dev/null 2>&1; then
    printf 'Welcome to your local Transfusion S3 bucket!\n' | local_aws s3 cp - s3://transfusion/welcome.txt
fi
mkdir -p .dev/rustfs
printf '%s\n' "${host##*:}" > .dev/rustfs/port
printf 'RustFS ready at %s · s3://transfusion/\n' "$endpoint"
