#Requires -Version 7.2
[CmdletBinding()]
param(
    [string] $ConfigurationPath = (Join-Path $PSScriptRoot '..\infra\config.local.json'),
    [string] $RunnerConfigurationPath = (Join-Path $PSScriptRoot '..\infra\runner.config.local.json'),
    [ValidateRange(64, 4095)][int] $OsDiskSizeGB = 64
)
. (Join-Path $PSScriptRoot 'Runner.Common.ps1')

function Read-RunnerSetting {
    param([int] $Number, [string] $Question, [string] $Default)
    $answer = Read-Host "[$Number/9] $Question [$Default]"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return $answer.Trim()
}
function Get-RepositoryRunners {
    param([string] $Repository)
    $response = Invoke-GitHubApi "/repos/$Repository/actions/runners?per_page=100"
    if ($response.total_count -gt 100) { throw 'Runner inventory exceeds this guided setup limit. Audit the repository runner inventory before proceeding.' }
    return $response.runners
}
function Get-DeploymentEnvironment {
    param([hashtable] $Runner)
    $response = Invoke-GitHubApi "/repos/$($Runner.repository)/environments?per_page=100"
    if ($response.total_count -gt 100) { throw 'Environment inventory exceeds this guided setup limit. Use a dedicated deployment environment.' }
    $selected = @($response.environments | Where-Object name -ieq $Runner.githubEnvironment)
    if ($selected.Count) {
        $policies = Invoke-GitHubApi "/repos/$($Runner.repository)/environments/$($Runner.githubEnvironment)/deployment-branch-policies?per_page=100"
        if ($policies.total_count -ne $policies.branch_policies.Count) { throw 'GitHub returned an incomplete branch-policy inventory.' }
        Assert-RunnerEnvironment -Environment $selected[0] -Policies @($policies.branch_policies) `
            -Name $Runner.githubEnvironment -Branch $Runner.trustedBranch -AllowEmptyPolicies
        $selected[0].runnerNeedsBranchPolicy = $policies.total_count -eq 0
        return $selected[0]
    }
}
function New-AdministratorKey {
    param([string] $Path)
    $hasPrivate = Test-Path -LiteralPath $Path
    $hasPublic = Test-Path -LiteralPath "$Path.pub"
    if ($hasPrivate -ne $hasPublic) { throw 'Only half of the administrator SSH key pair exists. Stop; setup will not overwrite or repair it implicitly.' }
    if ($hasPrivate) { return }
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory | Out-Null }
    $start = [System.Diagnostics.ProcessStartInfo]::new('ssh-keygen')
    $start.UseShellExecute = $false
    foreach ($argument in @('-t', 'rsa', '-b', '4096', '-N', '', '-f', $Path, '-C', 'private-foundry-runner-admin')) {
        $start.ArgumentList.Add($argument)
    }
    $process = [System.Diagnostics.Process]::Start($start)
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw 'SSH key generation failed. No existing key was overwritten.' }
    if (-not (Test-Path -LiteralPath "$Path.pub")) { throw 'SSH key generation did not produce a public key.' }
}
function Start-RepositoryRunner {
    param([hashtable] $Runner, [hashtable] $Config, [hashtable] $RunnerNames)
    $vmId = "/subscriptions/$($Runner.subscriptionId)/resourceGroups/$($RunnerNames.group)/providers/Microsoft.Compute/virtualMachines/$($RunnerNames.vm)"
    $commandId = "$vmId/runCommands/register-persistent-runner"
    $commands = Get-RunnerArm "$vmId/runCommands" '2024-07-01'
    $commandCompleted = $false
    if (@($commands.value | Where-Object name -eq 'register-persistent-runner').Count) {
        $previous = Invoke-AzureCli @('rest', '--method', 'get', '--url',
            "https://management.azure.com${commandId}?api-version=2024-07-01", '--url-parameters', '$expand=instanceView')
        $previousView = $previous.properties['instanceView']
        if (-not $previousView -or $previousView.executionState -notin @('Succeeded', 'Failed', 'TimedOut', 'Canceled')) {
            throw 'A previous registration command is still running or its outcome is uncertain. Inspect register-persistent-runner on the VM before rerunning setup; it was not replayed.'
        }
        if ($previousView.executionState -eq 'Succeeded') { $commandCompleted = Test-RunnerCommandCompleted $previous }
    }
    $registered = @(Get-RepositoryRunners $Runner.repository | Where-Object name -ceq $RunnerNames.pool)
    if ($registered.Count -gt 1) { throw 'Multiple GitHub runners have the intended name. Resolve the collision explicitly.' }
    $expectedId = if ($registered.Count) { [string]$registered[0].id } else { '0' }
    if (-not $commandCompleted) {
        $token = ''
        if (-not $registered.Count) {
            $credential = Invoke-GitHubApi -Method POST -Endpoint "/repos/$($Runner.repository)/actions/runners/registration-token"
            if ([string]::IsNullOrWhiteSpace($credential.token) -or [DateTimeOffset]::Parse($credential.expires_at) -le [DateTimeOffset]::UtcNow.AddMinutes(5)) {
                throw 'GitHub did not return a usable one-hour registration token.'
            }
            $token = $credential.token
        }
        $body = New-RunnerRegistrationBody -Location $Config.location -Script (Get-Content (Join-Path $PSScriptRoot 'runner\register.sh') -Raw) `
            -Repository $Runner.repository -Name $RunnerNames.pool -Label $Runner.runnerLabel -ExpectedRunnerId $expectedId -RegistrationToken $token
        $file = New-RunnerProtectedJson $body
        try {
            $null = Invoke-AzureCli @('rest', '--method', 'put', '--url',
                "https://management.azure.com${commandId}?api-version=2024-07-01", '--body', "@$file")
        } finally {
            Remove-Item -LiteralPath $file -Force
            $body = $null
            $credential = $null
            $token = $null
        }
        $deadline = [DateTimeOffset]::UtcNow.AddMinutes(25)
        do {
            $command = Invoke-AzureCli @('rest', '--method', 'get', '--url',
                "https://management.azure.com${commandId}?api-version=2024-07-01", '--url-parameters', '$expand=instanceView')
            if (Test-RunnerCommandCompleted $command) { break }
            if ([DateTimeOffset]::UtcNow -ge $deadline) { throw 'Registration outcome is uncertain after 25 minutes. Inspect the existing VM command before rerunning; do not create another runner.' }
            Start-Sleep -Seconds 10
        } while ($true)
    }
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(5)
    do {
        $registered = @(Get-RepositoryRunners $Runner.repository | Where-Object name -ceq $RunnerNames.pool)
        if ($registered.Count -eq 1 -and $registered[0].status -eq 'online' -and
            $registered[0].os -eq 'linux' -and $Runner.runnerLabel -in @($registered[0].labels.name)) { break }
        if ([DateTimeOffset]::UtcNow -ge $deadline) { throw 'The guest service started but GitHub did not confirm the expected Linux runner online with its configured label.' }
        Start-Sleep -Seconds 10
    } while ($true)
    $null = Invoke-AzureCli @('rest', '--method', 'delete', '--url', "https://management.azure.com${commandId}?api-version=2024-07-01")
    return $registered[0].id
}

if (-not $IsWindows) { throw 'Run this guided administrator setup in Windows PowerShell 7.2 or later.' }
foreach ($tool in @('az', 'gh', 'ssh-keygen')) { $null = Get-Command $tool -ErrorAction Stop }
$version = Invoke-AzureCli @('version')
if ([version]$version['azure-cli'] -lt [version]'2.76.0') { throw 'Update Azure CLI to at least 2.76 before setup; older previews can hide skipped resources.' }
$config = Get-Configuration $ConfigurationPath
$runnerSource = if (Test-Path -LiteralPath $RunnerConfigurationPath) {
    $RunnerConfigurationPath
} else { Join-Path $PSScriptRoot '..\infra\runner.config.default.json' }
$runner = Get-RunnerConfiguration -Path $runnerSource -NetworkOnly
if ($PSBoundParameters.ContainsKey('OsDiskSizeGB')) { $runner.osDiskSizeGB = $OsDiskSizeGB }
$context = Get-InteractiveAzureContext
$names = Get-DeploymentNames -Config $config -Stage 'foundry'
$runnerNames = Get-RunnerNames $config
Write-Host 'Private persistent runner setup. No Azure/GitHub changes occur until you type DEPLOY.'
$runner.repository = Read-RunnerSetting 1 'Private GitHub repository (OWNER/REPOSITORY)' $runner.repository
$runner.trustedBranch = Read-RunnerSetting 2 'Only branch allowed to use deployment OIDC' $runner.trustedBranch
$runner.workflowPath = Read-RunnerSetting 3 'Exact existing deployment workflow path, including filename/case' $runner.workflowPath
$runner.githubEnvironment = Read-RunnerSetting 4 'Dedicated GitHub deployment environment' $runner.githubEnvironment
$runner.runnerLabel = Read-RunnerSetting 5 'Runner label used by runs-on' $runner.runnerLabel
$runner.vmSize = Read-RunnerSetting 6 'Ubuntu VM size' $runner.vmSize
$runner.adminUsername = Read-RunnerSetting 7 'Bastion SSH administrator username (not runner/root)' $runner.adminUsername
$prefix = if ($config['runnerNetwork']) { $config.runnerNetwork.subnetPrefix } else { '10.10.3.0/27' }
$prefix = Read-RunnerSetting 8 'Dedicated hub runner subnet CIDR' $prefix
if ($config['runnerNetwork'] -and $prefix -ne $config.runnerNetwork.subnetPrefix) { throw 'Setup will not move an existing runner subnet. Keep its saved prefix.' }
$config.runnerNetwork = @{ subnetPrefix = $prefix }
$keyDefault = if ($runner.sshKeyPath) { $runner.sshKeyPath } else { Join-Path $HOME '.ssh\foundry-runner' }
$runner.sshKeyPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    (Read-RunnerSetting 9 'Local administrator SSH key path; existing keys are never overwritten' $keyDefault))
if ($runner.subscriptionId -and $runner.subscriptionId -ine $context.SubscriptionId) { throw 'Saved runner subscription differs from the current Azure login. Select the correct subscription first.' }
$runner.subscriptionId = $context.SubscriptionId
Assert-Configuration $config
$releasePath = if ($runner.runnerVersion) { "/repos/actions/runner/releases/tags/v$($runner.runnerVersion)" } else { '/repos/actions/runner/releases/latest' }
$release = Get-RunnerReleaseSettings (Invoke-GitHubApi $releasePath)
if ($runner.runnerSha256 -and $runner.runnerSha256 -ine $release.runnerSha256) { throw 'The saved runner checksum differs from the official release digest.' }
$runner.runnerVersion = $release.runnerVersion
$runner.runnerSha256 = $release.runnerSha256
$validationFile = New-RunnerProtectedJson $runner
try { $null = Get-RunnerConfiguration $validationFile } finally { Remove-Item -LiteralPath $validationFile -Force }
$repository = Invoke-GitHubApi "/repos/$($runner.repository)"
if (-not $repository['private'] -or -not $repository.permissions.admin -or $repository.archived -or $repository.fork) {
    throw 'Use a private, non-archived, non-fork repository that your GitHub login administers.'
}
$runner.repository = $repository.full_name
$oidcSubjectPrefix = Get-RunnerOidcSubjectPrefix $runner (Invoke-GitHubApi "/repos/$($runner.repository)/actions/oidc/customization/sub")
$branch = [Uri]::EscapeDataString($runner.trustedBranch)
$null = Invoke-GitHubApi "/repos/$($runner.repository)/branches/$branch"
$workflow = Invoke-GitHubApi "/repos/$($runner.repository)/contents/$($runner.workflowPath)?ref=$branch"
if ($workflow.path -cne $runner.workflowPath -or $workflow.type -ne 'file') { throw 'The actual workflow path does not match its configured spelling/case.' }
$environment = Get-DeploymentEnvironment $runner
$registered = @(Get-RepositoryRunners $runner.repository | Where-Object name -ceq $runnerNames.pool)
if ($registered.Count -gt 1 -or ($registered.Count -and $runner.runnerLabel -notin @($registered[0].labels.name))) {
    throw 'Existing GitHub runner names/labels conflict with this setup. Resolve the registration explicitly.'
}
$root = "/subscriptions/$($runner.subscriptionId)"
$hub = Get-RunnerArm "$root/resourceGroups/$($names.hubResourceGroup)/providers/Microsoft.Network/virtualNetworks/$($names.hubVnet)"
$planned = Get-NetworkRange $prefix
foreach ($subnet in $hub.properties.subnets) {
    if ($subnet.name -in @('snet-runner-control', 'snet-runner-workers')) { throw 'Retired ephemeral-runner networking still exists. Complete cleanup first.' }
    if ($subnet.name -eq 'snet-runner') {
        if ($subnet.properties.addressPrefix -ne $prefix -or
            $subnet.properties.networkSecurityGroup.id -ine "$root/resourceGroups/$($names.hubResourceGroup)/providers/Microsoft.Network/networkSecurityGroups/nsg-$($names.hubVnet)-runner" -or
            $subnet.properties.routeTable.id -ine "$root/resourceGroups/$($names.hubResourceGroup)/providers/Microsoft.Network/routeTables/rt-$($names.hubVnet)-runners") {
            throw 'Existing runner subnet has conflicting address/NSG/route settings.'
        }
        foreach ($attachment in $subnet.properties['ipConfigurations']) {
            if ($attachment.id -ine "$root/resourceGroups/$($runnerNames.group)/providers/Microsoft.Network/networkInterfaces/$($runnerNames.nic)/ipConfigurations/private") {
                throw 'Existing runner subnet contains an unrelated NIC. Stop; setup will not adopt shared runner networking.'
            }
        }
    } elseif (Test-NetworkOverlap $planned (Get-NetworkRange $subnet.properties.addressPrefix)) { throw "Runner CIDR overlaps existing hub subnet '$($subnet.name)'." }
}
$networkResources = @(Invoke-AzureCli @('resource', 'list', '--resource-group', $names.hubResourceGroup,
    '--query', "[?name=='nsg-$($names.hubVnet)-runner' || name=='rt-$($names.hubVnet)-runners']", '--subscription', $runner.subscriptionId))
foreach ($resource in $networkResources) {
    $resourceTags = $resource['tags']
    if (-not $resourceTags -or $resourceTags['runnerPool'] -ne $runnerNames.pool -or $resourceTags['runnerType'] -ne 'persistent') { throw 'A runner network resource exists without the expected ownership markers.' }
}
$firewallIp = Get-RunnerFirewallIp $names $runner.subscriptionId
$ownsNsg = @($networkResources | Where-Object name -ceq "nsg-$($names.hubVnet)-runner").Count -eq 1
$collections = Get-RunnerArm "$root/resourceGroups/$($names.hubResourceGroup)/providers/Microsoft.Network/firewallPolicies/$($names.firewallPolicy)/ruleCollectionGroups"
foreach ($collection in @($collections.value | Where-Object name -ceq 'github-runner-egress')) {
    if (-not $ownsNsg) { throw 'Runner Firewall group exists without a matching owned runner NSG. Resolve that collision instead of adopting it.' }
    foreach ($rule in $collection.properties.ruleCollections.rules) {
        if ($rule.sourceAddresses.Count -ne 1 -or $rule.sourceAddresses[0] -ne $prefix) { throw 'Existing runner Firewall group serves another source subnet. Setup will not overwrite it.' }
    }
}
$endpointNsg = Get-RunnerArm "$root/resourceGroups/$($names.spokeResourceGroup)/providers/Microsoft.Network/networkSecurityGroups/nsg-$($names.spokeVnet)-endpoints"
if (@($endpointNsg.properties.securityRules | Where-Object name -eq 'HttpsFromRunnerWorkers').Count) { throw 'Retired worker endpoint access still exists. Complete cleanup first.' }
foreach ($rule in @($endpointNsg.properties.securityRules | Where-Object name -eq 'HttpsFromRunner')) {
    if (-not $ownsNsg -or $rule.properties.sourceAddressPrefix -ne $prefix -or
        $rule.properties.destinationAddressPrefix -ne $config.network.privateEndpointSubnetPrefix -or
        $rule.properties.destinationPortRange -ne '443' -or $rule.properties.protocol -ne 'Tcp' -or
        $rule.properties.direction -ne 'Inbound' -or $rule.properties.access -ne 'Allow') {
        throw 'Existing runner endpoint rule has conflicting ownership/access settings. Setup will not overwrite it.'
    }
}
$groups = @(Invoke-AzureCli @('group', 'list', '--query', "[?name=='$($runnerNames.group)']", '--subscription', $runner.subscriptionId))
$existingVm = $null
$existingIdentity = $null
if ($groups.Count) {
    $groupTags = $groups[0]['tags']
    if (-not $groupTags -or $groupTags['runnerPool'] -ne $runnerNames.pool -or $groupTags['runnerType'] -ne 'persistent') { throw 'Runner resource group name is occupied by an unrelated setup.' }
    $vms = @(Invoke-AzureCli @('vm', 'list', '--resource-group', $runnerNames.group, '--subscription', $runner.subscriptionId))
    if (@($vms | Where-Object name -ne $runnerNames.vm).Count) { throw 'Runner resource group contains an unrelated VM.' }
    if ($vms.Count) {
        if (-not (Test-Path -LiteralPath "$($runner.sshKeyPath).pub")) { throw 'Existing VM requires its saved administrator SSH key; setup will not generate a replacement.' }
        $existingVm = Get-RunnerArm "$root/resourceGroups/$($runnerNames.group)/providers/Microsoft.Compute/virtualMachines/$($runnerNames.vm)" '2024-07-01'
        $nic = Get-RunnerArm "$root/resourceGroups/$($runnerNames.group)/providers/Microsoft.Network/networkInterfaces/$($runnerNames.nic)"
        Assert-RunnerVm -Vm $existingVm -Nic $nic -Runner $runner -PublicKey ((Get-Content "$($runner.sshKeyPath).pub" -Raw).Trim()) `
            -SubnetId "$root/resourceGroups/$($names.hubResourceGroup)/providers/Microsoft.Network/virtualNetworks/$($names.hubVnet)/subnets/snet-runner" -FirewallIp $firewallIp
    }
}
if ($registered.Count -and -not $existingVm) { throw 'GitHub already has the intended runner name but its matching Azure VM is absent. Stop; setup will not replace a foreign registration.' }
$projectId = "$root/resourceGroups/$($names.spokeResourceGroup)/providers/Microsoft.CognitiveServices/accounts/$($names.foundry)/projects/$($config.projectName)"
$account = Get-RunnerArm "$root/resourceGroups/$($names.spokeResourceGroup)/providers/Microsoft.CognitiveServices/accounts/$($names.foundry)" '2025-06-01'
if ($account.properties.publicNetworkAccess -ne 'Disabled') { throw 'The existing Foundry account is not private-only. Repair its networking before runner setup.' }
$null = Get-RunnerArm $projectId '2025-06-01'
if ($groups.Count) {
    $identities = @(Invoke-AzureCli @('identity', 'list', '--resource-group', $runnerNames.group, '--subscription', $runner.subscriptionId) |
        Where-Object name -ceq $runnerNames.identity)
    if ($identities.Count) {
        $existingIdentity = $identities[0]
        $identityTags = $identities[0]['tags']
        if (-not $identityTags -or $identityTags['runnerPool'] -ne $runnerNames.pool -or $identityTags['runnerType'] -ne 'persistent') { throw 'Existing deployment identity lacks persistent-runner ownership markers.' }
        $assignments = @(Invoke-AzureCli @('role', 'assignment', 'list', '--assignee-object-id', $identities[0].principalId,
            '--all', '--include-inherited', '--subscription', $runner.subscriptionId))
        foreach ($assignment in $assignments) {
            if ($assignment.scope -ine $projectId -or
                $assignment.roleDefinitionId -ine "$root/providers/Microsoft.Authorization/roleDefinitions/53ca6127-db72-4b80-b1b0-d745d6d5456d") {
                throw 'Existing deployment identity is overprivileged. Setup will not create/alter GitHub trust for it.'
            }
        }
        if ($environment) {
            $existingVariables = Invoke-GitHubApi "/repos/$($runner.repository)/environments/$($runner.githubEnvironment)/variables?per_page=100"
            if ($existingVariables.total_count -ne $existingVariables.variables.Count) { throw 'Environment variable inventory is incomplete.' }
            $accountContext = Invoke-AzureCli @('account', 'show')
            $expected = @{
                AZURE_SUBSCRIPTION_ID = $runner.subscriptionId
                AZURE_TENANT_ID = $accountContext.tenantId
                AZURE_AI_PROJECT_ENDPOINT = "https://$($names.foundry).services.ai.azure.com/api/projects/$($config.projectName)"
                PRIVATE_ENDPOINT_CIDR = $config.network.privateEndpointSubnetPrefix
            }
            if ($existingIdentity) { $expected.AZURE_CLIENT_ID = $existingIdentity.clientId }
            foreach ($variable in $existingVariables.variables) {
                if (($variable.name -eq 'AZURE_CLIENT_ID' -and -not $existingIdentity) -or
                    ($expected.ContainsKey($variable.name) -and $variable.value -cne $expected[$variable.name])) {
                    throw "Existing environment variable '$($variable.name)' belongs to another configuration. Use a new dedicated environment; no Azure changes have been made."
                }
            }
        }
        $federations = Get-RunnerArm "$root/resourceGroups/$($runnerNames.group)/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$($runnerNames.identity)/federatedIdentityCredentials" '2024-11-30'
        foreach ($federation in $federations.value) {
            if ($federation.name -cne 'github-deployment' -or
                $federation.properties.subject -cne "${oidcSubjectPrefix}:environment:$($runner.githubEnvironment)" -or
                $federation.properties.issuer -cne 'https://token.actions.githubusercontent.com' -or
                $federation.properties.audiences.Count -ne 1 -or $federation.properties.audiences[0] -cne 'api://AzureADTokenExchange') {
                throw 'Existing deployment identity has conflicting federation trust. Setup will not repurpose it.'
            }
        }
    }
}
$skus = @(Invoke-AzureCli @('vm', 'list-skus', '--location', $config.location, '--size', $runner.vmSize, '--all', '--subscription', $runner.subscriptionId) |
    Where-Object { $_.name -ceq $runner.vmSize -and $_.resourceType -eq 'virtualMachines' })
if ($skus.Count -ne 1) { throw 'The requested VM SKU was not found in this region.' }
$caps = @{}
foreach ($capability in $skus[0].capabilities) { $caps[$capability.name] = $capability.value }
if ($caps['CpuArchitectureType'] -ne 'x64' -or $caps['HyperVGenerations'] -notmatch 'V2' -or
    $caps['EncryptionAtHostSupported'] -ne 'True' -or $caps['TrustedLaunchDisabled'] -eq 'True' -or
    @($skus[0].restrictions | Where-Object type -eq 'Location').Count) { throw 'SKU does not support available x64/Gen2/host-encrypted Trusted Launch in this subscription/region.' }
$feature = Invoke-AzureCli @('feature', 'show', '--namespace', 'Microsoft.Compute', '--name', 'EncryptionAtHost', '--subscription', $runner.subscriptionId)
if ($feature.properties.state -ne 'Registered') { throw 'Microsoft.Compute/EncryptionAtHost is not registered. Register this subscription feature before setup.' }
$usage = Invoke-AzureCli @('vm', 'list-usage', '--location', $config.location, '--subscription', $runner.subscriptionId)
$needed = if ($existingVm) { 0 } else { [int]$caps['vCPUs'] }
foreach ($quotaName in @('cores', $skus[0].family)) {
    $quota = @($usage | Where-Object { $_.name.value -ieq $quotaName })
    if ($quota.Count -ne 1) { throw "Cannot verify '$quotaName' vCPU quota: Azure returned $($quota.Count) matching entries." }
    $used = 0L
    $limit = 0L
    if (-not [long]::TryParse([string]$quota[0].currentValue, [ref]$used) -or
        -not [long]::TryParse([string]$quota[0].limit, [ref]$limit) -or $used -lt 0 -or $limit -lt 0) {
        throw "Cannot verify '$quotaName' vCPU quota: usage and limit must be non-negative integers."
    }
    if ($needed -gt ($limit - $used)) {
        throw "Insufficient '$quotaName' vCPU quota: used $used, limit $limit, additional required $needed."
    }
}
Write-Host "`nRESOURCE PLAN"
Write-Host "Subscription: $($runner.subscriptionId); region: $($config.location)"
Write-Host "Create/reuse: $($runnerNames.group), one $($runner.vmSize) VM '$($runnerNames.vm)', private NIC and $($runner.osDiskSizeGB)-GB Standard SSD."
Write-Host "Hub additions in $($names.hubResourceGroup): snet-runner ($prefix), one NSG, one route table, separate github-runner-egress Firewall group."
Write-Host "Additional HTTPS egress: $(if ($runner.additionalFqdns.Count) { $runner.additionalFqdns -join ', ' } else { 'none' })"
Write-Host "Spoke additions in $($names.spokeResourceGroup): one HTTPS NSG rule and Foundry User on the existing project for an unattached OIDC identity."
Write-Host "GitHub: repository $($runner.repository), environment $($runner.githubEnvironment), branch $($runner.trustedBranch), one persistent runner."
Write-Host 'No GitHub App, vault, controller, worker pool, public runner IP or Azure VM identity. Existing Foundry/Bastion/jumpbox are retained.'
Write-Host 'Costs: one continuously provisioned VM and disk, plus traffic; this is not a live price quote. Jobs retain guest state and must be trusted.'
Write-Host 'Starting this runner can release already-queued GitHub jobs. Cancel/pause unwanted deployments before approving.'
if ((Read-Host 'Type DEPLOY to authorize these Azure/GitHub changes, or anything else to cancel') -cne 'DEPLOY') {
    Write-Host 'Canceled. No Azure/GitHub changes or local configuration writes were made.'
    return
}
New-AdministratorKey $runner.sshKeyPath
$runner | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $RunnerConfigurationPath -Encoding utf8
$config | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $ConfigurationPath -Encoding utf8
$p = @{ ConfigurationPath = $ConfigurationPath; RunnerConfigurationPath = $RunnerConfigurationPath; Apply = $true }
$null = & (Join-Path $PSScriptRoot 'Deploy-Runner.ps1') -Stage group @p
$null = & (Join-Path $PSScriptRoot 'Deploy-Runner.ps1') -Stage network @p
$platform = & (Join-Path $PSScriptRoot 'Deploy-Runner.ps1') -Stage platform @p -SshPublicKeyPath "$($runner.sshKeyPath).pub"
Set-PrivateVmDisk -ResourceGroupName $runnerNames.group -VmName $runnerNames.vm -SubscriptionId $runner.subscriptionId
$vmId = "$root/resourceGroups/$($runnerNames.group)/providers/Microsoft.Compute/virtualMachines/$($runnerNames.vm)"
$vm = Get-RunnerArm $vmId '2024-07-01'
$nic = Get-RunnerArm "$root/resourceGroups/$($runnerNames.group)/providers/Microsoft.Network/networkInterfaces/$($runnerNames.nic)"
Assert-RunnerVm -Vm $vm -Nic $nic -Runner $runner -PublicKey ((Get-Content "$($runner.sshKeyPath).pub" -Raw).Trim()) `
    -SubnetId "$root/resourceGroups/$($names.hubResourceGroup)/providers/Microsoft.Network/virtualNetworks/$($names.hubVnet)/subnets/snet-runner" -FirewallIp $firewallIp
$principalId = $platform.deploymentPrincipalId.value
$projectId = "$root/resourceGroups/$($names.spokeResourceGroup)/providers/Microsoft.CognitiveServices/accounts/$($names.foundry)/projects/$($config.projectName)"
$roles = @(Invoke-AzureCli @('role', 'assignment', 'list', '--assignee-object-id', $principalId, '--all', '--include-inherited', '--subscription', $runner.subscriptionId))
foreach ($role in $roles) {
    if ($role.scope -ine $projectId -or $role.roleDefinitionId -ine "$root/providers/Microsoft.Authorization/roleDefinitions/53ca6127-db72-4b80-b1b0-d745d6d5456d") {
        throw 'The deployment identity has an unexpected role assignment. Stop rather than using an overprivileged identity.'
    }
}
$access = & (Join-Path $PSScriptRoot 'Deploy-Runner.ps1') -Stage access @p -DeploymentPrincipalId $principalId
$environment = Get-DeploymentEnvironment $runner
if (-not $environment) {
    $null = Invoke-GitHubApi -Method PUT -Endpoint "/repos/$($runner.repository)/environments/$($runner.githubEnvironment)" `
        -Body @{ deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true } }
    $environment = Get-DeploymentEnvironment $runner
}
if (-not $environment) { throw 'GitHub did not confirm the created environment. Inspect it before rerunning; no runner was registered.' }
if ($environment.runnerNeedsBranchPolicy) {
    $null = Invoke-GitHubApi -Method POST -Endpoint "/repos/$($runner.repository)/environments/$($runner.githubEnvironment)/deployment-branch-policies" `
        -Body @{ name = $runner.trustedBranch; type = 'branch' }
    $environment = Get-DeploymentEnvironment $runner
    if ($environment.runnerNeedsBranchPolicy) { throw 'GitHub did not confirm the exact trusted-branch policy.' }
}
$variables = @{
    AZURE_CLIENT_ID = $platform.deploymentClientId.value
    AZURE_TENANT_ID = $platform.tenantId.value
    AZURE_SUBSCRIPTION_ID = $runner.subscriptionId
    AZURE_AI_PROJECT_ENDPOINT = "https://$($names.foundry).services.ai.azure.com/api/projects/$($config.projectName)"
    PRIVATE_ENDPOINT_CIDR = $config.network.privateEndpointSubnetPrefix
}
$current = Invoke-GitHubApi "/repos/$($runner.repository)/environments/$($runner.githubEnvironment)/variables?per_page=100"
if ($current.total_count -ne $current.variables.Count) { throw 'GitHub returned an incomplete environment-variable inventory.' }
foreach ($key in $variables.Keys) {
    $found = @($current.variables | Where-Object name -ceq $key)
    if ($found.Count) {
        if ($found[0].value -cne $variables[$key]) { throw "Existing environment variable '$key' conflicts. Setup will not overwrite it." }
    } else {
        $null = Invoke-GitHubApi -Method POST -Endpoint "/repos/$($runner.repository)/environments/$($runner.githubEnvironment)/variables" `
            -Body @{ name = $key; value = $variables[$key] }
    }
}
Write-Host 'Waiting for Ubuntu bootstrap, runner service start and GitHub online confirmation; guest setup can take up to 25 minutes.'
$runnerId = Start-RepositoryRunner $runner $config $runnerNames
$state = @{
    runnerResourceGroup = $runnerNames.group; runnerVm = $runnerNames.vm; runnerId = $runnerId
    repository = $runner.repository; githubEnvironment = $runner.githubEnvironment; subscriptionId = $runner.subscriptionId
    deploymentIdentityId = $platform.deploymentIdentityId.value; projectRoleAssignmentId = $access.roleAssignmentId.value
    bastionResourceGroup = $names.hubResourceGroup; bastionName = $names.bastion
    projectEndpoint = $variables.AZURE_AI_PROJECT_ENDPOINT; completedAt = [DateTimeOffset]::UtcNow.ToString('o')
}
$state | ConvertTo-Json -Depth 10 | Set-Content (Join-Path (Split-Path -Parent $RunnerConfigurationPath) 'runner-state.local.json') -Encoding utf8
Write-Host "`nSETUP COMPLETE: $($runnerNames.pool) is online in GitHub; private VM and disk verified."
Write-Host 'Setup did not edit or dispatch a workflow; GitHub may start already-queued jobs.'
Write-Host 'Next: update the existing deployment workflow as described in docs\self-hosted-runners.md.'
