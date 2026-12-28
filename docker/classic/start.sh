#!/bin/sh
set -eu
mkdir -p /etc/ssl/apache2 /var/lib/dav /var/empty
chown apache /var/lib/dav
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost \
    -addext subjectAltName=DNS:localhost,IP:127.0.0.1 \
    -keyout /etc/ssl/apache2/server.key -out /etc/ssl/apache2/server.pem
cat >> /etc/apache2/conf.d/dav.conf <<'CONF'
ServerName localhost
Alias /dav /var/www/dav
<Directory /var/www/dav>
    Dav On
    AuthType Basic
    AuthName Transfusion
    AuthUserFile /etc/apache2/users
    Require valid-user
</Directory>
CONF
for port in 21 990; do
    cat > /tmp/ftp-$port <<CONF
listen=YES
listen_port=$port
anonymous_enable=NO
local_enable=YES
write_enable=YES
chroot_local_user=YES
allow_writeable_chroot=YES
pasv_min_port=32100
pasv_max_port=32109
ssl_enable=YES
force_local_logins_ssl=NO
force_local_data_ssl=NO
rsa_cert_file=/etc/ssl/apache2/server.pem
rsa_private_key_file=/etc/ssl/apache2/server.key
require_ssl_reuse=NO
seccomp_sandbox=NO
CONF
    if [ "$port" = 990 ]; then echo implicit_ssl=YES >> /tmp/ftp-$port; fi
    vsftpd /tmp/ftp-$port &
done
exec httpd -DFOREGROUND
