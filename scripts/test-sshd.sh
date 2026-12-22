#!/usr/bin/env bash
# A throwaway ssh server for the UI tests that answer ssh's prompts (testCtrlCLeavesSSHPrompt and
# testSSHPromptsTakeTyping in TernUITests).
#
# Usage: scripts/test-sshd.sh [port]        (default 2222; stop it with Ctrl-C)
#
# It listens on 127.0.0.1 only and gives nobody a shell on this Mac: the only login it accepts is
# a key made for this run, and every login runs the small echo program below, whatever command was
# asked for. The key has a passphrase, so the test can type one. Host key, client key and
# configuration live in a temporary directory that is deleted when the server stops.
#
# The Simulator can read the Mac's files, so the test hands the key to the app by path:
# /tmp/tern-test-sshd/client_key (passphrase: tern-test).

set -euo pipefail
PORT="${1:-2222}"
DIR=/tmp/tern-test-sshd

if [[ -e "$DIR" ]]; then
  echo "$DIR exists: another test server is running, or one was killed. Stop it or delete the folder." >&2
  exit 1
fi
mkdir -m 700 "$DIR"
trap 'rm -rf "$DIR"' EXIT

ssh-keygen -q -t ed25519 -N '' -C tern-test-host -f "$DIR/host_key"
ssh-keygen -q -t ed25519 -N 'tern-test' -C tern-test-client -f "$DIR/client_key"
cp "$DIR/client_key.pub" "$DIR/authorized_keys"

# What a login gets: announce, then repeat each line until "bye". Ctrl-C is caught and reported, so
# a test can tell that the byte crossed the connection instead of killing ssh on the phone.
cat > "$DIR/session.sh" <<'SESSION'
#!/bin/bash
trap 'echo; echo "remote-caught-ctrl-c"' INT
echo "remote-ready"
while true; do
  IFS= read -r line || { [[ $? -gt 128 ]] && continue; break; }
  [[ "$line" == bye ]] && break
  echo "remote-heard:$line"
done
echo "remote-done"
SESSION
chmod 700 "$DIR/session.sh"

cat > "$DIR/sshd_config" <<CONFIG
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/host_key
PidFile $DIR/sshd.pid
AuthorizedKeysFile $DIR/authorized_keys
StrictModes no
UsePAM no
PubkeyAuthentication yes
PasswordAuthentication yes
KbdInteractiveAuthentication no
ForceCommand $DIR/session.sh
PermitTTY yes
PermitUserRC no
AllowTcpForwarding no
AllowAgentForwarding no
AllowStreamLocalForwarding no
X11Forwarding no
PrintMotd no
PrintLastLog no
CONFIG

echo "Test ssh server on 127.0.0.1:$PORT. Key: $DIR/client_key (passphrase tern-test). Ctrl-C stops it."
# Not exec: the trap above has to outlive sshd to clean up.
/usr/sbin/sshd -D -e -f "$DIR/sshd_config"
