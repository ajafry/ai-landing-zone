@description('Existing private-endpoint NSG. Its other rules are not rewritten.')
param nsgName string
@description('Only the dedicated runner subnet may call the existing workload endpoints.')
param runnerSubnetPrefix string
@description('Existing private-endpoint subnet.')
param endpointSubnetPrefix string

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' existing = { name: nsgName }
resource rule 'Microsoft.Network/networkSecurityGroups/securityRules@2024-05-01' = {
  parent: nsg
  name: 'HttpsFromRunner'
  properties: {
    priority: 120
    direction: 'Inbound'
    access: 'Allow'
    protocol: 'Tcp'
    sourceAddressPrefix: runnerSubnetPrefix
    sourcePortRange: '*'
    destinationAddressPrefix: endpointSubnetPrefix
    destinationPortRange: '443'
  }
}
