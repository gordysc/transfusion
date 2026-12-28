FROM alpine:3.23
RUN apk add --no-cache vsftpd apache2 apache2-webdav apache2-ssl apache2-utils apr-util-dbm_gdbm openssl && \
    adduser -D -h /files dev && echo 'dev:transfusion' | chpasswd && \
    htpasswd -bc /etc/apache2/users dev transfusion && \
    mkdir -p /var/www/dav /run/apache2 && chown apache /var/www/dav /run/apache2
COPY start.sh /start.sh
ENTRYPOINT ["sh", "/start.sh"]
