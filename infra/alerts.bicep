// Notifies ntfy when ANY VM in the resource group is deallocated, powered off, or started
// from outside Idle Guardian (portal, CLI, another person, in-guest shutdown via the platform).
// Changes made by the Idle Guardian Logic App(s) are skipped: they already send their own notice.

@description('Secret ntfy topic name (same topic Idle Guardian uses).')
param ntfyTopic string

@description('ntfy server base URL.')
param ntfyServerUrl string = 'https://ntfy.sh'

@description('Location for the notifier Logic App.')
param location string = resourceGroup().location

@description('Caller IDs (principal object IDs and/or client IDs) of the Idle Guardian Logic Apps to ignore.')
param ignoreCallerIds array = []

@secure()
@description('Map of VM name -> that VM\'s Idle Guardian Logic App callback URL (powers the Start/Stop/Keep/Restart buttons).')
param vmCallbackUrls object = {}

param notifierName string = 'la-vm-power-notify'
param actionGroupName string = 'ag-vm-power-ntfy'
param alertName string = 'alr-vm-power-changes'

var ignoreList = toLower(join(ignoreCallerIds, ','))

resource notifier 'Microsoft.Logic/workflows@2019-05-01' = {
  name: notifierName
  location: location
  properties: {
    state: 'Enabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {
        vmUrls: {
          type: 'SecureObject'
          defaultValue: {}
        }
      }
      triggers: {
        manual: {
          type: 'Request'
          kind: 'Http'
          inputs: {
            method: 'POST'
          }
        }
      }
      actions: {
        Details: {
          type: 'Compose'
          inputs: {
            vm: '@last(split(coalesce(triggerBody()?[\'data\']?[\'alertContext\']?[\'authorization\']?[\'scope\'], triggerBody()?[\'data\']?[\'essentials\']?[\'alertTargetIDs\']?[0], \'unknown\'), \'/\'))'
            op: '@toLower(string(coalesce(triggerBody()?[\'data\']?[\'alertContext\']?[\'operationName\'], \'\')))'
            url: '@coalesce(parameters(\'vmUrls\')?[last(split(coalesce(triggerBody()?[\'data\']?[\'alertContext\']?[\'authorization\']?[\'scope\'], triggerBody()?[\'data\']?[\'essentials\']?[\'alertTargetIDs\']?[0], \'unknown\'), \'/\'))], \'\')'
            caller: '@toLower(string(coalesce(triggerBody()?[\'data\']?[\'alertContext\']?[\'caller\'], \'\')))'
          }
          runAfter: {}
        }
        Skip_Own_Actions: {
          type: 'If'
          expression: '@not(and(not(empty(outputs(\'Details\')?[\'caller\'])), contains(\'${ignoreList}\', outputs(\'Details\')?[\'caller\'])))'
          actions: {
            Btn_Stopped: {
              type: 'Compose'
              inputs: [
                {
                  action: 'http'
                  label: 'Start'
                  method: 'GET'
                  url: '@{outputs(\'Details\')?[\'url\']}&decision=restart'
                  clear: true
                }
              ]
              runAfter: {}
            }
            Btn_PoweredOff: {
              type: 'Compose'
              inputs: [
                {
                  action: 'http'
                  label: 'Deallocate'
                  method: 'GET'
                  url: '@{outputs(\'Details\')?[\'url\']}&decision=approve'
                  clear: true
                }
              ]
              runAfter: {}
            }
            Btn_Started: {
              type: 'Compose'
              inputs: [
                {
                  action: 'http'
                  label: 'Keep'
                  method: 'GET'
                  url: '@{outputs(\'Details\')?[\'url\']}&decision=continue'
                  clear: true
                }
                {
                  action: 'http'
                  label: 'Stop'
                  method: 'GET'
                  url: '@{outputs(\'Details\')?[\'url\']}&decision=approve'
                  clear: true
                }
                {
                  action: 'http'
                  label: 'Restart'
                  method: 'GET'
                  url: '@{outputs(\'Details\')?[\'url\']}&decision=restart'
                  clear: true
                }
              ]
              runAfter: {}
            }
            Notify: {
              type: 'Http'
              inputs: {
                method: 'POST'
                uri: ntfyServerUrl
                headers: {
                  'Content-Type': 'application/json; charset=utf-8'
                }
                body: {
                  topic: ntfyTopic
                  sequence_id: '@{outputs(\'Details\')?[\'vm\']}-idle-alert'
                  title: '@{if(contains(outputs(\'Details\')?[\'op\'], \'deallocate\'), \'Stopped\', if(contains(outputs(\'Details\')?[\'op\'], \'poweroff\'), \'Powered off\', \'Started\'))} · @{outputs(\'Details\')?[\'vm\']}'
                  message: '@{if(contains(outputs(\'Details\')?[\'op\'], \'deallocate\'), \'Billing paused\', if(contains(outputs(\'Details\')?[\'op\'], \'poweroff\'), \'Still billing: deallocate it\', \'VM online\'))}'
                  priority: '@if(contains(outputs(\'Details\')?[\'op\'], \'poweroff\'), 4, 3)'
                  tags: [
                    '@{if(contains(outputs(\'Details\')?[\'op\'], \'poweroff\'), \'warning\', if(contains(outputs(\'Details\')?[\'op\'], \'deallocate\'), \'white_check_mark\', \'rocket\'))}'
                  ]
                  actions: '@if(empty(outputs(\'Details\')?[\'url\']), json(\'[]\'), if(contains(outputs(\'Details\')?[\'op\'], \'deallocate\'), outputs(\'Btn_Stopped\'), if(contains(outputs(\'Details\')?[\'op\'], \'poweroff\'), outputs(\'Btn_PoweredOff\'), outputs(\'Btn_Started\'))))'
                }
              }
              runAfter: {
                Btn_Stopped: [
                  'Succeeded'
                ]
                Btn_PoweredOff: [
                  'Succeeded'
                ]
                Btn_Started: [
                  'Succeeded'
                ]
              }
            }
          }
          runAfter: {
            Details: [
              'Succeeded'
            ]
          }
        }
      }
      outputs: {}
    }
    parameters: {
      vmUrls: {
        value: vmCallbackUrls
      }
    }
  }
}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: actionGroupName
  location: 'Global'
  properties: {
    groupShortName: 'vmpower'
    enabled: true
    logicAppReceivers: [
      {
        name: 'ntfyNotifier'
        resourceId: notifier.id
        callbackUrl: listCallbackUrl(resourceId('Microsoft.Logic/workflows/triggers', notifier.name, 'manual'), '2019-05-01').value
        useCommonAlertSchema: true
      }
    ]
  }
}

resource alert 'Microsoft.Insights/activityLogAlerts@2020-10-01' = {
  name: alertName
  location: 'Global'
  properties: {
    enabled: true
    description: 'VM deallocated / powered off / started: pushes to ntfy.'
    scopes: [
      resourceGroup().id
    ]
    condition: {
      allOf: [
        {
          field: 'category'
          equals: 'Administrative'
        }
        {
          field: 'status'
          equals: 'Succeeded'
        }
        {
          anyOf: [
            {
              field: 'operationName'
              equals: 'Microsoft.Compute/virtualMachines/deallocate/action'
            }
            {
              field: 'operationName'
              equals: 'Microsoft.Compute/virtualMachines/powerOff/action'
            }
            {
              field: 'operationName'
              equals: 'Microsoft.Compute/virtualMachines/start/action'
            }
          ]
        }
      ]
    }
    actions: {
      actionGroups: [
        {
          actionGroupId: actionGroup.id
        }
      ]
    }
  }
}

output notifierName string = notifier.name
output actionGroupId string = actionGroup.id
