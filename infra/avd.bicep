// Azure Virtual Desktop: one Entra-joined Windows 11 Enterprise multi-session
// personal session host, with host pool, desktop app group, workspace and RBAC.
// Resource-group scope. Idle Guardian (main.bicep) is deployed on top afterwards.

@description('Azure region for all resources.')
param location string = 'canadacentral'

@description('Short suffix used in resource names.')
param suffix string = 'ampsecure-avd-cac'

@description('Session host VM name (Windows computer name must be <= 15 chars).')
@maxLength(15)
param vmName string = 'vm-avd-cac-01'

@description('Session host VM size.')
param vmSize string = 'Standard_D4ads_v7'

@description('Local admin user name (unused for sign-in once Entra-joined; required by Azure).')
param adminUsername string = 'avdlocaladmin'

@secure()
@description('Local admin password.')
param adminPassword string

@description('Entra object ID of the user (or group) allowed to use the desktop and sign in to the VM.')
param userObjectId string

@description('principalType of userObjectId.')
@allowed(['User', 'Group'])
param userPrincipalType string = 'User'

@description('Host pool registration token lifetime base time. Leave default.')
param baseTime string = utcNow('u')

var vnetName = 'vnet-avd-cac'
var subnetName = 'snet-avd-hosts'
var nsgName = 'nsg-avd-hosts'
var hostPoolName = 'hp-${suffix}'
var appGroupName = 'dag-${suffix}'
var workspaceName = 'ws-${suffix}'
var nicName = 'nic-${vmName}'
var osDiskName = 'osdisk-${vmName}'

var desktopVirtualizationUserRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '1d18fff3-a72a-46b5-b4a9-0b38a3cd7e63')
var vmUserLoginRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'fb879df8-f326-4884-b1cf-06f3ad86be52')

// ---------------- Network (no public IP, no inbound rules) ----------------
resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: nsgName
  location: location
  properties: {
    securityRules: []
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetName
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: ['10.20.0.0/24']
    }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: '10.20.0.0/26'
          networkSecurityGroup: {
            id: nsg.id
          }
        }
      }
    ]
  }
}

// ---------------- AVD control plane ----------------
resource hostPool 'Microsoft.DesktopVirtualization/hostPools@2024-04-03' = {
  name: hostPoolName
  location: location
  properties: {
    friendlyName: 'Ampsecure AVD (Canada Central)'
    hostPoolType: 'Personal'
    personalDesktopAssignmentType: 'Automatic'
    loadBalancerType: 'Persistent'
    preferredAppGroupType: 'Desktop'
    startVMOnConnect: true
    // Entra-joined host + Entra SSO
    customRdpProperty: 'targetisaadjoined:i:1;enablerdsaadauth:i:1;use multimon:i:0;screen mode id:i:2;audiomode:i:0;videoplaybackmode:i:1;redirectclipboard:i:1;'
    registrationInfo: {
      expirationTime: dateTimeAdd(baseTime, 'PT24H')
      registrationTokenOperation: 'Update'
    }
  }
}

resource appGroup 'Microsoft.DesktopVirtualization/applicationGroups@2024-04-03' = {
  name: appGroupName
  location: location
  properties: {
    applicationGroupType: 'Desktop'
    hostPoolArmPath: hostPool.id
    friendlyName: 'Ampsecure Desktop'
  }
}

resource workspace 'Microsoft.DesktopVirtualization/workspaces@2024-04-03' = {
  name: workspaceName
  location: location
  properties: {
    friendlyName: 'Ampsecure Workspace'
    applicationGroupReferences: [
      appGroup.id
    ]
  }
}

// ---------------- Session host VM ----------------
resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: nicName
  location: location
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: {
            id: '${vnet.id}/subnets/${subnetName}'
          }
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: vmName
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    licenseType: 'Windows_Client'
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
    storageProfile: {
      imageReference: {
        publisher: 'microsoftwindowsdesktop'
        offer: 'windows-11'
        sku: 'win11-24h2-avd'
        version: 'latest'
      }
      osDisk: {
        name: osDiskName
        createOption: 'FromImage'
        managedDisk: {
          storageAccountType: 'Premium_LRS'
        }
        deleteOption: 'Delete'
      }
    }
    osProfile: {
      computerName: vmName
      adminUsername: adminUsername
      adminPassword: adminPassword
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
          properties: {
            deleteOption: 'Delete'
          }
        }
      ]
    }
  }
}

// Joins the VM to Entra ID.
resource aadLogin 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = {
  parent: vm
  name: 'AADLoginForWindows'
  location: location
  properties: {
    publisher: 'Microsoft.Azure.ActiveDirectory'
    type: 'AADLoginForWindows'
    typeHandlerVersion: '2.0'
    autoUpgradeMinorVersion: true
  }
}

// Installs RDAgent + boot loader and registers with the host pool.
resource avdAgent 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = {
  parent: vm
  name: 'AVDAgentDSC'
  location: location
  properties: {
    publisher: 'Microsoft.Powershell'
    type: 'DSC'
    typeHandlerVersion: '2.73'
    autoUpgradeMinorVersion: true
    settings: {
      modulesUrl: 'https://raw.githubusercontent.com/Azure/RDS-Templates/master/ARM-wvd-templates/DSC/Configuration.zip'
      configurationFunction: 'Configuration.ps1\\AddSessionHost'
      properties: {
        hostPoolName: hostPool.name
        registrationInfoTokenCredential: {
          UserName: 'PLACEHOLDER_DO_NOT_USE'
          Password: 'PrivateSettingsRef:RegistrationInfoToken'
        }
        aadJoin: true
      }
    }
    protectedSettings: {
      Items: {
        RegistrationInfoToken: hostPool.listRegistrationTokens().value[0].token
      }
    }
  }
  dependsOn: [
    aadLogin
  ]
}

// ---------------- Access ----------------
resource dagUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(appGroup.id, userObjectId, desktopVirtualizationUserRole)
  scope: appGroup
  properties: {
    roleDefinitionId: desktopVirtualizationUserRole
    principalId: userObjectId
    principalType: userPrincipalType
  }
}

resource vmLogin 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vm.id, userObjectId, vmUserLoginRole)
  scope: vm
  properties: {
    roleDefinitionId: vmUserLoginRole
    principalId: userObjectId
    principalType: userPrincipalType
  }
}

output hostPoolName string = hostPool.name
output workspaceName string = workspace.name
output vmName string = vm.name
output vmId string = vm.id
