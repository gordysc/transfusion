#!/bin/sh
set -eu

mkdir -p /data/home/files
chown dev:dev /data/home/files
if [ ! -f /data/host_ed25519 ]; then
    ssh-keygen -q -t ed25519 -N '' -f /data/host_ed25519
    echo 'Welcome to the Transfusion development server.' > /data/home/files/welcome.txt
    chown dev:dev /data/home/files/welcome.txt
fi

exec /usr/sbin/sshd -D -e
