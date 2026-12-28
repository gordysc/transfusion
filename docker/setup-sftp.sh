#!/bin/sh
set -eu
umask 077

dir="$PWD/.dev/sftp"
mkdir -p "$dir"
if [ ! -f "$dir/id_ed25519" ]; then
    ssh-keygen -q -t ed25519 -N '' -C transfusion-dev -f "$dir/id_ed25519"
fi

# Only the client public key goes into Docker. Read the server's public key
# directly from the container instead of trusting whatever answers on the port.
ssh-keygen -y -f "$dir/id_ed25519" > "$dir/id_ed25519.pub"
docker compose exec -T sftp sh -c 'cat > /data/authorized_keys && chmod 644 /data/authorized_keys' < "$dir/id_ed25519.pub"
address=$(docker compose port sftp 22)
host_key=$(docker compose exec -T sftp cat /data/host_ed25519.pub)
printf '[127.0.0.1]:%s %s\n' "${address##*:}" "$host_key" > "$dir/known_hosts"

printf '\nServer       %s\nUsername     dev\nPassword     transfusion\n' "$address"
printf 'Known hosts  %s/known_hosts\nPrivate key  %s/id_ed25519\n' "$dir" "$dir"
