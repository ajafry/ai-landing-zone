import { Configuration } from './types.bicep'

@description('Existing landing-zone configuration. No Foundry resources are redeployed.')
param config Configuration
@description('Validated nonsecret persistent-runner settings.')
param runner object
@description('Existing hub resource group.')
param hubResourceGroupName string
@description('Existing hub VNet.')
param hubVnetName string
@description('Existing Firewall private IP and DNS proxy.')
param firewallPrivateIp string
@description('Administrator SSH public key; never the private key.')
param sshPublicKey string
@description('Repository subject prefix reported by the GitHub OIDC API, retaining immutable owner/repository IDs when enabled.')
param githubSubjectPrefix string

var stem = '${config.workloadName}-${config.nameSuffix}'
var tags = union(config.tags, { runnerPool: 'runner-${stem}', runnerType: 'persistent' })
resource deploymentIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: 'id-${stem}-agent-deploy'
  location: config.location
  tags: union(tags, { runnerBootstrapVersion: runner.runnerVersion, runnerBootstrapSha256: runner.runnerSha256 })
}
resource federation 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2024-11-30' = {
  parent: deploymentIdentity
  name: 'github-deployment'
  properties: {
    issuer: 'https://token.actions.githubusercontent.com'
    audiences: ['api://AzureADTokenExchange']
    subject: '${githubSubjectPrefix}:environment:${runner.githubEnvironment}'
  }
}
module machine './modules/runner-vm.bicep' = {
  name: 'runner-vm'
  params: {
    name: 'vm-${stem}-runner'
    location: config.location
    tags: tags
    subnetId: resourceId(hubResourceGroupName, 'Microsoft.Network/virtualNetworks/subnets', hubVnetName, 'snet-runner')
    dnsServerIp: firewallPrivateIp
    sshPublicKey: sshPublicKey
    runner: runner
  }
}
output runnerResourceGroup string = resourceGroup().name
output runnerName string = machine.outputs.vmName
output deploymentClientId string = deploymentIdentity.properties.clientId
output deploymentPrincipalId string = deploymentIdentity.properties.principalId
output deploymentIdentityId string = deploymentIdentity.id
output subscriptionId string = subscription().subscriptionId
output tenantId string = subscription().tenantId
