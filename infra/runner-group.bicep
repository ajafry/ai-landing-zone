targetScope = 'subscription'

@description('Name of the separate persistent-runner resource group.')
param name string
@description('Existing workload region.')
param location string
@description('Workload tags plus runner ownership markers.')
param tags object

resource runnerGroup 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: name
  location: location
  tags: tags
}
output resourceGroupName string = runnerGroup.name
