# Azure Virtual Desktop (AVD) on the Idle Guardian VM

Deploys one Entra-joined **Windows 11 Enterprise multi-session** personal session host in `canadacentral`, and puts Idle Guardian on it.

## Requirements

- Azure subscription in the **same Entra tenant** as the users (here: `ampsecure.ai`).
- Each user needs an eligible license (Microsoft 365 Business Premium, M365 E3/E5, or Windows 11 Enterprise E3/E5). Azure credits cover infrastructure only.
- Member users (not guests) for Entra-joined hosts.
- MPN / Visual Studio credits: internal use, demos, training and dev/test only. Check the current benefit terms for your program.
- An existing VM running Windows Pro (like the original `malotian-vm-win-11`) **cannot** be a session host. A new VM is deployed instead; Azure also cannot move a VM across tenants.

## Resources created (`rg-ampsecure-avd-cac`)

| Resource | Name |
|---|---|
| Virtual network / subnet / NSG (no public IP, no inbound rules) | `vnet-avd-cac` / `snet-avd-hosts` / `nsg-avd-hosts` |
| Host pool (Personal, automatic assignment, start VM on connect) | `hp-ampsecure-avd-cac` |
| Desktop application group | `dag-ampsecure-avd-cac` |
| Workspace | `ws-ampsecure-avd-cac` |
| Session host (`Standard_D4ads_v7`, Trusted Launch, system-assigned identity) | `vm-avd-cac-01` |

The VM gets the `AADLoginForWindows` extension (Entra join) and the `DSC` extension (installs RDAgent and boot loader and registers with the host pool using a short-lived token that is never printed). The user gets `Desktop Virtualization User` on the app group and `Virtual Machine User Login` on the VM.

## Deploy

```powershell
az login --tenant ampsecure.ai
.\scripts\Deploy-Avd.ps1 -UserUpn user@ampsecure.ai            # what-if preview only
.\scripts\Deploy-Avd.ps1 -UserUpn user@ampsecure.ai -Deploy    # create
```

Verify the host reports `Available`:

```bash
az rest --method get --url "https://management.azure.com/subscriptions/<sub-id>/resourceGroups/rg-ampsecure-avd-cac/providers/Microsoft.DesktopVirtualization/hostPools/hp-ampsecure-avd-cac/sessionHosts?api-version=2024-04-03" \
  --query "value[].{n:name,s:properties.status}" -o table
```

## Idle Guardian on the session host

Run `scripts\Deploy-AzureIdleGuardian.ps1 -VmName vm-avd-cac-01 -ResourceGroup rg-ampsecure-avd-cac` on the session host (for example through `az vm run-command` or after signing in). `infra/main.bicep` creates the Logic App and grants it VM Contributor on the new VM.

Notes:
- Idle detection uses `GetLastInputInfo`, which is per session. This setup assumes **one user per host** (Personal pool). For shared hosts it would need per-session idle logic.
- `startVMOnConnect` is on, so a deallocated host starts when the user connects. The Windows App therefore pairs well with the auto-shutdown: the `Start` button is rarely needed.
- `startVMOnConnect` needs the AVD service principal (`Azure Virtual Desktop`) to hold `Desktop Virtualization Power On Contributor` on the subscription or resource group. Assign it once if the VM does not start on connect.

## Connect

Install the **Windows App** (or use `windows.cloud.microsoft`), sign in with the Entra account, and open the workspace **Ampsecure Workspace**.

## Troubleshooting

- Host stays `Unavailable` or `NeedsAssistance`: check the DSC extension status on the VM and that outbound HTTPS (443) is open.
- Sign-in loops with MFA: exclude the "Azure Windows VM Sign-In" app from conflicting Conditional Access policies, or require MFA only on "Azure Virtual Desktop".

## Notifications for manual stop/start (alerts)

Idle Guardian only notifies when *it* stops a VM. `infra/alerts.bicep` adds an Azure Monitor activity-log alert for **any** deallocate, power-off or start in the resource group and pushes it to the same ntfy topic:

| Event | Notification | Buttons |
|---|---|---|
| Deallocated | `Stopped · <vm>` / Billing paused | Start |
| Powered off (still billing) | `Powered off · <vm>` (priority 4) | Deallocate |
| Started | `Started · <vm>` / VM online | Keep, Stop, Restart |

Changes made by the Idle Guardian Logic App itself are skipped to avoid duplicates. Azure delivers activity-log alerts with a delay of about 1 to 5 minutes.

Deploy once per subscription and resource group (log in to that tenant first):

```powershell
.\scripts\Deploy-PowerAlerts.ps1 -ResourceGroup rg-ampsecure-avd-cac -NtfyTopic <topic> `
    -ShutdownLogicApps @{ 'vm-avd-cac-01' = 'la-vm-avd-cac-01-shutdown-action' }
```

For another VM whose Logic App is in a different resource group, pass its callback URL with `-ExtraCallbackUrls @{ '<vm>' = '<url>' }`.

## Config copies

Real configs contain secret callback URLs and are gitignored (`config/config.*.json`). Sanitized templates for both VMs are in `config/examples/`.
