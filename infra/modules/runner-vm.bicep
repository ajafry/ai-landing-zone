@description('Runner VM name, also used as its Linux hostname.')
param name string
@description('Existing workload region.')
param location string
@description('Workload tags and persistent-runner ownership markers.')
param tags object
@description('Existing dedicated runner subnet.')
param subnetId string
@description('Existing Firewall DNS proxy address.')
param dnsServerIp string
@description('Administrator SSH public key.')
param sshPublicKey string
@description('Validated nonsecret VM and runner-download settings.')
param runner object

var bootstrap = replace(replace(loadTextContent('../../scripts/runner/bootstrap.sh'), '__VERSION__', runner.runnerVersion), '__SHA256__', runner.runnerSha256)
var cloudConfig = {
  write_files: [{ path: '/opt/runner-bootstrap.sh', permissions: '0700', content: bootstrap }]
  runcmd: ['bash /opt/runner-bootstrap.sh']
}
resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: 'nic-${name}'
  location: location
  tags: tags
  properties: {
    enableIPForwarding: false
    dnsSettings: { dnsServers: [dnsServerIp] }
    ipConfigurations: [{ name: 'private', properties: { privateIPAllocationMethod: 'Dynamic', subnet: { id: subnetId } } }]
  }
}
resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: name
  location: location
  tags: union(tags, { runnerBootstrapVersion: runner.runnerVersion, runnerBootstrapSha256: runner.runnerSha256 })
  properties: {
    hardwareProfile: { vmSize: runner.vmSize }
    securityProfile: {
      securityType: 'TrustedLaunch'
      encryptionAtHost: true
      uefiSettings: { secureBootEnabled: true, vTpmEnabled: true }
    }
    storageProfile: {
      imageReference: { publisher: 'Canonical', offer: '0001-com-ubuntu-server-jammy', sku: '22_04-lts-gen2', version: 'latest' }
      osDisk: {
        name: 'os-${name}'
        createOption: 'FromImage'
        diskSizeGB: runner.osDiskSizeGB
        managedDisk: { storageAccountType: 'StandardSSD_LRS' }
        deleteOption: 'Delete'
      }
    }
    osProfile: {
      computerName: name
      adminUsername: runner.adminUsername
      customData: base64('#cloud-config\n${string(cloudConfig)}')
      linuxConfiguration: {
        disablePasswordAuthentication: true
        provisionVMAgent: true
        ssh: { publicKeys: [{ path: '/home/${runner.adminUsername}/.ssh/authorized_keys', keyData: sshPublicKey }] }
        patchSettings: { patchMode: 'AutomaticByPlatform', assessmentMode: 'AutomaticByPlatform' }
      }
    }
    networkProfile: { networkInterfaces: [{ id: nic.id, properties: { primary: true, deleteOption: 'Delete' } }] }
    diagnosticsProfile: { bootDiagnostics: { enabled: false } }
  }
}
output vmName string = vm.name
