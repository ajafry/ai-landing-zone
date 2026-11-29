#!/bin/bash
set +x
set -euo pipefail
cloud-init status --wait
test -f /var/lib/runner-image-ready
cd /opt/actions-runner
: "${repositoryUrl:?Missing repository URL}"
: "${runnerName:?Missing runner name}"
: "${runnerLabel:?Missing runner label}"
: "${expectedRunnerId:?Missing registration identity check}"
first_install=0
if test -f .runner; then
  python3 -I - "$repositoryUrl" "$runnerName" "$expectedRunnerId" <<'PY'
import json
import sys
with open(".runner", encoding="utf-8") as stream:
    registered = json.load(stream)
if registered.get("gitHubUrl", "").rstrip("/") != sys.argv[1].rstrip("/") or registered.get("agentName") != sys.argv[2]:
    raise SystemExit("Existing runner registration belongs to another repository/name. Stop; do not replace it.")
if str(registered.get("agentId")) != sys.argv[3]:
    raise SystemExit("Guest and GitHub registration IDs differ. Stop and resolve stale/foreign registration explicitly.")
PY
else
  test ! -e /var/lib/runner-service-initialized || { echo 'Previously installed guest has missing registration. Repair/rebuild explicitly; do not reinstall runner-owned code as root.' >&2; exit 1; }
  test "$expectedRunnerId" = 0 || { echo 'The same runner name is already registered elsewhere. Stop; do not replace it.' >&2; exit 1; }
  : "${registrationToken:?Missing protected registration token}"
  sudo -u runner ./config.sh --unattended --url "$repositoryUrl" \
    --token "$registrationToken" --name "$runnerName" --labels "$runnerLabel" --work _work
  first_install=1
fi
unset registrationToken
if test "$first_install" = 1; then
  touch /var/lib/runner-service-initialized
  chmod 0600 /var/lib/runner-service-initialized
  ./svc.sh install runner
fi
test -f .service || { echo 'Existing runner service metadata is missing. Repair/rebuild explicitly; do not run runner-owned installer code as root.' >&2; exit 1; }
service="$(cat .service)"
[[ "$service" =~ ^actions\.runner\.[a-zA-Z0-9_.-]+\.service$ ]]
test "$(systemctl show "$service" --property=User --value)" = runner
group="$(systemctl show "$service" --property=Group --value)"
test -z "$group" || test "$group" = runner
systemctl start "$service"
systemctl is-active --quiet "$service"
test "$(id -u runner)" -ne 0
printf '%s\n' 'RUNNER_SERVICE_STARTED'
