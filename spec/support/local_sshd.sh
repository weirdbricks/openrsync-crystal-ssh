#!/bin/sh
# Starts a throwaway sshd with stock rsync on 127.0.0.1, so the opt-in
# real-host spec can be run without a remote machine.
#
# The container is a real ssh server reached by a real ssh client over a real
# login shell, which is what the opt-in spec needs: the stand-in in the suite
# can imitate ssh joining the remote words, but only a login shell proves the
# core's quoting survives the split.
#
#   sh spec/support/local_sshd.sh          # build, start, print the exports
#   sh spec/support/local_sshd.sh stop     # remove the container
#
# The key must be one the ssh client offers; `OPENRSYNC_SSH_KEY` names it and
# defaults to `~/.ssh/id_ed25519.pub`, whose private half `ssh` then uses.
set -eu

name=openrsync-ssh-sshd
port=${OPENRSYNC_SSH_PORT:-2223}
key=${OPENRSYNC_SSH_KEY:-$HOME/.ssh/id_ed25519.pub}
image=openrsync-ssh-sshd:local

if [ "${1:-}" = stop ]; then
  docker rm -f "$name" >/dev/null 2>&1 || true
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$key" "$work/authorized_keys"
chmod 644 "$work/authorized_keys"

cat >"$work/Dockerfile" <<'EOF'
FROM ubuntu:24.04
RUN apt-get update -qq && apt-get install -y -qq rsync openssh-server >/dev/null \
 && rm -rf /var/lib/apt/lists/*
# A non-root account, so the transfer does not quietly work only because root
# ignores the permission bits a tree comparison checks.
RUN useradd -m -s /bin/bash labros \
 && mkdir -p /home/labros/.ssh /run/sshd \
 && chmod 700 /home/labros/.ssh
COPY authorized_keys /home/labros/.ssh/authorized_keys
RUN chown -R labros:labros /home/labros/.ssh \
 && chmod 600 /home/labros/.ssh/authorized_keys \
 && ssh-keygen -A
EXPOSE 22
CMD ["/usr/sbin/sshd", "-D", "-e"]
EOF

docker build -q -t "$image" "$work" >/dev/null
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" -p "127.0.0.1:$port:22" "$image" >/dev/null

# A host key left over from an earlier container is a different key, and
# `accept-new` fails rather than trust it.
known=${OPENRSYNC_SSH_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}
if [ -f "$known" ]; then
  ssh-keygen -f "$known" -R "[127.0.0.1]:$port" >/dev/null 2>&1 || true
fi

# Wait for the listener rather than sleeping a fixed span: a slow first start
# would otherwise hand the spec a refused connection.
i=0
until docker logs "$name" 2>&1 | grep -q "Server listening on .* port 22"; do
  i=$((i + 1))
  if [ $i -ge 50 ]; then
    echo "sshd did not come up; see: docker logs $name" >&2
    exit 1
  fi
  sleep 0.2
done

cat <<INFO
started $name on 127.0.0.1:$port; run the opt-in spec with:

OPENRSYNC_SSH_HOST=labros@127.0.0.1 OPENRSYNC_SSH_PORT=$port \\
  OPENRSYNC_SSH_IDENTITY=${key%.pub} OPENRSYNC_SSH_PATH=/tmp \\
  crystal run spec/all_spec.cr

stop it with: sh $0 stop
INFO
