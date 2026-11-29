@description('Existing Foundry account. This template never updates it.')
param accountName string
@description('Existing project.')
param projectName string
@description('Unattached GitHub OIDC deployment identity object ID, not its client ID.')
param deploymentPrincipalId string

resource project 'Microsoft.CognitiveServices/accounts/projects@2025-06-01' existing = { name: '${accountName}/${projectName}' }
resource access 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: project
  name: guid(project.id, deploymentPrincipalId, 'runner-foundry-user')
  properties: {
    principalId: deploymentPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '53ca6127-db72-4b80-b1b0-d745d6d5456d')
  }
}
output roleAssignmentId string = access.id
