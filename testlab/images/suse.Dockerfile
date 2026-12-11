FROM opensuse/leap:15.6
RUN zypper -n --gpg-auto-import-keys install --no-recommends openssh-server sudo \
      tmux cronie procps iproute2 shadow bash hostname which \
 && zypper clean -a && rm -f /etc/ssh/ssh_host_*
COPY common/ /usr/local/lab/
EXPOSE 22
ENTRYPOINT ["/usr/local/lab/entrypoint.sh"]
