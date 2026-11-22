# Azure VM Idle Guardian (`azure-vm-idle-guardian`)

A lightweight, zero-cost-overhead idle detection, **15-minute mobile check-in**, and **1-hour automatic shutdown** system for Azure Windows Virtual Machines.

While your VM is idle across **mouse movement, keyboard input, CPU usage, and network throughput**, it sends a compact push notification every **15 minutes** (at **15m**, **30m**, and **45m**, updating in place via `sequence_id`) via [ntfy.sh](https://ntfy.sh) with three short buttons: **`Keep`**, **`Stop`**, and **`Restart`**.

- **`Keep`:** Cancels auto-shutdown and resets the 1-hour idle countdown.
- **`Stop`:** Immediately deallocates the VM via the Azure Logic App (stops compute billing) and posts a **`Stopped`** banner with a 1-tap **`Start`** button.
- **`Restart`:** Restarts the VM if running, or starts it if already stopped/deallocated.
- **No action after 1 hour (60m):** Automatically deallocates the VM via the Azure Logic App.

---

## Architecture

```mermaid
flowchart LR
    subgraph VM["Azure Windows VM"]
        Input["Update-UserInput.ps1<br/>(Win32 GetLastInputInfo · 1m)"]
        Monitor["Monitor-VmIdle.ps1<br/>(CPU + Net + State · 5m)"]
        Input -->|last_input.json| Monitor
    end

    subgraph Mobile["Mobile Phone (ntfy App)"]
        Push["Push Banner (15m / 30m / 45m):<br/>[Keep]  [Stop]  [Restart]"]
        Confirm["Follow-up Push:<br/>'VM deallocated' / 'VM continuing'"]
    end

    subgraph Azure["Azure Resource Group"]
        LogicApp["Logic App Workflow<br/>(System-Assigned Managed Identity)"]
        ARM["Azure Resource Manager<br/>(POST .../deallocate)"]
        LogicApp -->|RBAC: VM Contributor| ARM
    end

    Monitor -->|1. Alert every 15m| Push
    Push -->|2. Silent HTTP GET| LogicApp
    LogicApp -->|3. Status Push / Continue signal| Confirm
    Monitor -->|4. Poll ntfy for Continue| Confirm
    Monitor -->|5. No action at 60m: auto-deallocate| LogicApp
```

---

## Key Features

- **True Desktop Idle Detection:** Uses native Win32 `user32.dll!GetLastInputInfo()` inside the active desktop session so reading or moving the mouse keeps the VM awake even when CPU is near 0%.
- **Multi-Signal Idle Evaluation:** Requires all three conditions to hold over the rolling window:
  1. **No mouse movement or keystrokes**
  2. **Low CPU usage** (`<= 5.0%` rolling 15-minute average)
  3. **Low Network activity** (`<= 100 KB/s` rolling 15-minute average)
- **15-Minute Escalating Reminders & 1-Hour Auto-Shutdown (In-Place Updates):**
  - **15m idle:** Priority 3 (`⏳ 45m left · <vm>`) — `Idle 15m · stops 6:15 PM · 1/3`
  - **30m idle:** Priority 4 (`⏰ 30m left · <vm>`) — updates in place via `sequence_id`
  - **45m idle:** Priority 5 (`🚨 15m left! · <vm>`) — final warning
  - **60m idle (no action):** Automatically deallocates the VM and stops billing
- **Zero-Browser Background Actions:** Uses `ntfy` HTTP actions (`"action": "http"`, `"clear": true`) for **`Keep`**, **`Stop`**, and **`Restart`** (auto-detects whether to start or restart), plus a 1-tap **`Start`** button on the **`Stopped`** notification.
- **Instant Countdown Reset:** Tapping **`Keep`** — or returning to the VM (mouse/keyboard input or CPU/network activity) — immediately cancels auto-shutdown and resets the 1-hour timer.
- **Compact Status Confirmations:**
  - **Stopped / Auto-stopped:** `Stopped · <vm>` / `Auto-stopped · <vm>` — `Billing paused` (`[Start]`)
  - **Kept on:** `Kept on · <vm>` — `Reset 1h`
  - **Started / Restarted:** `Started · <vm>` / `Restarted · <vm>` — `VM online`
- **Passwordless Security:** The Logic App authenticates to Azure Resource Manager using a **System-Assigned Managed Identity** scoped strictly to `Virtual Machine Contributor` on the target VM.

---

## Repository Structure

```text
azure-vm-idle-guardian/
├── config/
│   └── config.example.json             # Sample configuration template
├── infra/
│   └── main.bicep                      # Bicep template (Logic App + Managed Identity + RBAC)
├── scripts/
│   ├── Deploy-AzureIdleGuardian.ps1    # 1-command end-to-end installer
│   └── Uninstall-AzureIdleGuardian.ps1 # Clean uninstaller (local tasks + Azure Logic App)
├── src/
│   ├── Monitor-VmIdle.ps1              # 5-minute idle evaluator, 15m alerter & 60m auto-shutdown
│   ├── Update-UserInput.ps1            # 1-minute Win32 GetLastInputInfo session tracker
│   └── RunHidden.vbs                   # Windowless launcher (prevents console flicker)
├── .gitignore
├── LICENSE
└── README.md
```

---

## Quickstart

### Prerequisites
- **Azure CLI (`az`)** installed and signed in (`az login`).
- **ntfy mobile app** installed on [Android](https://play.google.com/store/apps/details?id=io.heckel.ntfy) or [iOS](https://apps.apple.com/us/app/ntfy/id1625396347).

### 1. Deploy Infrastructure & Local Tasks

Run the installer from PowerShell on your Azure Windows VM:

```powershell
.\scripts\Deploy-AzureIdleGuardian.ps1 `
    -VmName "my-azure-vm" `
    -ResourceGroup "my-resource-group" `
    -NtfyTopic "my-vm-idle-secret-topic"
```

### 2. Subscribe on Your Phone

Open the **ntfy** app on your phone, tap **`+`**, and subscribe to the topic printed by the deployment script (e.g. `my-vm-idle-secret-topic`).

### 3. Send a Test Push Notification

Verify end-to-end delivery at any time:

```powershell
& "C:\ProgramData\AzureIdleMonitor\Monitor-VmIdle.ps1" -SendTestNotification
```

---

## Configuration Options (`C:\ProgramData\AzureIdleMonitor\config.json`)

| Property | Default | Description |
| :--- | :--- | :--- |
| `vmName` | *(Required)* | Name of the Azure Virtual Machine. |
| `resourceGroup` | *(Required)* | Azure Resource Group containing the VM. |
| `notificationIntervalMinutes` | `15` | Minutes between idle push notifications (and rolling CPU/network window). |
| `autoShutdownTimeoutMinutes` | `60` | Minutes of continuous inactivity without user action before automatic deallocation. |
| `maxAvgCpuPercent` | `5.0` | Maximum rolling average CPU percentage considered idle. |
| `maxAvgNetKbps` | `100.0` | Maximum rolling average network throughput (KB/s) considered idle. |
| `ntfyServerUrl` | `https://ntfy.sh` | ntfy server endpoint (supports self-hosted instances). |
| `ntfyTopic` | *(Required)* | Secret topic name subscribed to in the ntfy mobile app. |

---

## Uninstall

To remove the Windows Scheduled Tasks, local state directory, and Azure Logic App:

```powershell
.\scripts\Uninstall-AzureIdleGuardian.ps1 `
    -VmName "my-azure-vm" `
    -ResourceGroup "my-resource-group" `
    -RemoveAzureResources
```

---

## License

Released under the [MIT License](LICENSE).
