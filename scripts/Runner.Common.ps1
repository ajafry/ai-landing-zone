#Requires -Version 7.2
. (Join-Path $PSScriptRoot 'Common.ps1')

function Invoke-GitHubApi {
    param(
        [Parameter(Mandatory)][string] $Endpoint,
        [ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')][string] $Method = 'GET',
        [hashtable] $Body
    )
    $arguments = @('api', '--hostname', 'github.com', '--method', $Method, $Endpoint,
        '-H', 'Accept: application/vnd.github+json', '-H', 'X-GitHub-Api-Version: 2026-03-10')
    $output = if ($null -ne $Body) {
        $Body | ConvertTo-Json -Depth 30 -Compress | & gh @arguments --input -
    } else {
        & gh @arguments
    }
    if ($LASTEXITCODE -ne 0) {
        throw "GitHub API failed: $Method $Endpoint. Check the error above and your repository administrator access; no automatic retry was made."
    }
    if ($output) { return ($output -join "`n" | ConvertFrom-Json -AsHashtable) }
}

function Get-RunnerConfiguration {
    param([Parameter(Mandatory)][string] $Path, [switch] $NetworkOnly)
    try { $runner = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable }
    catch { throw "Cannot read runner JSON '$Path': $($_.Exception.Message)" }
    $allowed = @('repository', 'trustedBranch', 'workflowPath', 'githubEnvironment', 'runnerLabel', 'vmSize',
        'osDiskSizeGB', 'adminUsername', 'runnerVersion', 'runnerSha256', 'subscriptionId', 'sshKeyPath', 'additionalFqdns')
    if (@($runner.Keys | Where-Object { $_ -notin $allowed }).Count) {
        throw 'This configuration contains retired or unsupported runner settings. Use the persistent-runner setup, not GitHub App/controller settings.'
    }
    foreach ($key in $allowed) {
        if (-not $runner.ContainsKey($key)) { throw "Missing runner configuration setting '$key'." }
    }
    foreach ($hostName in $runner.additionalFqdns) {
        if ($hostName -notmatch '^(\*\.)?[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$') {
            throw 'Runner egress requires approved FQDNs, not URLs or a blanket wildcard.'
        }
        $diskSize = 0
        if (-not [int]::TryParse([string]$runner.osDiskSizeGB, [ref]$diskSize) -or $diskSize -lt 64 -or $diskSize -gt 4095) {
            throw 'Runner osDiskSizeGB must be an integer from 64 through 4095.'
        }
    }
    if ($NetworkOnly) { return $runner }
    $patterns = @{
        repository = '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
        trustedBranch = '^[A-Za-z0-9_./-]+$'
        workflowPath = '^\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml$'
        githubEnvironment = '^[A-Za-z0-9_-]+$'
        runnerLabel = '^[A-Za-z0-9_-]+$'
        vmSize = '^Standard_[A-Za-z0-9_]+$'
        adminUsername = '^[a-z][a-z0-9_-]{1,30}$'
        runnerVersion = '^\d+\.\d+\.\d+$'
        runnerSha256 = '^[a-fA-F0-9]{64}$'
        subscriptionId = '^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$'
    }
    foreach ($key in $patterns.Keys) {
        if (-not $runner.ContainsKey($key) -or $runner[$key] -notmatch $patterns[$key]) {
            throw "Invalid runner setting '$key'. Run scripts\Setup-Runner.ps1 to collect and validate the configuration."
        }
    }
    if ($runner.repository -eq 'OWNER/REPOSITORY' -or $runner.adminUsername -in @('root', 'runner', 'runnerctl')) {
        throw 'Use a real private repository and an administrator name distinct from the runner service account.'
    }
    if ([string]::IsNullOrWhiteSpace($runner.sshKeyPath)) { throw 'The runner administrator SSH key path is missing.' }
    return $runner
}

function Get-RunnerOidcSubjectPrefix {
    param(
        [Parameter(Mandatory)][hashtable] $Runner,
        [Parameter(Mandatory)][hashtable] $OidcConfiguration
    )
    if ($OidcConfiguration['use_default'] -ne $true) {
        throw 'Custom GitHub OIDC subjects are not supported by this setup. Do not change federation trust implicitly.'
    }
    $prefix = [string]$OidcConfiguration['sub_claim_prefix']
    if ($OidcConfiguration['use_immutable_subject'] -eq $true) {
        $owner, $repository = $Runner.repository.Split('/')
        $pattern = '^repo:{0}@[1-9][0-9]*/{1}@[1-9][0-9]*$' -f [regex]::Escape($owner), [regex]::Escape($repository)
        if ($prefix -notmatch $pattern) {
            throw 'GitHub returned a missing or conflicting immutable OIDC subject prefix.'
        }
    } else {
        if (-not $prefix) { $prefix = "repo:$($Runner.repository)" }
        if ($prefix -ine "repo:$($Runner.repository)") {
            throw 'GitHub returned a conflicting legacy OIDC subject prefix.'
        }
    }
    return $prefix
}

function Get-RunnerReleaseSettings {
    param([Parameter(Mandatory)][hashtable] $Release)
    if ($Release['draft'] -or $Release['prerelease']) { throw 'Use an official stable runner release, not a draft/prerelease.' }
    if ($Release.tag_name -notmatch '^v(\d+\.\d+\.\d+)$') { throw 'GitHub returned an unsupported runner release tag.' }
    $version = $Matches[1]
    $name = "actions-runner-linux-x64-$version.tar.gz"
    $assets = @($Release.assets | Where-Object name -ceq $name)
    if ($assets.Count -ne 1 -or $assets[0]['digest'] -notmatch '^sha256:([a-fA-F0-9]{64})$') {
        throw 'The Linux x64 release does not have one verified GitHub SHA256 digest. Stop; do not guess a checksum.'
    }
    $hash = $Matches[1].ToLowerInvariant()
    $expectedUrl = "https://github.com/actions/runner/releases/download/v$version/$name"
    if ($assets[0].browser_download_url -cne $expectedUrl) { throw 'Unexpected runner download URL.' }
    return @{ runnerVersion = $version; runnerSha256 = $hash }
}

function New-RunnerProtectedJson {
    param([Parameter(Mandatory)] $Content)
    if (-not $IsWindows) { throw 'The guided administrator scripts require Windows PowerShell 7.2 or later.' }
    $file = New-TemporaryFile
    try {
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [System.Security.AccessControl.FileSecurity]::new()
        $acl.SetOwner($sid)
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
        Set-Acl -LiteralPath $file.FullName -AclObject $acl
        $Content | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $file.FullName -Encoding utf8
        return $file.FullName
    } catch {
        Remove-Item -LiteralPath $file.FullName -Force
        throw
    }
}

function Get-RunnerNames {
    param([hashtable] $Config)
    $stem = "$($Config.workloadName)-$($Config.nameSuffix)"
    return @{
        group = "rg-$stem-runner"
        vm = "vm-$stem-runner"
        nic = "nic-vm-$stem-runner"
        disk = "os-vm-$stem-runner"
        identity = "id-$stem-agent-deploy"
        pool = "runner-$stem"
    }
}

function Assert-RunnerEnvironment {
    param([hashtable] $Environment, [object[]] $Policies, [string] $Name, [string] $Branch, [switch] $AllowEmptyPolicies)
    if ($Environment.name -cne $Name) { throw 'Use the exact existing GitHub environment spelling for OIDC.' }
    $policy = $Environment['deployment_branch_policy']
    if (-not $policy -or $policy.protected_branches -or -not $policy.custom_branch_policies -or
        ($Policies.Count -eq 0 -and -not $AllowEmptyPolicies) -or $Policies.Count -gt 1 -or
        ($Policies.Count -eq 1 -and ($Policies[0].name -cne $Branch -or $Policies[0]['type'] -ne 'branch'))) {
        throw "Existing environment '$Name' does not restrict deployment to exactly branch '$Branch'. Use a new dedicated environment or correct its branch policy. Setup will not overwrite its existing protection rules."
    }
}

function Assert-RunnerPreview {
    param(
        [hashtable] $Preview, [ValidateSet('group', 'network', 'platform', 'access')][string] $Stage,
        [string] $SubscriptionId, [hashtable] $Names, [hashtable] $Config,
        [string] $DeploymentPrincipalId
    )
    if (-not $Preview.ContainsKey('diagnostics')) {
        throw 'What-if diagnostics are missing. Use Azure CLI 2.76 or later; do not approve a preview that can hide skipped resources.'
    }
    if ($Preview['error'] -or $Preview['status'] -ne 'Succeeded') { throw 'Runner preview failed; no deployment was started.' }
    $blocking = @($Preview['diagnostics'] | Where-Object {
        $_ -and ($_.level -in @('Warning', 'Error') -or $_.code -eq 'NestedDeploymentShortCircuited')
    })
    if ($blocking.Count) {
        $detail = ($blocking | ForEach-Object { "$($_.code): $($_.target)" }) -join '; '
        throw "Preview is incomplete or has unresolved diagnostics; -Apply is blocked. Resolve: $detail"
    }
    $runnerNames = Get-RunnerNames $Config
    $root = "/subscriptions/$SubscriptionId"
    $group = "$root/resourceGroups/$($runnerNames.group)"
    $hub = "$root/resourceGroups/$($Names.hubResourceGroup)/providers/Microsoft.Network"
    $spoke = "$root/resourceGroups/$($Names.spokeResourceGroup)/providers/Microsoft.Network"
    $subnet = "$hub/virtualNetworks/$($Names.hubVnet)/subnets/snet-runner"
    $project = "$root/resourceGroups/$($Names.spokeResourceGroup)/providers/Microsoft.CognitiveServices/accounts/$($Names.foundry)/projects/$($Config.projectName)"
    $allowedIds = switch ($Stage) {
        'group' { @($group) }
        'network' { @(
            "$hub/networkSecurityGroups/nsg-$($Names.hubVnet)-runner",
            "$hub/routeTables/rt-$($Names.hubVnet)-runners",
            $subnet,
            "$hub/firewallPolicies/$($Names.firewallPolicy)/ruleCollectionGroups/github-runner-egress",
            "$spoke/networkSecurityGroups/nsg-$($Names.spokeVnet)-endpoints/securityRules/HttpsFromRunner",
            "$root/resourceGroups/$($Names.hubResourceGroup)/providers/Microsoft.Resources/deployments/runner-network-prerequisites",
            "$root/resourceGroups/$($Names.spokeResourceGroup)/providers/Microsoft.Resources/deployments/runner-private-endpoint-network-access"
        ) }
        'platform' { @(
            "$group/providers/Microsoft.Compute/virtualMachines/$($runnerNames.vm)",
            "$group/providers/Microsoft.Compute/disks/$($runnerNames.disk)",
            "$group/providers/Microsoft.Network/networkInterfaces/$($runnerNames.nic)",
            "$group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$($runnerNames.identity)",
            "$group/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$($runnerNames.identity)/federatedIdentityCredentials/github-deployment",
            "$group/providers/Microsoft.Resources/deployments/runner-vm"
        ) }
        'access' { @() }
    }
    foreach ($change in $Preview.changes) {
        if ($change.changeType -eq 'NoChange') { continue }
        $id = $change.resourceId
        if ($change.changeType -eq 'Ignore') {
            $planned = if ($Stage -eq 'access') {
                $id.StartsWith("$project/providers/Microsoft.Authorization/roleAssignments/", [StringComparison]::OrdinalIgnoreCase)
            } else {
                # The OS disk is created by the VM, not declared as a standalone template resource.
                $id -in $allowedIds -and -not ($Stage -eq 'platform' -and
                    $id -ieq "$group/providers/Microsoft.Compute/disks/$($runnerNames.disk)")
            }
            if ($planned) { throw "Unsafe preview change: Ignore for planned runner resource '$id'." }
            continue
        }
        if ($change.changeType -notin @('Create', 'Modify')) { throw "Unsafe preview change: $($change.changeType)." }
        if ($Stage -eq 'access') {
            if (-not $DeploymentPrincipalId -or
                -not $id.StartsWith("$project/providers/Microsoft.Authorization/roleAssignments/", [StringComparison]::OrdinalIgnoreCase) -or
                $change.after.properties.principalId -ine $DeploymentPrincipalId -or
                $change.after.properties.roleDefinitionId -ine "$root/providers/Microsoft.Authorization/roleDefinitions/53ca6127-db72-4b80-b1b0-d745d6d5456d") {
                throw "Unexpected project permission change: $id"
            }
        } elseif ($id -notin $allowedIds) { throw "Unexpected resource in runner preview: $id" }
        if ($Stage -eq 'platform' -and $id -ieq "$group/providers/Microsoft.Compute/virtualMachines/$($runnerNames.vm)") {
            $identity = $change.after['identity']
            $security = $change.after.properties.securityProfile
            if (($identity -and $identity['type'] -ne 'None') -or -not $security.encryptionAtHost -or
                $security.securityType -ne 'TrustedLaunch' -or -not $security.uefiSettings.secureBootEnabled -or
                -not $security.uefiSettings.vTpmEnabled -or
                -not $change.after.properties.osProfile.linuxConfiguration.disablePasswordAuthentication) {
                throw 'Runner VM preview would attach an Azure identity or weaken VM security.'
            }
        }
        if ($Stage -eq 'platform' -and $id -ieq "$group/providers/Microsoft.Network/networkInterfaces/$($runnerNames.nic)") {
            if ($change.after.properties.ipConfigurations.Count -ne 1) { throw 'Runner NIC must contain exactly one private IP configuration.' }
            foreach ($ip in $change.after.properties.ipConfigurations) {
                if ($ip.properties['publicIPAddress'] -or $ip.properties.subnet.id -ine $subnet) {
                    throw 'Runner NIC must have no public IP and use only the dedicated runner subnet.'
                }
            }
        }
    }
}

function Assert-RunnerVm {
    param([hashtable] $Vm, [hashtable] $Nic, [hashtable] $Runner, [string] $SubnetId, [string] $PublicKey, [string] $FirewallIp)
    if ($Vm.tags['runnerBootstrapVersion'] -ne $Runner.runnerVersion -or $Vm.tags['runnerBootstrapSha256'] -ne $Runner.runnerSha256) {
        throw 'Existing runner VM bootstrap metadata does not match the saved runner version/SHA256. Verify its successful deployment before correcting tags; do not replace the VM or bypass validation.'
    }
    $identity = $Vm['identity']
    $security = $Vm.properties.securityProfile
    if (($identity -and $identity['type'] -ne 'None') -or $Vm.properties.provisioningState -ne 'Succeeded' -or
        $Vm.properties.hardwareProfile.vmSize -ne $Runner.vmSize -or
        $Vm.properties.networkProfile.networkInterfaces.Count -ne 1 -or
        $Vm.properties.networkProfile.networkInterfaces[0].id -ine $Nic.id -or
        $Vm.properties.storageProfile.imageReference.publisher -ine 'Canonical' -or
        $Vm.properties.storageProfile.imageReference.offer -ine '0001-com-ubuntu-server-jammy' -or
        $Vm.properties.storageProfile.imageReference.sku -ine '22_04-lts-gen2' -or
        $Vm.properties.storageProfile.osDisk.diskSizeGB -ne $Runner.osDiskSizeGB -or
        $Vm.properties.osProfile.adminUsername -ne $Runner.adminUsername -or
        -not $Vm.properties.osProfile.linuxConfiguration.disablePasswordAuthentication -or
        $PublicKey -cnotin @($Vm.properties.osProfile.linuxConfiguration.ssh.publicKeys.keyData) -or
        $security.securityType -ne 'TrustedLaunch' -or -not $security.encryptionAtHost -or
        -not $security.uefiSettings.secureBootEnabled -or -not $security.uefiSettings.vTpmEnabled) {
        throw 'Existing runner VM does not match the approved private VM settings. Stop; do not replace/reconfigure it implicitly.'
    }

    if ($Nic.properties.enableIPForwarding -or $Nic.properties.ipConfigurations.Count -ne 1 -or
        $Nic.properties.ipConfigurations[0].properties['publicIPAddress'] -or
        $Nic.properties.ipConfigurations[0].properties.subnet.id -ine $SubnetId -or
        $Nic.properties.dnsSettings.dnsServers.Count -ne 1 -or $Nic.properties.dnsSettings.dnsServers[0] -ne $FirewallIp) {
        throw 'Existing runner NIC has unexpected public access, subnet or DNS settings.'
    }
}

function Get-RunnerArm {
    param([Parameter(Mandatory)][string] $Id, [string] $ApiVersion = '2024-05-01')
    return (Invoke-AzureCli @('rest', '--method', 'get', '--url', "https://management.azure.com${Id}?api-version=$ApiVersion"))
}

function Get-RunnerFirewallIp {
    param([hashtable] $Names, [string] $SubscriptionId)
    $root = "/subscriptions/$SubscriptionId/resourceGroups/$($Names.hubResourceGroup)/providers/Microsoft.Network"
    $firewall = Get-RunnerArm "$root/azureFirewalls/$($Names.firewall)"
    $policy = Get-RunnerArm "$root/firewallPolicies/$($Names.firewallPolicy)"
    if ($firewall.properties.provisioningState -ne 'Succeeded' -or
        $firewall.properties.firewallPolicy.id -ine "$root/firewallPolicies/$($Names.firewallPolicy)" -or
        -not $policy.properties.dnsSettings.enableProxy -or $firewall.properties.ipConfigurations.Count -ne 1) {
        throw 'Existing Firewall/policy is not healthy with its expected DNS proxy. Repair it before runner setup.'
    }
    return $firewall.properties.ipConfigurations[0].properties.privateIPAddress
}

function New-RunnerRegistrationBody {
    param(
        [string] $Location, [string] $Script, [string] $Repository,
        [string] $Name, [string] $Label, [string] $ExpectedRunnerId,
        [string] $RegistrationToken
    )
    $body = @{
        location = $Location
        properties = @{
            source = @{ script = $Script.Replace("`r`n", "`n") }
            timeoutInSeconds = 1200
            parameters = @(
                @{ name = 'repositoryUrl'; value = "https://github.com/$Repository" },
                @{ name = 'runnerName'; value = $Name },
                @{ name = 'runnerLabel'; value = $Label },
                @{ name = 'expectedRunnerId'; value = $ExpectedRunnerId }
            )
        }
    }
    if ($RegistrationToken) {
        $body.properties.protectedParameters = @(@{ name = 'registrationToken'; value = $RegistrationToken })
    }
    return $body
}

function Test-RunnerCommandCompleted {
    param([hashtable] $Command)
    $view = $Command.properties['instanceView']
    if ($Command.properties['provisioningState'] -eq 'Failed' -or
        ($view -and $view.executionState -in @('Failed', 'TimedOut', 'Canceled'))) {
        throw 'Guest registration failed. Inspect register-persistent-runner on the VM; setup did not replay or replace a registration.'
    }
    if ($view -and $view.executionState -eq 'Succeeded') {
        if ($view.exitCode -ne 0 -or $view.output -notmatch 'RUNNER_SERVICE_STARTED') {
            throw 'Guest registration did not confirm a successful non-root service start.'
        }
        return $true
    }
    return $false
}
