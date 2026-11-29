@description('Existing hub region.')
param location string
@description('Workload tags and runner ownership markers.')
param tags object
@description('Existing hub VNet.')
param hubVnetName string
@description('Existing Firewall policy. Its original groups are not rewritten.')
param firewallPolicyName string
@description('Existing Firewall private IP and DNS proxy.')
param firewallPrivateIp string
@description('Existing Bastion subnet.')
param bastionSubnetPrefix string
@description('Existing workload private-endpoint subnet.')
param endpointSubnetPrefix string
@description('New persistent-runner subnet.')
param runnerSubnetPrefix string
@description('Additional explicitly approved HTTPS FQDNs.')
param additionalFqdns string[] = []

var httpsHosts = [
  'github.com'
  'api.github.com'
  'raw.githubusercontent.com'
  'releases.astral.sh'
  '*.actions.githubusercontent.com'
  'codeload.github.com'
  'objects.githubusercontent.com'
  'objects-origin.githubusercontent.com'
  'github-releases.githubusercontent.com'
  'github-registry-files.githubusercontent.com'
  'release-assets.githubusercontent.com'
  '*.blob.${environment().suffixes.storage}'
  replace(replace(environment().resourceManager, 'https://', ''), '/', '')
  replace(replace(environment().authentication.loginEndpoint, 'https://', ''), '/', '')
  '*.${replace(replace(environment().authentication.loginEndpoint, 'https://', ''), '/', '')}'
  'packages.microsoft.com'
  'pypi.org'
  'files.pythonhosted.org'
]
var ubuntuHosts = ['azure.archive.ubuntu.com', 'archive.ubuntu.com', 'security.ubuntu.com']
resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${hubVnetName}-runner'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'SshFromBastion'
        properties: {
          priority: 100, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
          sourceAddressPrefix: bastionSubnetPrefix, sourcePortRange: '*', destinationAddressPrefix: '*', destinationPortRange: '22'
        }
      }
      {
        name: 'DenyOtherInbound'
        properties: {
          priority: 4000, direction: 'Inbound', access: 'Deny', protocol: '*'
          sourceAddressPrefix: '*', sourcePortRange: '*', destinationAddressPrefix: '*', destinationPortRange: '*'
        }
      }
      {
        name: 'FirewallDns'
        properties: {
          priority: 100, direction: 'Outbound', access: 'Allow', protocol: '*'
          sourceAddressPrefix: '*', sourcePortRange: '*', destinationAddressPrefix: firewallPrivateIp, destinationPortRange: '53'
        }
      }
      {
        name: 'AzureVmAgent'
        properties: {
          priority: 110, direction: 'Outbound', access: 'Allow', protocol: 'Tcp'
          sourceAddressPrefix: '*', sourcePortRange: '*', destinationAddressPrefixes: ['168.63.129.16', '169.254.169.254']
          destinationPortRanges: ['80', '443', '32526']
        }
      }
      {
        name: 'PrivateFoundryHttps'
        properties: {
          priority: 200, direction: 'Outbound', access: 'Allow', protocol: 'Tcp'
          sourceAddressPrefix: '*', sourcePortRange: '*', destinationAddressPrefix: endpointSubnetPrefix, destinationPortRange: '443'
        }
      }
      {
        name: 'DenyOtherPrivateNetworks'
        properties: {
          priority: 300, direction: 'Outbound', access: 'Deny', protocol: '*'
          sourceAddressPrefix: '*', sourcePortRange: '*', destinationAddressPrefixes: ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16']
          destinationPortRange: '*'
        }
      }
      {
        name: 'WebViaFirewall'
        properties: {
          priority: 310, direction: 'Outbound', access: 'Allow', protocol: 'Tcp'
          sourceAddressPrefix: '*', sourcePortRange: '*', destinationAddressPrefix: 'Internet', destinationPortRanges: ['80', '443']
        }
      }
      {
        name: 'DenyOtherOutbound'
        properties: {
          priority: 4000, direction: 'Outbound', access: 'Deny', protocol: '*'
          sourceAddressPrefix: '*', sourcePortRange: '*', destinationAddressPrefix: '*', destinationPortRange: '*'
        }
      }
    ]
  }
}
resource routes 'Microsoft.Network/routeTables@2024-05-01' = {
  name: 'rt-${hubVnetName}-runners'
  location: location
  tags: tags
  properties: {
    disableBgpRoutePropagation: true
    routes: [{ name: 'DefaultViaFirewall', properties: { addressPrefix: '0.0.0.0/0', nextHopType: 'VirtualAppliance', nextHopIpAddress: firewallPrivateIp } }]
  }
}
resource hub 'Microsoft.Network/virtualNetworks@2024-05-01' existing = { name: hubVnetName }
resource subnet 'Microsoft.Network/virtualNetworks/subnets@2024-05-01' = {
  parent: hub
  name: 'snet-runner'
  properties: {
    addressPrefix: runnerSubnetPrefix
    networkSecurityGroup: { id: nsg.id }
    routeTable: { id: routes.id }
    defaultOutboundAccess: false
    privateEndpointNetworkPolicies: 'Enabled'
  }
}
resource policy 'Microsoft.Network/firewallPolicies@2024-05-01' existing = { name: firewallPolicyName }
resource egress 'Microsoft.Network/firewallPolicies/ruleCollectionGroups@2024-05-01' = {
  parent: policy
  name: 'github-runner-egress'
  properties: {
    priority: 200
    ruleCollections: [{
      name: 'RunnerWeb'
      priority: 100
      ruleCollectionType: 'FirewallPolicyFilterRuleCollection'
      action: { type: 'Allow' }
      rules: [
        {
          name: 'GithubAzureAndPython'
          ruleType: 'ApplicationRule'
          sourceAddresses: [runnerSubnetPrefix]
          protocols: [{ protocolType: 'Https', port: 443 }]
          targetFqdns: union(httpsHosts, ubuntuHosts, additionalFqdns)
          terminateTLS: false
        }
        {
          name: 'SignedUbuntuRepositories'
          ruleType: 'ApplicationRule'
          sourceAddresses: [runnerSubnetPrefix]
          protocols: [{ protocolType: 'Http', port: 80 }]
          targetFqdns: ubuntuHosts
          terminateTLS: false
        }
      ]
    }]
  }
}
output runnerSubnetId string = subnet.id
