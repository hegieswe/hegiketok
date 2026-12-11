# Debian / Ubuntu. BASE memilih distro; WITH_TMUX=0 membuat server tanpa tmux
# (untuk menguji sesi persisten yang jatuh ke shell biasa).
ARG BASE=debian:12
FROM ${BASE}
ARG WITH_TMUX=1
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssh-server sudo cron procps \
      iproute2 bash less curl ca-certificates vim-tiny \
 && if [ "$WITH_TMUX" = "1" ]; then apt-get install -y --no-install-recommends tmux; fi \
 && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_*
COPY common/ /usr/local/lab/
EXPOSE 22
ENTRYPOINT ["/usr/local/lab/entrypoint.sh"]
