# Ubuntu dengan systemd sebagai PID 1 — untuk panel Services (systemctl,
# journalctl). Termasuk nginx, cron, dan satu unit yang sengaja gagal.
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive container=docker
RUN apt-get update \
 && apt-get install -y --no-install-recommends systemd systemd-sysv dbus \
      openssh-server sudo cron tmux procps iproute2 nginx bash less \
 && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_*
COPY common/ /usr/local/lab/
COPY systemd/ /etc/systemd/system/
RUN systemctl enable lab-init.service backup-nightly.service ssh.service cron.service nginx.service \
 && (systemctl disable ssh.socket || true) \
 && systemctl mask systemd-udevd.service systemd-udevd-kernel.socket \
      systemd-udevd-control.socket getty.target console-getty.service \
      systemd-firstboot.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
