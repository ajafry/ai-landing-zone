#Requires -Version 7.2
. (Join-Path $PSScriptRoot '..\scripts\Runner.Common.ps1')
function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}
function Assert-Throws {
    param([scriptblock] $Action, [string] $Message)
    try { & $Action | Out-Null } catch {
        if ($_.Exception.Message -notlike "*$Message*") { throw }
        return
    }
    throw "Expected rejection containing: $Message"
}
function Copy-Fixture {
    param($Value)
    return ($Value | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable)
}
function Get-TemplateResources {
    param([hashtable] $Template)
    $entries = if ($Template.resources -is [System.Collections.IDictionary]) { $Template.resources.Values } else { $Template.resources }
    foreach ($resource in $entries) {
        if ($resource['existing']) { continue }
        $resource
        if ($resource.type -eq 'Microsoft.Resources/deployments') { Get-TemplateResources $resource.properties.template }
    }
}
$oidcRunner = @{ repository = 'example/agent' }
$immutableOidc = @{
    use_default = $true; use_immutable_subject = $true
    sub_claim_prefix = 'repo:example@123/agent@456'
}
Assert-True ((Get-RunnerOidcSubjectPrefix $oidcRunner $immutableOidc) -ceq 'repo:example@123/agent@456') 'Immutable GitHub owner/repository IDs must be retained in the trust prefix.'
Assert-True ((Get-RunnerOidcSubjectPrefix $oidcRunner @{ use_default = $true }) -ceq 'repo:example/agent') 'Legacy default OIDC subjects must remain supported.'
Assert-Throws { Get-RunnerOidcSubjectPrefix $oidcRunner @{ use_default = $false } } 'Custom GitHub OIDC subjects'
$invalidOidc = Copy-Fixture $immutableOidc
$invalidOidc.Remove('sub_claim_prefix')
Assert-Throws { Get-RunnerOidcSubjectPrefix $oidcRunner $invalidOidc } 'missing or conflicting immutable'
$invalidOidc.sub_claim_prefix = 'repo:example@123/other@456'
Assert-Throws { Get-RunnerOidcSubjectPrefix $oidcRunner $invalidOidc } 'missing or conflicting immutable'
$setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot '..\scripts\Setup-Runner.ps1'), [ref]$null, [ref]$null)
$quotaLoop = $setupAst.Find({
    param($Node)
    $Node -is [System.Management.Automation.Language.ForEachStatementAst] -and
        $Node.Variable.VariablePath.UserPath -eq 'quotaName'
}, $true)
$checkQuota = [scriptblock]::Create(($quotaLoop.Body.Statements.Extent.Text -join "`n"))
$quotaName = 'cores'
$needed = 2
foreach ($values in @(@{ used = '4'; limit = '100' }, @{ used = 4; limit = 100 }, @{ used = '98'; limit = '100' })) {
    $usage = @(@{ name = @{ value = 'cores' }; currentValue = $values.used; limit = $values.limit })
    & $checkQuota
}
$usage = @(@{ name = @{ value = 'cores' }; currentValue = '99'; limit = '100' })
Assert-Throws { & $checkQuota } 'used 99, limit 100, additional required 2'
$usage = @(@{ name = @{ value = 'cores' }; currentValue = ''; limit = '100' })
Assert-Throws { & $checkQuota } 'must be non-negative integers'
$usage = @()
Assert-Throws { & $checkQuota } '0 matching entries'

$config = Get-Configuration (Join-Path $PSScriptRoot '..\infra\config.default.json')
$config.runnerNetwork = @{ subnetPrefix = '10.10.3.0/27' }
Assert-Configuration $config
$invalid = Copy-Fixture $config
$invalid.runnerNetwork.subnetPrefix = $config.network.jumpboxSubnetPrefix
Assert-Throws { Assert-Configuration $invalid } 'overlap'
$invalid = Copy-Fixture $config
$invalid.runnerNetwork = @{ controllerSubnetPrefix = '10.10.3.0/27'; workerSubnetPrefix = '10.10.4.0/24' }
Assert-Throws { Assert-Configuration $invalid } 'retired'
$subscription = '11111111-1111-1111-1111-111111111111'
$names = @{ hubResourceGroup = 'rg-hub'; spokeResourceGroup = 'rg-spoke'; hubVnet = 'vnet-hub'; spokeVnet = 'vnet-spoke'; firewallPolicy = 'policy'; foundry = 'foundry' }
$runnerNames = Get-RunnerNames $config
$hubId = "/subscriptions/$subscription/resourceGroups/rg-hub/providers/Microsoft.Network"
$preview = @{ status = 'Succeeded'; error = $null; diagnostics = @(); changes = @(
    @{ changeType = 'Create'; resourceId = "$hubId/virtualNetworks/vnet-hub/subnets/snet-runner" }
) }
$p = @{ Stage = 'network'; SubscriptionId = $subscription; Names = $names; Config = $config }
Assert-RunnerPreview -Preview $preview @p
$retained = Copy-Fixture $preview
$retained.changes += @{ changeType = 'Ignore'; resourceId = "$hubId/virtualMachines/existing-jumpbox" }
Assert-RunnerPreview -Preview $retained @p
$platformIgnoredDisk = @{
    status = 'Succeeded'; diagnostics = @(); changes = @(@{
        changeType = 'Ignore'
        resourceId = "/subscriptions/$subscription/resourceGroups/$($runnerNames.group)/providers/Microsoft.Compute/disks/$($runnerNames.disk)"
    })
}
Assert-RunnerPreview -Preview $platformIgnoredDisk -Stage platform -SubscriptionId $subscription -Names $names -Config $config
$invalid = Copy-Fixture $platformIgnoredDisk
$invalid.changes[0].resourceId = "/subscriptions/$subscription/resourceGroups/$($runnerNames.group)/providers/Microsoft.Compute/virtualMachines/$($runnerNames.vm)"
Assert-Throws { Assert-RunnerPreview -Preview $invalid -Stage platform -SubscriptionId $subscription -Names $names -Config $config } 'Ignore for planned runner resource'
foreach ($code in @('NestedDeploymentShortCircuited', 'OtherWarning')) {
    $invalid = Copy-Fixture $preview
    $invalid.diagnostics = @(@{ code = $code; level = 'Warning'; target = 'runner-vm' })
    Assert-Throws { Assert-RunnerPreview -Preview $invalid @p } 'incomplete'
}
$invalid = Copy-Fixture $preview
$invalid.Remove('diagnostics')
Assert-Throws { Assert-RunnerPreview -Preview $invalid @p } 'diagnostics are missing'
$invalid = Copy-Fixture $preview
$invalid.status = 'Failed'
Assert-Throws { Assert-RunnerPreview -Preview $invalid @p } 'failed'
foreach ($kind in @('Delete', 'Ignore', 'Unsupported')) {
    $invalid = Copy-Fixture $preview
    $invalid.changes[0].changeType = $kind
    Assert-Throws { Assert-RunnerPreview -Preview $invalid @p } 'Unsafe'
}
$invalid = Copy-Fixture $preview
$invalid.changes[0].resourceId = "$hubId/virtualNetworks/vnet-hub"
Assert-Throws { Assert-RunnerPreview -Preview $invalid @p } 'Unexpected resource'
$principal = '22222222-2222-2222-2222-222222222222'
$project = "/subscriptions/$subscription/resourceGroups/rg-spoke/providers/Microsoft.CognitiveServices/accounts/foundry/projects/$($config.projectName)"
$rolePreview = @{ status = 'Succeeded'; diagnostics = @(); changes = @(@{
    changeType = 'Create'; resourceId = "$project/providers/Microsoft.Authorization/roleAssignments/$principal"
    after = @{ properties = @{ principalId = $principal; roleDefinitionId = "/subscriptions/$subscription/providers/Microsoft.Authorization/roleDefinitions/53ca6127-db72-4b80-b1b0-d745d6d5456d" } }
}) }
Assert-RunnerPreview -Preview $rolePreview -Stage access -SubscriptionId $subscription -Names $names -Config $config -DeploymentPrincipalId $principal
$ignoredRole = Copy-Fixture $rolePreview
$ignoredRole.changes[0].changeType = 'Ignore'
Assert-Throws { Assert-RunnerPreview -Preview $ignoredRole -Stage access -SubscriptionId $subscription -Names $names -Config $config -DeploymentPrincipalId $principal } 'Ignore for planned runner resource'
$invalid = Copy-Fixture $rolePreview
$invalid.changes[0].resourceId = $invalid.changes[0].resourceId.Replace("/projects/$($config.projectName)", '')
Assert-Throws { Assert-RunnerPreview -Preview $invalid -Stage access -SubscriptionId $subscription -Names $names -Config $config -DeploymentPrincipalId $principal } 'Unexpected project'
$hash = 'a' * 64
$release = @{ tag_name = 'v2.338.2'; assets = @(@{
    name = 'actions-runner-linux-x64-2.338.2.tar.gz'; digest = "sha256:$hash"
    browser_download_url = 'https://github.com/actions/runner/releases/download/v2.338.2/actions-runner-linux-x64-2.338.2.tar.gz'
}) }
$download = Get-RunnerReleaseSettings $release
Assert-True ($download.runnerVersion -eq '2.338.2' -and $download.runnerSha256 -eq $hash) 'Runner version/hash should be obtained from the exact verified Linux x64 asset.'
$invalid = Copy-Fixture $release
$invalid.assets[0].digest = 'sha256:not-a-hash'
Assert-Throws { Get-RunnerReleaseSettings $invalid } 'digest'
$invalid = Copy-Fixture $release
$invalid.assets[0].browser_download_url = 'https://example.invalid/runner.tar.gz'
Assert-Throws { Get-RunnerReleaseSettings $invalid } 'URL'
$environment = @{ name = 'foundry-private'; deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true } }
$policies = @(@{ name = 'main'; type = 'branch' })
Assert-RunnerEnvironment -Environment $environment -Policies $policies -Name 'foundry-private' -Branch main
Assert-RunnerEnvironment -Environment $environment -Policies @() -Name 'foundry-private' -Branch main -AllowEmptyPolicies
Assert-Throws { Assert-RunnerEnvironment -Environment $environment -Policies @() -Name 'foundry-private' -Branch main } 'will not overwrite'
Assert-Throws { Assert-RunnerEnvironment -Environment $environment -Policies @(@{ name = '*'; type = 'branch' }) -Name 'foundry-private' -Branch main } 'will not overwrite'
Assert-Throws { Assert-RunnerEnvironment -Environment $environment -Policies $policies -Name 'Foundry-private' -Branch main } 'exact'
$body = New-RunnerRegistrationBody -Location westus3 -Script "#!/bin/bash`r`necho safe" -Repository owner/repo -Name runner-name -Label foundry-private -ExpectedRunnerId 0 -RegistrationToken 'fake-bootstrap-credential'
Assert-True ($body.properties.protectedParameters[0].value -eq 'fake-bootstrap-credential') 'Bootstrap credential must be sent in a protected parameter.'
Assert-True (-not (($body.properties.source | ConvertTo-Json) -match 'fake-bootstrap-credential') -and
    -not (($body.properties.parameters | ConvertTo-Json) -match 'fake-bootstrap-credential')) 'Bootstrap credential leaked into script/ordinary parameters.'
Assert-True (-not $body.properties.source.script.Contains("`r")) 'Guest script requires Unix line endings.'
Assert-True (-not (Test-RunnerCommandCompleted @{ properties = @{ provisioningState = 'Succeeded' } })) 'Provisioning-state success alone must not confirm guest execution.'
Assert-True (Test-RunnerCommandCompleted @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = 'RUNNER_SERVICE_STARTED' } } }) 'Successful guest acknowledgement should be accepted.'
Assert-Throws { Test-RunnerCommandCompleted @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 1; output = 'RUNNER_SERVICE_STARTED' } } } } 'did not confirm'

$runnerFixture = @{ vmSize = 'Standard_D2s_v4'; osDiskSizeGB = 64; adminUsername = 'runneradmin'; runnerVersion = '2.338.2'; runnerSha256 = $hash }
$nicId = "/subscriptions/$subscription/resourceGroups/$($runnerNames.group)/providers/Microsoft.Network/networkInterfaces/$($runnerNames.nic)"
$subnetId = "$hubId/virtualNetworks/vnet-hub/subnets/snet-runner"
$vmFixture = @{
    tags = @{ runnerBootstrapVersion = '2.338.2'; runnerBootstrapSha256 = $hash }
    properties = @{
        provisioningState = 'Succeeded'; hardwareProfile = @{ vmSize = 'Standard_D2s_v4' }
        networkProfile = @{ networkInterfaces = @(@{ id = $nicId }) }
        storageProfile = @{ osDisk = @{ diskSizeGB = 64 }; imageReference = @{ publisher = 'Canonical'; offer = '0001-com-ubuntu-server-jammy'; sku = '22_04-lts-gen2' } }
        securityProfile = @{ securityType = 'TrustedLaunch'; encryptionAtHost = $true; uefiSettings = @{ secureBootEnabled = $true; vTpmEnabled = $true } }
        osProfile = @{ adminUsername = 'runneradmin'; linuxConfiguration = @{ disablePasswordAuthentication = $true; ssh = @{ publicKeys = @(@{ keyData = 'ssh-rsa test-public-key' }) } } }
    }
}
$nicFixture = @{ id = $nicId; properties = @{
    enableIPForwarding = $false; dnsSettings = @{ dnsServers = @('10.10.1.4') }
    ipConfigurations = @(@{ properties = @{ subnet = @{ id = $subnetId } } })
} }
$v = @{ Runner = $runnerFixture; SubnetId = $subnetId; PublicKey = 'ssh-rsa test-public-key'; FirewallIp = '10.10.1.4' }
Assert-RunnerVm -Vm $vmFixture -Nic $nicFixture @v
$invalid = Copy-Fixture $vmFixture
$invalid.tags.Remove('runnerBootstrapVersion')
Assert-Throws { Assert-RunnerVm -Vm $invalid -Nic $nicFixture @v } 'bootstrap metadata'
$invalid = Copy-Fixture $vmFixture
$invalid.identity = @{ type = 'SystemAssigned' }
Assert-Throws { Assert-RunnerVm -Vm $invalid -Nic $nicFixture @v } 'Existing runner VM'
$invalid = Copy-Fixture $vmFixture
$invalid.properties.networkProfile.networkInterfaces += @{ id = 'unexpected-nic' }
Assert-Throws { Assert-RunnerVm -Vm $invalid -Nic $nicFixture @v } 'Existing runner VM'
$invalid = Copy-Fixture $nicFixture
$invalid.properties.ipConfigurations[0].properties.publicIPAddress = @{ id = 'unexpected-public-ip' }
Assert-Throws { Assert-RunnerVm -Vm $vmFixture -Nic $invalid @v } 'Existing runner NIC'

$directory = Join-Path ([IO.Path]::GetTempPath()) "foundry-runner-tests-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $directory | Out-Null
try {
    $localConfig = Join-Path $directory 'config.local.json'
    $localRunner = Join-Path $directory 'runner.local.json'
    Copy-Item (Join-Path $PSScriptRoot '..\infra\config.default.json') $localConfig
    $init = Join-Path $PSScriptRoot '..\scripts\Initialize-Runner.ps1'
    & $init -ConfigurationPath $localConfig -RunnerConfigurationPath $localRunner
    $savedConfig = Get-Content $localConfig -Raw
    $savedRunner = Get-Content $localRunner -Raw
    & $init -ConfigurationPath $localConfig -RunnerConfigurationPath $localRunner
    Assert-True ((Get-Content $localConfig -Raw) -ceq $savedConfig -and (Get-Content $localRunner -Raw) -ceq $savedRunner) 'Rerunning initialization must preserve existing configuration byte-for-byte.'
    Assert-Throws { & $init -ConfigurationPath $localConfig -RunnerConfigurationPath $localRunner -SubnetPrefix '10.10.4.0/27' } 'overwrite'
    $protected = New-RunnerProtectedJson $body
    try {
        $acl = Get-Acl -LiteralPath $protected
        Assert-True $acl.AreAccessRulesProtected 'Temporary registration request must disable inherited access.'
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        Assert-True (@($acl.Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -ne $sid }).Count -eq 0) 'Temporary request must grant access only to the current administrator.'
    } finally { Remove-Item -LiteralPath $protected -Force }
    $keyPath = Join-Path $directory 'administrator-key'
    'existing-private-key-fixture' | Set-Content -LiteralPath $keyPath
    'ssh-rsa existing-public-key-fixture' | Set-Content -LiteralPath "$keyPath.pub"
    $keyHashes = @((Get-FileHash $keyPath).Hash, (Get-FileHash "$keyPath.pub").Hash)
    $keyFunction = $setupAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'New-AdministratorKey'
    }, $true).Body.GetScriptBlock()
    & $keyFunction -Path $keyPath
    Assert-True ((Get-FileHash $keyPath).Hash -eq $keyHashes[0] -and
        (Get-FileHash "$keyPath.pub").Hash -eq $keyHashes[1]) 'Resuming setup must not regenerate either existing SSH key.'

    $deploymentRunner = Get-Content $localRunner -Raw | ConvertFrom-Json -AsHashtable
    $deploymentRunner.repository = 'owner/repo'
    $deploymentRunner.runnerVersion = '2.338.2'
    $deploymentRunner.runnerSha256 = $hash
    $deploymentRunner.subscriptionId = $subscription
    $deploymentRunner.sshKeyPath = $keyPath
    $deploymentRunner | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $localRunner
    $global:RunnerDeploymentTestState = @{
        SubscriptionId = $subscription; Names = $names; RunnerNames = $runnerNames
        Exists = $false; Events = @(); ParameterFiles = @()
    }
    function global:az {
        $cliArguments = @($args)
        $global:LASTEXITCODE = 0
        $state = $global:RunnerDeploymentTestState
        if ($cliArguments[0] -eq 'account') {
            return (@{ id = $state.SubscriptionId; environmentName = 'AzureCloud'; user = @{ type = 'user' } } | ConvertTo-Json -Depth 5)
        }
        if ($cliArguments[0] -eq 'ad') { return (@{ id = $state.SubscriptionId } | ConvertTo-Json) }
        if ($cliArguments[0] -eq 'group' -and $cliArguments[1] -eq 'list') {
            if (-not $state.Exists) { return '[]' }
            return (ConvertTo-Json -InputObject @(@{ name = $state.RunnerNames.group; tags = @{
                runnerPool = $state.RunnerNames.pool; runnerType = 'persistent'
            } }) -Depth 5)
        }
        if ($cliArguments[0] -eq 'deployment' -and $cliArguments[2] -eq 'show') {
            return (@{ properties = @{ provisioningState = 'Succeeded'; outputs = @{
                resourceNames = @{ value = $state.Names }
            } } } | ConvertTo-Json -Depth 10)
        }
        if ($cliArguments[0] -eq 'deployment' -and $cliArguments[2] -in @('what-if', 'create')) {
            $verb = $cliArguments[2]
            $state.Events += $verb
            $parameterIndex = [Array]::IndexOf($cliArguments, '--parameters')
            $state.ParameterFiles += $cliArguments[$parameterIndex + 1].Substring(1)
            if ($verb -eq 'what-if') {
                Assert-True ($cliArguments -contains '--no-pretty-print') 'Runner previews must request JSON, not formatted output.'
                return '{"status":"Succeeded","diagnostics":[],"changes":[]}'
            }
            Assert-True ($cliArguments -notcontains '--no-pretty-print') 'Preview-only flags must not leak into the create command.'
            $state.Exists = $true
            return '{"properties":{"provisioningState":"Succeeded"}}'
        }
        throw "Unexpected Azure command in runner test: $($cliArguments -join ' ')"
    }
    try {
        $deploy = Join-Path $PSScriptRoot '..\scripts\Deploy-Runner.ps1'
        $paths = @{ ConfigurationPath = $localConfig; RunnerConfigurationPath = $localRunner }
        & $deploy -Stage group @paths
        Assert-True (($global:RunnerDeploymentTestState.Events -join ',') -eq 'what-if') 'Preview must not apply a deployment.'
        & $deploy -Stage group @paths -Apply
        & $deploy -Stage group @paths -Apply
        Assert-True (($global:RunnerDeploymentTestState.Events -join ',') -eq 'what-if,what-if,create,what-if,create') 'Initial and resumed deployments must each pass a JSON preview before applying.'
        foreach ($parameterFile in $global:RunnerDeploymentTestState.ParameterFiles) {
            Assert-True (-not (Test-Path -LiteralPath $parameterFile)) 'Preview/deployment parameter files must be removed after completion.'
        }
    } finally {
        Remove-Item Function:\az
        Remove-Variable RunnerDeploymentTestState -Scope Global
    }
    $startRunner = $setupAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'Start-RepositoryRunner'
    }, $true).Body.GetScriptBlock()
    $global:RunnerRegistrationTestState = @{
        ExistingCommand = $true; ExecutionState = 'Succeeded'; PutCount = 0; DeleteCount = 0
        RunnerName = $runnerNames.pool
    }
    function global:Get-RepositoryRunners {
        param($Repository)
        return @{ id = 21; name = $global:RunnerRegistrationTestState.RunnerName; status = 'online'; os = 'linux'; labels = @(@{ name = 'foundry-private' }) }
    }
    function global:az {
        $cliArguments = @($args)
        $global:LASTEXITCODE = 0
        $state = $global:RunnerRegistrationTestState
        Assert-True ($cliArguments[0] -eq 'rest') 'Registration test must not invoke an infrastructure deployment.'
        $method = $cliArguments[[Array]::IndexOf($cliArguments, '--method') + 1]
        $url = $cliArguments[[Array]::IndexOf($cliArguments, '--url') + 1]
        if ($method -eq 'get' -and $url -match '/runCommands\?') {
            if ($state.ExistingCommand) { return '{"value":[{"name":"register-persistent-runner"}]}' }
            return '{"value":[]}'
        }
        if ($method -eq 'get' -and $url -match '/runCommands/register-persistent-runner\?') {
            Assert-True (-not $url.Contains('&')) 'Windows az.cmd must not receive an unquoted shell separator in the status URL.'
            $queryIndex = [Array]::IndexOf($cliArguments, '--url-parameters')
            Assert-True ($queryIndex -ge 0 -and $cliArguments[$queryIndex + 1] -ceq '$expand=instanceView') 'Status reads must request instanceView as a separate query argument.'
            return (@{ properties = @{ instanceView = @{
                executionState = $state.ExecutionState; exitCode = 0; output = 'RUNNER_SERVICE_STARTED'
            } } } | ConvertTo-Json -Depth 5)
        }
        if ($method -eq 'put') { $state.PutCount++; return '{}' }
        if ($method -eq 'delete') { $state.DeleteCount++; return '{}' }
        throw "Unexpected registration test request: $method"
    }
    try {
        $arguments = @{ Runner = $deploymentRunner; Config = $config; RunnerNames = $runnerNames }
        $runnerId = & $startRunner @arguments
        Assert-True ($runnerId -eq 21 -and $global:RunnerRegistrationTestState.PutCount -eq 0 -and
            $global:RunnerRegistrationTestState.DeleteCount -eq 1) 'Completed registration must verify online state and finish without re-executing the guest command.'
        $global:RunnerRegistrationTestState.ExistingCommand = $false
        $global:RunnerRegistrationTestState.PutCount = 0
        $global:RunnerRegistrationTestState.DeleteCount = 0
        $runnerId = & $startRunner @arguments
        Assert-True ($runnerId -eq 21 -and $global:RunnerRegistrationTestState.PutCount -eq 1) 'Fresh command polling must also use the Windows-safe query arguments.'
        $global:RunnerRegistrationTestState.ExistingCommand = $true
        $global:RunnerRegistrationTestState.ExecutionState = 'Running'
        $global:RunnerRegistrationTestState.PutCount = 0
        $global:RunnerRegistrationTestState.DeleteCount = 0
        Assert-Throws { & $startRunner @arguments } 'it was not replayed'
        Assert-True ($global:RunnerRegistrationTestState.PutCount -eq 0 -and
            $global:RunnerRegistrationTestState.DeleteCount -eq 0) 'An active command must not be replayed or removed.'
    } finally {
        Remove-Item Function:\az
        Remove-Item Function:\Get-RepositoryRunners
        Remove-Variable RunnerRegistrationTestState -Scope Global
    }
    foreach ($file in @('runner', 'runner-network', 'runner-group')) {
        $output = Join-Path $directory "$file.json"
        & az bicep build --file (Join-Path $PSScriptRoot "..\infra\$file.bicep") --outfile $output --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw "Bicep build failed: $file" }
        if ($file -eq 'runner') {
            $template = Get-Content $output -Raw | ConvertFrom-Json -AsHashtable
            $resources = @(Get-TemplateResources $template)
            $vm = @($resources | Where-Object type -eq 'Microsoft.Compute/virtualMachines')
            $nic = @($resources | Where-Object type -eq 'Microsoft.Network/networkInterfaces')
            Assert-True ($vm.Count -eq 1 -and $nic.Count -eq 1) 'Persistent runner must have exactly one VM and NIC.'
            Assert-True ($vm[0].tags -match 'runnerBootstrapVersion' -and $vm[0].tags -match 'runnerBootstrapSha256' -and
                $vm[0].tags -match 'runnerVersion' -and $vm[0].tags -match 'runnerSha256') 'The VM itself must receive the configured bootstrap version/hash metadata.'
            Assert-True (-not $vm[0]['identity']) 'Workflow VM must not receive an Azure managed identity.'
            Assert-True (-not $nic[0].properties.ipConfigurations[0].properties['publicIPAddress']) 'Runner NIC must have no public IP.'
            Assert-True ($vm[0].properties.securityProfile.encryptionAtHost -and $vm[0].properties.securityProfile.uefiSettings.secureBootEnabled) 'Runner VM must use host encryption and Secure Boot.'
            Assert-True (@($resources | Where-Object { $_.type -match 'vault|publicIPAddresses' }).Count -eq 0) 'Persistent runner must not add a vault or public IP.'
            $federation = @($resources | Where-Object type -like '*/federatedIdentityCredentials')[0]
            Assert-True ($federation.properties.subject -match 'environment:') 'OIDC trust must be constrained to the dedicated deployment environment.'
            Assert-True ($federation.properties.subject -match "parameters\('githubSubjectPrefix'\)") 'Federation must use the GitHub-reported prefix rather than reconstructing a name-only subject.'
        }
    }
} finally {
    foreach ($file in Get-ChildItem -LiteralPath $directory -File) { Remove-Item -LiteralPath $file.FullName -Force }
    Remove-Item -LiteralPath $directory
}
Write-Host 'Persistent runner tests passed: private VM structure, scoped previews, SHA256 metadata, environment restrictions, protected registration, guest status and rerun preservation.'
