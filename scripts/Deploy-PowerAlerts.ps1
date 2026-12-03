<#
.SYNOPSIS
    Deploys the "VM stopped/started" ntfy alert (infra/alerts.bicep) into one resource group of the
    CURRENT az subscription. Run once per subscription/resource group (log in to that tenant first).
.EXAMPLE
    .\scripts\Deploy-PowerAlerts.ps1 -ResourceGroup rg-ampsecure-avd-cac -NtfyTopic my-topic `
        -ShutdownLogicApps @{ 'vm-avd-cac-01' = 'la-vm-avd-cac-01-shutdown-action' }
#>
param(
    [Parameter(Mandatory = $true)] [string]$ResourceGroup,
    [Parameter(Mandatory = $true)] [string]$NtfyTopic,
    # VM name -> its Idle Guardian Logic App name (in this resource group). Used to fetch button URLs and to skip its own actions.
    [hashtable]$ShutdownLogicApps = @{},
    # VM name -> callback URL, for Logic Apps you cannot look up here.
    [hashtable]$ExtraCallbackUrls = @{},
    [string]$NtfyServerUrl = "https://ntfy.sh"
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot

az provider register --namespace Microsoft.Insights --wait | Out-Null

# Idle Guardian Logic Apps: their own stop/start actions already notify, so the alert must skip them.
$ignore = @()
$urls = @{}
foreach ($vm in $ShutdownLogicApps.Keys) {
    $name = $ShutdownLogicApps[$vm]
    $subId = (az account show --query id -o tsv).Trim()
    $urls[$vm] = (az rest --method post --url "https://management.azure.com/subscriptions/$subId/resourceGroups/$ResourceGroup/providers/Microsoft.Logic/workflows/$name/triggers/manual/listCallbackUrl?api-version=2019-05-01" --query value -o tsv).Trim()
    $pid_ = (az resource show -g $ResourceGroup -n $name --resource-type Microsoft.Logic/workflows --query identity.principalId -o tsv).Trim()
    if ($pid_) {
        $ignore += $pid_
        $appId = az ad sp show --id $pid_ --query appId -o tsv 2>$null
        if ($appId) { $ignore += $appId.Trim() }
    }
}
foreach ($k in $ExtraCallbackUrls.Keys) { $urls[$k] = $ExtraCallbackUrls[$k] }
Write-Host "Ignoring $($ignore.Count) caller id(s) from Idle Guardian Logic Apps" -ForegroundColor Cyan

$params = @{ ntfyTopic = @{ value = $NtfyTopic }; ntfyServerUrl = @{ value = $NtfyServerUrl }; ignoreCallerIds = @{ value = $ignore }; vmCallbackUrls = @{ value = $urls } }
$paramFile = New-TemporaryFile
try {
    @{ '$schema' = "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#"; contentVersion = "1.0.0.0"; parameters = $params } |
        ConvertTo-Json -Depth 6 | Set-Content $paramFile
    az deployment group create -g $ResourceGroup -n power-alerts --template-file (Join-Path $RepoRoot "infra/alerts.bicep") --parameters "@$paramFile" --query "properties.provisioningState" -o tsv
    if ($LASTEXITCODE -ne 0) { throw "Deployment failed" }
} finally { Remove-Item $paramFile -Force -ErrorAction SilentlyContinue }
Write-Host "Done. Manual stop/start of any VM in $ResourceGroup now pushes to ntfy topic." -ForegroundColor Green
