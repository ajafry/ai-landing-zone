targetScope = 'subscription'

import { Configuration } from './types.bicep'

@description('Landing-zone configuration with the approved runnerNetwork block. No Foundry resources are deployed.')
param config Configuration
@description('Existing hub resource group.')
param hubResourceGroupName string
@description('Existing hub VNet.')
param hubVnetName string
@description('Existing firewall policy.')
param firewallPolicyName string
@description('Existing hub firewall private IP and DNS proxy.')
param firewallPrivateIp string
@description('Existing spoke resource group.')
param spokeResourceGroupName string
@description('Existing spoke VNet, used only to locate its endpoint NSG.')
param spokeVnetName string
@description('Additional reviewed HTTPS FQDNs; never a blanket wildcard.')
param additionalFqdns string[] = []

module network './modules/runner-network.bicep' = {
  name: 'runner-network-prerequisites'
  scope: resourceGroup(hubResourceGroupName)
  params: {
    location: config.location
    tags: union(config.tags, { runnerPool: 'runner-${config.workloadName}-${config.nameSuffix}', runnerType: 'persistent' })
    hubVnetName: hubVnetName
    firewallPolicyName: firewallPolicyName
    firewallPrivateIp: firewallPrivateIp
    bastionSubnetPrefix: config.network.bastionSubnetPrefix
    endpointSubnetPrefix: config.network.privateEndpointSubnetPrefix
    runnerSubnetPrefix: config.runnerNetwork!.subnetPrefix
    additionalFqdns: additionalFqdns
  }
}

module access './modules/runner-endpoint-access.bicep' = {
  name: 'runner-private-endpoint-network-access'
  scope: resourceGroup(spokeResourceGroupName)
  params: {
    nsgName: 'nsg-${spokeVnetName}-endpoints'
    runnerSubnetPrefix: config.runnerNetwork!.subnetPrefix
    endpointSubnetPrefix: config.network.privateEndpointSubnetPrefix
  }
}

output runnerSubnetId string = network.outputs.runnerSubnetId
