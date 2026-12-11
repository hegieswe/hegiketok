# Fedora / AlmaLinux (keluarga Red Hat).
ARG BASE=fedora:40
FROM ${BASE}
RUN dnf -y install openssh-server sudo tmux cronie procps-ng iproute passwd \
      shadow-utils hostname which findutils \
 && dnf clean all && rm -f /etc/ssh/ssh_host_*
COPY common/ /usr/local/lab/
EXPOSE 22
ENTRYPOINT ["/usr/local/lab/entrypoint.sh"]
