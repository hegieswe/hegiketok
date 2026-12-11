# Server dengan Docker daemon di dalamnya (docker-in-docker) — untuk panel Docker.
FROM docker:27-dind
RUN apk upgrade --no-cache && apk add --no-cache openssh sudo tmux bash shadow procps iproute2 coreutils \
 && rm -f /etc/ssh/ssh_host_*
COPY common/ /usr/local/lab/
COPY docker/pre-sshd.sh /usr/local/lab/pre-sshd.sh
ENV DOCKER_TLS_CERTDIR=
EXPOSE 22
ENTRYPOINT ["/usr/local/lab/entrypoint.sh"]
