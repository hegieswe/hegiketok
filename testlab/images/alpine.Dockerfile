FROM alpine:3.20
RUN apk add --no-cache openssh sudo tmux bash shadow procps iproute2 coreutils \
 && rm -f /etc/ssh/ssh_host_*
COPY common/ /usr/local/lab/
EXPOSE 22
ENTRYPOINT ["/usr/local/lab/entrypoint.sh"]
