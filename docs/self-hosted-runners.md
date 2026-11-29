# Private persistent Linux runner

After Azure and GitHub login, **one guided command sets up the runner**. It asks one question at a time and handles the infrastructure, runner download, checksum, registration, service and OIDC configuration.

This replaces the retired ephemeral-runner experiment. **Do not recreate its GitHub App, private key, vault, controller or worker pool.** That experiment's Azure networking, GitHub App/environment and unused keys have been cleaned up. The Foundry resources, Bastion, jumpbox and application repository were retained.

## What this creates

| Location | New resources |
| --- | --- |
| `rg-<workload>-<suffix>-runner` | One private Ubuntu 22.04 VM, private NIC, 64-GB Standard SSD, and an unattached GitHub OIDC deployment identity |
| Existing hub resource group | One `snet-runner` subnet, NSG, route table and separate `github-runner-egress` Firewall rule collection group |
| Existing spoke resource group | One runner-to-private-endpoint HTTPS NSG rule and Foundry User assignment on the existing project |
| Your private GitHub repository | One persistent Linux runner, one branch-restricted environment and five nonsecret environment variables |

For the existing `ai` / `l7x2q9` configuration, the only new resource group is **`rg-ai-l7x2q9-runner`**. Networking additions use the existing **`rg-ai-l7x2q9-hub`** and **`rg-ai-l7x2q9-spoke`** groups.

The runner has no public IP and accepts SSH only from the existing Bastion. It connects **outbound** to GitHub through the Firewall; GitHub does not open an inbound connection to it. Foundry stays private. The deployment identity is **not attached to the VM** and gets no subscription/resource-group Owner or Contributor role.

The runner's HTTPS allowlist includes `releases.astral.sh` and `raw.githubusercontent.com` for the `setup-uv` version manifest. Setting `download-from-astral-mirror: false` selects GitHub for binary downloads but does not eliminate manifest requests to the Astral mirror.

Application-specific package feeds also need approved outbound HTTPS access. For an application using `https://packagefeedproxy.microsoft.io/pypi/simple`, inspect both its `uv.lock` download URLs and their redirects. This feed can serve packages through an Azure Artifacts host and redirect downloads to `*.vsblob.vsassets.io`; allowing `packages.microsoft.com` or PyPI does not cover those hosts. The version-controlled `infra\runner.config.default.json` includes these targets for the reference application's `ms-feed-25` feed. Review them before initial setup and retain the required additions in the saved `infra\runner.config.local.json`:

```json
"additionalFqdns": [
  "packagefeedproxy.microsoft.io",
  "ms-feed-25.pkgs.visualstudio.com",
  "*.vsblob.vsassets.io"
]
```

These settings are merged into the runner-subnet HTTPS rule, not inbound rules or other subnets. The storage wildcard accommodates rotating artifact hosts. If a different feed is used, remove unneeded defaults and approve its actual hosts instead; changing an index setting alone does not rewrite an existing lockfile. Existing setups read the saved local configuration rather than automatically merging changed defaults. Editing this JSON does not itself update Azure. Normal setup reruns all incremental deployment stages; do not rerun it merely to retry a failed application workflow after a targeted Firewall repair.

## Before starting

Use Windows PowerShell **7.2+**, Azure CLI **2.76+**, GitHub CLI and Windows OpenSSH (`ssh-keygen`). The existing Foundry deployment must have completed, with its matching `infra\config.local.json` retained.

Your Azure login needs permission to create the separate resource group, VM/identity, the listed hub/spoke networking additions and the project role assignment. The existing Azure Owner login can do this; the script does not grant itself additional permission.

Your GitHub login must administer the private application repository. **Private deployment environments require GitHub Pro, Team or Enterprise.** Required reviewers/wait timers for private environments require an eligible Enterprise plan; this setup does not pretend to configure unsupported approval gates.

Do not concurrently change this dedicated environment or runner resources from another terminal while setup is running.

Use a trusted, private, non-fork repository. Do not route untrusted pull requests or fork code onto this runner.

Starting the runner makes it eligible for already-queued jobs. Cancel unwanted queued deployments or pause their workflows before approving setup; setup itself does not dispatch a workflow.

## Setup: one action per step

### Step 1 - Open PowerShell in the landing-zone checkout

Open PowerShell 7 in this repository's root directory, containing `README.md`, `infra` and `scripts`.

### Step 2 - Sign in to Azure

Skip this step if your Azure CLI login is already valid.

```powershell
az login
```

Complete the Microsoft sign-in dialog.

### Step 3 - Select your deployment subscription

```powershell
az account set --subscription "Workloads"
```

Replace `Workloads` if your subscription has another name. This selects context; it creates nothing.

### Step 4 - Check the selected subscription

```powershell
az account show --output table
```

The subscription name must be the one containing your existing hub/spoke groups. If it is wrong, repeat Step 3 with the correct name.

### Step 5 - Sign in to GitHub

Skip this step if GitHub CLI already has the correct administrator login.

```powershell
gh auth login --hostname github.com --git-protocol https --web --scopes repo
```

Follow GitHub CLI's browser sign-in instructions. This credential stays on your administrator machine, not the runner VM.

### Step 6 - Start the guided setup

```powershell
.\scripts\Setup-Runner.ps1
```

There are no separate network/platform/access commands to assemble. Nothing in Azure or GitHub changes before the final `DEPLOY` confirmation.

The disk defaults to 64 GB. For a larger disk on the **first** setup, add `-OsDiskSizeGB 128` to this same command. Reruns keep the saved size; setup does not implicitly resize/rebuild an existing VM.

### Step 7 - Answer prompt 1: repository

Enter your private application repository, for example:

```text
ajafry/pvt-foundry-prompt-agent
```

Use the application repository, **not** this landing-zone repository.

### Step 8 - Answer prompt 2: trusted branch

Press Enter for `main`, or enter your actual deployment branch.

Only this branch will be allowed to use the deployment environment's OIDC identity.

### Step 9 - Answer prompt 3: workflow path

Press Enter for:

```text
.github/workflows/deploy-foundry-agent.yml
```

**The filename and case must match the real file.** Do not enter `deploy.yml` if your file is `deploy-foundry-agent.yml`. The script verifies the file exists on the selected branch; it does not create or overwrite it.

### Step 10 - Answer prompt 4: environment

Press Enter for `foundry-private`.

Setup creates a new environment with an exact trusted-branch policy. If that environment already exists, setup verifies its policy and **does not reset its reviewers or other protections**. A restricted environment with no branch entries can resume an interrupted setup: after approval, only your selected branch entry is added. Other conflicting policies cause a clear stop; choose a new dedicated name rather than weakening them.

### Step 11 - Answer prompt 5: runner label

Press Enter for `foundry-private`.

Your deployment job's `runs-on` must include this label.

### Step 12 - Answer prompt 6: VM size

Press Enter for `Standard_D2s_v4`, or enter another suitable size.

Setup checks Linux x64, Gen2, host encryption, Trusted Launch, regional SKU restrictions and vCPU quota. An unavailable size stops setup before deployment. Availability checks cannot guarantee Azure capacity at allocation time.

### Step 13 - Answer prompt 7: administrator username

Press Enter for `runneradmin`.

This is the Bastion SSH administrator. Jobs run as the separate non-root `runner` account, not this administrator.

### Step 14 - Answer prompt 8: runner subnet

Press Enter for `10.10.3.0/27` with the current landing zone.

If your hub uses different addressing, enter a free subnet inside that hub. Setup rejects overlap with existing subnets. Reruns preserve the existing runner subnet.

### Step 15 - Answer prompt 9: SSH key path

Press Enter for the displayed `...\.ssh\foundry-runner` path.

After deployment approval, setup generates a new RSA key pair if neither file exists. An existing pair is reused, never overwritten. A half-existing pair causes a stop. The private key stays local; only its public key goes to Azure.

### Step 16 - Read the resource plan

Check these concrete items, not raw ARM JSON:

| Item | Expected for the current landing zone |
| --- | --- |
| Subscription/region | Your selected subscription / `westus3` |
| New group | `rg-ai-l7x2q9-runner` |
| New VM | `vm-ai-l7x2q9-runner`, one VM, no public IP |
| Hub/spoke changes | Only the additions listed at the start of this guide |
| GitHub target | `ajafry/pvt-foundry-prompt-agent`, your chosen branch/environment |
| Azure permissions | Foundry User on the existing project; no Azure identity on the VM |

This VM and disk incur ongoing charges while idle. The displayed plan is **not a live cost quote**.

### Step 17 - Approve the deployment

Type `DEPLOY` only if Step 16 matches your intent.

Anything else cancels without Azure/GitHub changes or local configuration writes.

### Step 18 - Wait for the completion message

Setup performs previews and deployment automatically. Each preview must contain only the approved resource creations/updates, no deletions and no warning/skipped-resource diagnostics.

Success ends with:

```text
SETUP COMPLETE: runner-ai-l7x2q9 is online in GitHub; private VM and disk verified.
```

VM provisioning alone is **not** success: setup also checks disk export networking, actual guest command execution and GitHub online status. Ubuntu package installation can take several minutes.

If setup stops, use the specific failure guidance below. Do not repeat the retired ephemeral-runner commands.

### Step 19 - Check the GitHub runner list

In your **application repository**, open **Settings > Actions > Runners**.

Expect `runner-ai-l7x2q9`, Linux/x64, label `foundry-private`, with **Idle** or **Active** status rather than Offline. You do not need to click New self-hosted runner or copy its manual registration commands.

## Connect your existing deployment workflow

Keep your existing `deploy-foundry-agent.yml` and its application deployment logic. Change the **existing deployment job**, not an invented second job.

### Step 20 - Update that job's runner selection

Set:

```yaml
runs-on: [self-hosted, linux, x64, foundry-private]
```

Use your chosen custom label if different.

### Step 21 - Set that job's environment

Set:

```yaml
environment: foundry-private
```

Use the exact environment name entered in setup. Without it, the GitHub OIDC subject will not match Azure's trust.

Setup reads the repository's GitHub OIDC configuration and uses its reported subject prefix. When immutable subjects are enabled, this includes owner and repository IDs (`repo:OWNER@OWNER_ID/REPOSITORY@REPOSITORY_ID:environment:ENVIRONMENT`), not just names. An `AADSTS700213` error means the presented subject does not match an existing credential; compare it with the deployment identity's `github-deployment` credential. Repair an outdated credential explicitly rather than disabling immutable subjects or using interactive login on the runner. Existing conflicting trust still blocks setup, and custom subject templates require a separate reviewed configuration.

### Step 22 - Enable OIDC for that job

Merge these permissions with any other genuinely required job permissions:

```yaml
permissions:
  contents: read
  id-token: write
```

### Step 23 - Configure the Azure login step

Use environment **variables**, not a new client secret:

```yaml
- uses: azure/login@7184910d9eb2b1c5e48f7073824a90609bb9b6d6 # v2
  with:
    client-id: ${{ vars.AZURE_CLIENT_ID }}
    tenant-id: ${{ vars.AZURE_TENANT_ID }}
    subscription-id: ${{ vars.AZURE_SUBSCRIPTION_ID }}
```

Setup also creates `AZURE_AI_PROJECT_ENDPOINT` and `PRIVATE_ENDPOINT_CIDR`. Pass the project endpoint to your application's existing deployment code as that code expects it.

For the reference tennis application, map the endpoint and application variables under the deployment job's existing `env`:

```yaml
env:
  FOUNDRY_PROJECT_ENDPOINT: ${{ vars.AZURE_AI_PROJECT_ENDPOINT }}
  FOUNDRY_MODEL_DEPLOYMENT_NAME: ${{ vars.FOUNDRY_MODEL_DEPLOYMENT_NAME }}
  FOUNDRY_AGENT_NAME: ${{ vars.FOUNDRY_AGENT_NAME }}
```

In that repository's **Settings > Environments > foundry-private > Environment variables**, set `FOUNDRY_AGENT_NAME` to `tennis-agent` and `FOUNDRY_MODEL_DEPLOYMENT_NAME` to an existing model deployment name. Foundry agent names must start/end with alphanumeric characters, use only alphanumeric characters or internal hyphens, and contain at most 63 characters; `tennis_agent` is not valid. The Python module remains `tennis_agent`. These two application variables are not created or overwritten by runner setup.

### Step 24 - Commit your workflow change through your normal branch review process

The change must reach the trusted deployment branch before it can use the environment. Setup does not push or modify your repository.

## Optional smoke check before running the application deployment

### Step 25 - Add the supplied smoke workflow to the application repository

Copy `examples\runner-smoke.yml` into that repository as `.github/workflows/runner-smoke.yml`. It is separate from your existing deployment workflow.

Its example uses `main`, `foundry-private` and the same custom label. Adjust those names if you chose different values. It uses a job-specific Azure authentication directory, disables persisted checkout credentials and removes that job's Azure authentication files afterwards. Apply the same pattern to your deployment job; it is **not a full VM cleanup**.

### Step 26 - Commit the smoke workflow to your trusted branch

Use your normal branch review process.

### Step 27 - Run the smoke workflow manually

In the application repository's **Actions** tab, select **Private runner smoke check**, then **Run workflow** on your trusted branch.

### Step 28 - Check its result

The job must show a successful Azure OIDC login and:

```text
OIDC login succeeded; private DNS and TLS/443 verified. Agent invocation is a separate check.
```

This verifies runner execution, login and private network reachability. It does **not** deploy an agent, test all application permissions or fix the separately reported Foundry agent identity/blueprint warning.

## If setup stops

| Message/problem | What it means and what to do |
| --- | --- |
| Workflow not found | Check the actual filename on the trusted branch. Rerun setup and correct prompt 3; keep `deploy-foundry-agent.yml` if that is your file. |
| Existing environment conflicts | Its policy is not exactly the selected branch, or spelling differs. Inspect **Settings > Environments**; use a new dedicated environment name. Existing protections are not overwritten. |
| Existing environment variable conflicts | It points to another identity/subscription/project. Choose a new dedicated environment rather than overwriting another deployment's variables. |
| SKU/quota/EncryptionAtHost preflight fails | Quota shortages report current usage, limit and additional vCPUs required. An unverifiable quota reports missing or invalid data separately. Resolve the named prerequisite before deployment, or select a supported size. The script does not secretly disable host encryption or request quota on your behalf. |
| Setup stops just after SSH key creation | The key pair and local settings may already be saved. Keep them and rerun setup; existing complete key pairs are reused, not overwritten. Every Azure stage must pass its JSON what-if before that stage is applied. |
| What-if includes existing resources marked `Ignore` | Existing resources outside the runner template are left untouched. An `Ignore` entry for a planned runner resource still blocks deployment, as do deletions and unresolved diagnostics. |
| VM bootstrap metadata validation fails | Stop and compare the saved runner version/SHA256 with the successful platform deployment. Missing tags can be corrected without rebuilding only after confirming that evidence. Updating tags does not install or upgrade runner software. |
| Preview incomplete / `NestedDeploymentShortCircuited` | Azure did not analyze all resources. Setup blocks that stage. Do not treat `status: Succeeded` as deployment approval or bypass the guard. The new design separates resource-group creation and resolves identity principal IDs before access deployment. |
| Deployment allocation fails | Azure capacity may have changed after SKU validation. Keep the saved configuration and inspect the failed deployment; do not blindly create another VM or choose an incompatible size. |
| Guest registration fails | Open the runner VM in Azure portal, then its **Run command** list and inspect `register-persistent-runner`. Check cloud-init/package-download errors and the reported exit code. Do not paste credentials into troubleshooting transcripts. |
| Previous registration is running / outcome uncertain | Inspect that **same** command first. Do not replay it or create a duplicate runner. Rerun setup only after the command has a confirmed terminal result. |
| Status polling fails after registration | Check the existing command and GitHub runner before retrying. A confirmed successful command with its service-start acknowledgement is reused, not re-executed. On Windows, the script passes `$expand` as a separate URL query parameter to avoid shell interpretation of `&`. |
| Guest starts but GitHub stays Offline | Inspect the service log through Bastion and Firewall egress. No inbound GitHub port should be opened. |
| Existing registration belongs elsewhere / IDs differ | Stop. Resolve the stale/foreign registration explicitly; setup deliberately does not use `--replace`. |

After a confirmed, correctable failure, rerun **the same** `.\scripts\Setup-Runner.ps1` command with the saved values. It reuses the key pair, pinned bootstrap release and matching owned resources. It will not move an existing subnet, overwrite conflicting variables, reset environment protections or replay an uncertain guest command.

Local `infra\runner.config.local.json` and `infra\runner-state.local.json` are ignored by Git and contain nonsecret settings/outputs. Keep them for resuming and identifying the exact runner resources. Do not delete them to bypass a conflict.

## Persistent-machine tradeoffs and maintenance

Jobs can leave checkouts, Python environments, caches, logs, files and processes on this VM. They run under the same account and can read/alter that account's runner credentials and later jobs' state. The smoke example's Azure cleanup reduces ordinary credential residue; it does not undo a compromise or create fresh-host isolation.

Only trusted repository writers should control jobs on this machine. Labels and `workflowPath` are **not authorization boundaries**: the path is a preflight check, not a restriction on which repository workflow may request the runner. The environment branch restriction controls OIDC access, not arbitrary execution of other same-repository jobs on the VM.

There is one VM and the existing single Firewall/DNS proxy: outages, reboots and maintenance interrupt jobs. Ubuntu uses platform-managed patching; GitHub's runner can auto-update, while the saved bootstrap version/hash remains pinned for reproducible VM configuration. Monitor service health, free disk space and queued jobs. Rebuild the guest deliberately if isolation or recovery from compromise is needed.

Firewall egress is limited to GitHub, required Azure endpoints, Ubuntu/Microsoft package repositories and Python package hosts, plus explicitly configured additional FQDNs. Ubuntu/Microsoft repository metadata is signature-verified; this is not a claim that every Python package is signed. GitHub's required Azure Blob storage wildcard is an outbound allowance, **not** protection against exfiltration by compromised workflow code.

For maintenance, use the existing Bastion and local SSH key with administrator `runneradmin` (or your chosen username). The non-root service lives in `/opt/actions-runner`. Do not give its `runner` account sudo, Docker socket access or an Azure managed identity.

After connecting, inspect recent service errors with `sudo journalctl --unit='actions.runner.*' --lines=100 --no-pager`. For bootstrap/package errors, separately inspect `sudo tail -n 100 /var/log/cloud-init-output.log`. Reruns verify the existing service runs as `runner`; they do not execute its runner-owned `svc.sh` as root again.

## Removing this replacement later

Retirement must remove both the registered runner and its Azure/network/OIDC additions. It is not part of normal job cleanup.

1. Disable application workflows that select this runner.
2. Wait until its GitHub runner is no longer Active.
3. Remove that specific runner under the application's **Settings > Actions > Runners**.
4. Remove the exact project role assignment recorded in `runner-state.local.json`.
5. Inspect the runner resource group's contents against this guide's resource list.
6. Delete the runner resource group only after confirming it contains no unrelated work.
7. Remove `snet-runner` from the hub after verifying it has no attached NICs.
8. Remove only its dedicated NSG and route table.
9. Remove only Firewall collection group `github-runner-egress`.
10. Remove only endpoint NSG rule `HttpsFromRunner`.
11. Remove the dedicated GitHub environment only after confirming no other workflow needs it.
12. Remove `runnerNetwork` from the local landing-zone configuration.
13. Remove the exact unused local SSH key pair only after confirming no other VM uses it.

Never delete the original hub/spoke groups, Bastion, jumpbox, Foundry resources or original Firewall groups as part of runner retirement.

## Source and local validation

`Setup-Runner.ps1` is the operator entry point. `Deploy-Runner.ps1` and `Initialize-Runner.ps1` are lower-level implementation helpers, not additional manual setup steps. The Bicep entry points separate group metadata, additive networking, VM/OIDC platform and project permissions so unresolved creation outputs do not feed later previews.

Local regression checks are `tests\Runner.Tests.ps1` and the existing `tests\Infrastructure.Tests.ps1`. They do not deploy resources or request a GitHub registration token.

The ARM security scan intentionally accepts one existing Firewall DNS proxy rather than adding a second/public resolver (`CKV_AZURE_182`). Private name resolution and the lab's existing topology are preserved; this is not a high-availability design. `CKV_AZURE_50` is also an intentional exception: the Azure VM guest agent is required for managed Run Command and platform patching; disabling it would break setup.

Official references:

- [GitHub: adding a self-hosted runner](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners)
- [GitHub: configuring its service](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/configure-the-application)
- [GitHub: deployment branch policies](https://docs.github.com/en/rest/deployments/branch-policies)
- [GitHub: deployment environments](https://docs.github.com/en/rest/deployments/environments)
- [Azure: managed Run Command](https://learn.microsoft.com/en-us/azure/virtual-machines/run-command-managed)
