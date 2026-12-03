<#
.SYNOPSIS
    Deploys an Entra-joined Windows 11 Enterprise multi-session AVD session host (infra/avd.bicep).
    Runs `what-if` only unless -Deploy is passed.
.EXAMPLE
    .\scripts\Deploy-Avd.ps1 -UserUpn harjinder@ampsecure.ai            # preview
    .\scripts\Deploy-Avd.ps1 -UserUpn harjinder@ampsecure.ai -Deploy    # create
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$UserUpn,

    [string]$ResourceGroup = "rg-ampsecure-avd-cac",
    [string]$Location = "canadacentral",
    [string]$VmName = "vm-avd-cac-01",
    [string]$VmSize = "Standard_D4ads_v7",
    [switch]$Deploy
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$sub = az account show --query "{id:id,tenant:tenantId}" -o json | ConvertFrom-Json
Write-Host "Subscription $($sub.id) / tenant $($sub.tenant)" -ForegroundColor Cyan

$userId = (az ad user show --id $UserUpn --query id -o tsv).Trim()
if (-not $userId) { throw "User $UserUpn not found in this tenant." }

# One-time provider registration
foreach ($p in "Microsoft.DesktopVirtualization", "Microsoft.Compute", "Microsoft.Network", "Microsoft.Logic") {
    az provider register --namespace $p --wait | Out-Null
}

az group create --name $ResourceGroup --location $Location -o none

# Throwaway local admin password (Entra sign-in is used; this is never needed again)
$chars = (48..57) + (65..90) + (97..122)
$pw = -join ((1..24 | ForEach-Object { [char]($chars | Get-Random) })) + "!aA1"

$common = @(
    "--resource-group", $ResourceGroup,
    "--template-file", (Join-Path $RepoRoot "infra/avd.bicep"),
    "--parameters", "location=$Location", "vmName=$VmName", "vmSize=$VmSize",
    "userObjectId=$userId", "adminPassword=$pw"
)

if (-not $Deploy) {
    Write-Host "==> what-if (nothing will be created)" -ForegroundColor Yellow
    az deployment group what-if @common
    Write-Host "Re-run with -Deploy to create." -ForegroundColor Yellow
    return
}

Write-Host "==> Deploying AVD..." -ForegroundColor Cyan
az deployment group create @common --query "properties.outputs" -o json
if ($LASTEXITCODE -ne 0) { throw "Deployment failed (exit $LASTEXITCODE)." }
Write-Host "Verify the session host is 'Available':" -ForegroundColor Green
Write-Host "  az rest --method get --url `"https://management.azure.com/subscriptions/$($sub.id)/resourceGroups/$ResourceGroup/providers/Microsoft.DesktopVirtualization/hostPools/hp-ampsecure-avd-cac/sessionHosts?api-version=2024-04-03`" --query `"value[].{n:name,s:properties.status}`" -o table"
