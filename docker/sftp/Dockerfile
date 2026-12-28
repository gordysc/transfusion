FROM alpine:3.23

RUN apk add --no-cache openssh-server openssh-keygen \
    && adduser -D -H -h /files -s /bin/sh dev \
    && echo 'dev:transfusion' | chpasswd

COPY sshd_config /etc/ssh/sshd_config
COPY start.sh /start.sh
ENTRYPOINT ["/bin/sh", "/start.sh"]
