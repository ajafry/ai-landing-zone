#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl gnupg git python3 python3-venv python3-pip libicu70
install -d -m 0755 /etc/apt/keyrings
curl --fail --silent --show-error https://packages.microsoft.com/keys/microsoft.asc |
  gpg --dearmor --yes -o /etc/apt/keyrings/microsoft.gpg
printf '%s\n' 'deb [arch=amd64 signed-by=/etc/apt/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/azure-cli/ jammy main' > /etc/apt/sources.list.d/azure-cli.list
apt-get update
apt-get install -y azure-cli
useradd --user-group --create-home --shell /bin/bash runner
install -d -o runner -g runner -m 0750 /opt/actions-runner
package=/var/tmp/foundry-runner-package.tar.gz
curl --fail --silent --show-error --location \
  'https://github.com/actions/runner/releases/download/v__VERSION__/actions-runner-linux-x64-__VERSION__.tar.gz' \
  -o "$package"
printf '%s  %s\n' '__SHA256__' "$package" | sha256sum --check
tar -xzf "$package" -C /opt/actions-runner
rm "$package"
chown -R runner:runner /opt/actions-runner
test "$(id -u runner)" -ne 0
test ! -e /etc/sudoers.d/runner
touch /var/lib/runner-image-ready
