@description('Name of the target Azure Virtual Machine to monitor and manage.')
param vmName string

@description('Azure region for the Logic App workflow (defaults to resource group location).')
param location string = resourceGroup().location

@description('Secret ntfy topic name for receiving mobile push notifications.')
param ntfyTopic string

@description('ntfy server base URL.')
param ntfyServerUrl string = 'https://ntfy.sh'

@description('Name of the Logic App workflow to create.')
param logicAppName string = 'la-${vmName}-shutdown-action'

@secure()
@description('Optional Logic App callback URL to attach a 1-tap Start button on Stopped notifications.')
param startCallbackUrl string = ''

// Built-in Role Definition ID for "Virtual Machine Contributor"
var vmContributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '9980e02c-c2be-4d73-94e8-173b1dc7cf3c')

var stoppedActions = empty(startCallbackUrl) ? [] : [
  {
    action: 'http'
    label: 'Start'
    method: 'GET'
    url: '${startCallbackUrl}&decision=restart'
    clear: true
  }
]

resource existingVm 'Microsoft.Compute/virtualMachines@2024-07-01' existing = {
  name: vmName
}

resource shutdownLogicApp 'Microsoft.Logic/workflows@2019-05-01' = {
  name: logicAppName
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    state: 'Enabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {}
      triggers: {
        manual: {
          type: 'Request'
          kind: 'Http'
          inputs: {
            method: 'GET'
          }
        }
      }
      actions: {
        Check_Decision: {
          type: 'Switch'
          expression: '@coalesce(triggerOutputs()?[\'queries\']?[\'decision\'], \'continue\')'
          cases: {
            Approve_Stop: {
              case: 'approve'
              actions: {
                Response_Approved: {
                  type: 'Response'
                  kind: 'Http'
                  inputs: {
                    statusCode: 200
                    body: {
                      status: 'stopping'
                    }
                  }
                  runAfter: {}
                }
                Deallocate_VM: {
                  type: 'Http'
                  inputs: {
                    method: 'POST'
                    uri: '${environment().resourceManager}${existingVm.id}/deallocate?api-version=2024-07-01'
                    authentication: {
                      type: 'ManagedServiceIdentity'
                      audience: environment().resourceManager
                    }
                  }
                  runAfter: {
                    Response_Approved: [
                      'Succeeded'
                    ]
                  }
                }
                Notify_Shutdown_Complete: {
                  type: 'Http'
                  inputs: {
                    method: 'POST'
                    uri: ntfyServerUrl
                    headers: {
                      'Content-Type': 'application/json; charset=utf-8'
                    }
                    body: {
                      topic: ntfyTopic
                      sequence_id: '${vmName}-idle-alert'
                      title: '@{if(equals(triggerOutputs()?[\'queries\']?[\'reason\'], \'timeout\'), \'Auto-stopped · ${vmName}\', \'Stopped · ${vmName}\')}'
                      message: 'Billing paused'
                      priority: 3
                      tags: [
                        'white_check_mark'
                      ]
                      actions: stoppedActions
                    }
                  }
                  runAfter: {
                    Deallocate_VM: [
                      'Succeeded'
                    ]
                  }
                }
              }
            }
            Start_Or_Restart: {
              case: 'restart'
              actions: {
                Response_Restarting: {
                  type: 'Response'
                  kind: 'Http'
                  inputs: {
                    statusCode: 200
                    body: {
                      status: 'starting_or_restarting'
                    }
                  }
                  runAfter: {}
                }
                Get_VM_State: {
                  type: 'Http'
                  inputs: {
                    method: 'GET'
                    uri: '${environment().resourceManager}${existingVm.id}/instanceView?api-version=2024-07-01'
                    authentication: {
                      type: 'ManagedServiceIdentity'
                      audience: environment().resourceManager
                    }
                  }
                  runAfter: {
                    Response_Restarting: [
                      'Succeeded'
                    ]
                  }
                }
                Check_Running: {
                  type: 'If'
                  expression: {
                    and: [
                      {
                        contains: [
                          '@string(body(\'Get_VM_State\')?[\'statuses\'])'
                          'PowerState/running'
                        ]
                      }
                    ]
                  }
                  actions: {
                    Restart_VM: {
                      type: 'Http'
                      inputs: {
                        method: 'POST'
                        uri: '${environment().resourceManager}${existingVm.id}/restart?api-version=2024-07-01'
                        authentication: {
                          type: 'ManagedServiceIdentity'
                          audience: environment().resourceManager
                        }
                      }
                      runAfter: {}
                    }
                    Notify_Restarted: {
                      type: 'Http'
                      inputs: {
                        method: 'POST'
                        uri: ntfyServerUrl
                        headers: {
                          'Content-Type': 'application/json; charset=utf-8'
                        }
                        body: {
                          topic: ntfyTopic
                          sequence_id: '${vmName}-idle-alert'
                          title: 'Restarted · ${vmName}'
                          message: 'VM online'
                          priority: 3
                          tags: [
                            'arrows_counterclockwise'
                          ]
                        }
                      }
                      runAfter: {
                        Restart_VM: [
                          'Succeeded'
                        ]
                      }
                    }
                  }
                  else: {
                    actions: {
                      Start_VM: {
                        type: 'Http'
                        inputs: {
                          method: 'POST'
                          uri: '${environment().resourceManager}${existingVm.id}/start?api-version=2024-07-01'
                          authentication: {
                            type: 'ManagedServiceIdentity'
                            audience: environment().resourceManager
                          }
                        }
                        runAfter: {}
                      }
                      Notify_Started: {
                        type: 'Http'
                        inputs: {
                          method: 'POST'
                          uri: ntfyServerUrl
                          headers: {
                            'Content-Type': 'application/json; charset=utf-8'
                          }
                          body: {
                            topic: ntfyTopic
                            sequence_id: '${vmName}-idle-alert'
                            title: 'Started · ${vmName}'
                            message: 'VM online'
                            priority: 3
                            tags: [
                              'rocket'
                            ]
                          }
                        }
                        runAfter: {
                          Start_VM: [
                            'Succeeded'
                          ]
                        }
                      }
                    }
                  }
                  runAfter: {
                    Get_VM_State: [
                      'Succeeded'
                    ]
                  }
                }
              }
            }
          }
          default: {
            actions: {
              Response_Continued: {
                type: 'Response'
                kind: 'Http'
                inputs: {
                  statusCode: 200
                  body: {
                    status: 'continued'
                  }
                }
                runAfter: {}
              }
              Notify_Continued: {
                type: 'Http'
                inputs: {
                  method: 'POST'
                  uri: ntfyServerUrl
                  headers: {
                    'Content-Type': 'application/json; charset=utf-8'
                  }
                  body: {
                    topic: ntfyTopic
                    sequence_id: '${vmName}-idle-alert'
                    title: 'Kept on · ${vmName}'
                    message: 'Reset 1h'
                    priority: 2
                    tags: [
                      'arrow_forward'
                    ]
                  }
                }
                runAfter: {
                  Response_Continued: [
                    'Succeeded'
                  ]
                }
              }
            }
          }
          runAfter: {}
        }
      }
      outputs: {}
    }
  }
}

resource vmRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(existingVm.id, shutdownLogicApp.id, vmContributorRoleId)
  scope: existingVm
  properties: {
    roleDefinitionId: vmContributorRoleId
    principalId: shutdownLogicApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

output logicAppName string = shutdownLogicApp.name
output logicAppPrincipalId string = shutdownLogicApp.identity.principalId
output callbackUrl string = listCallbackUrl(resourceId('Microsoft.Logic/workflows/triggers', shutdownLogicApp.name, 'manual'), '2019-05-01').value
