#Requires -Version 7.2
[CmdletBinding()]
param(
    [string] $ConfigurationPath = (Join-Path $PSScriptRoot '..\infra\config.local.json'),
    [string] $RunnerConfigurationPath = (Join-Path $PSScriptRoot '..\infra\runner.config.local.json'),
    [string] $SubnetPrefix = '10.10.3.0/27'
)
. (Join-Path $PSScriptRoot 'Runner.Common.ps1')
$ConfigurationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigurationPath)
$RunnerConfigurationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RunnerConfigurationPath)
if ($ConfigurationPath -eq $RunnerConfigurationPath) { throw 'Use separate landing-zone and runner configuration files.' }
foreach ($path in @($ConfigurationPath, $RunnerConfigurationPath)) {
    if (-not (Test-Path -LiteralPath (Split-Path -Parent $path) -PathType Container)) { throw "Configuration directory is missing: $path" }
}
$exists = Test-Path -LiteralPath $ConfigurationPath
$runnerExists = Test-Path -LiteralPath $RunnerConfigurationPath
$config = Get-Configuration $(if ($exists) { $ConfigurationPath } else { Join-Path $PSScriptRoot '..\infra\config.default.json' })
$runnerSource = if ($runnerExists) { $RunnerConfigurationPath } else { Join-Path $PSScriptRoot '..\infra\runner.config.default.json' }
$null = Get-RunnerConfiguration -Path $runnerSource -NetworkOnly
$add = -not $config['runnerNetwork']
if ($add) { $config.runnerNetwork = @{ subnetPrefix = $SubnetPrefix } }
elseif ($PSBoundParameters.ContainsKey('SubnetPrefix') -and $config.runnerNetwork.subnetPrefix -ne $SubnetPrefix) {
    throw 'Initialization will not overwrite an existing runner subnet prefix.'
}
Assert-Configuration $config
if (-not $exists -or $add) { $config | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $ConfigurationPath -Encoding utf8 }
if (-not $runnerExists) { Copy-Item -LiteralPath $runnerSource -Destination $RunnerConfigurationPath }
Write-Host 'Local persistent-runner configuration initialized. No Azure or GitHub changes were made.'
