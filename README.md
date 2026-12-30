# RemediateNameBasedOnIP

Azure Functions and Microsoft Graph automation that identifies a Windows device's site from its IP address, updates its Entra ID location-group membership when required, and renames the Intune managed device according to a naming convention configured by the organization deploying the solution.

The workflow also sends a processing summary to an Azure Logic App. The Logic App is intended to email the results, including devices successfully renamed and devices that failed or were skipped.

## Architecture

```text
Azure Functions timer trigger
        |
        v
GetDeviceReport.ps1
        |
        | Microsoft Graph: Intune DevicesWithInventory.Windows export
        v
Filter Windows desktop inventory
        |
        v
Upload WindowsDeviceIPs.csv to Azure Blob Storage
        |
        v
Send blob name to Azure Storage Queue
        |
        v
Azure Functions queue trigger
        |
        v
RenameDeviceBasedOnIP.ps1
        |
        +--> Read inventory CSV from Blob Storage
        +--> Get wired IP from Intune; fall back to Wi-Fi IP
        +--> Extract third IPv4 octet
        +--> Resolve Entra device and current location group
        +--> Find target location group by SiteSubnetOctet
        +--> Update Entra group membership if needed
        +--> Rename Intune managed device
        |
        v
POST JSON execution report to Azure Logic App
        |
        v
Logic App sends email report
```

## Repository contents

| File | Purpose |
|---|---|
| `GetDeviceReport.ps1` | Timer-triggered inventory collection. Starts an Intune export, waits for completion, filters the CSV, uploads the result to Blob Storage, and queues the blob name. |
| `RenameDeviceBasedOnIP.ps1` | Queue-triggered remediation. Reads the inventory CSV, determines the target site, updates group membership, renames the Intune device, and posts a JSON report to the Logic App. |

## How the remediation works

### 1. Inventory collection — `GetDeviceReport.ps1`

The timer-triggered function starts a Microsoft Graph beta export job using the `DevicesWithInventory.Windows` report. It requests these fields:

- Device name
- Device ID
- Serial number
- Category name
- Wi-Fi IPv4 address
- Operating system

The function polls the export job until it completes or fails. When completed, it downloads and extracts the CSV, then filters for Windows devices that either match the device-name pattern currently defined in the script or have the `Desktop` device category.

The filtered inventory is reduced to the following columns and uploaded as `WindowsDeviceIPs.csv`. Review the desktop-identification filter in the script and replace its example device-name pattern with a pattern or category rule appropriate for your environment:

- `DeviceName`
- `DeviceId`
- `WiFiIPv4Address`
- `SerialNumber`

The function then sends the blob name to the configured Azure Storage Queue (the current script uses `device-inventory-queue`). The queue-triggered function uses that message to locate the CSV in Blob Storage.

### 2. Site identification and remediation — `RenameDeviceBasedOnIP.ps1`

For each inventory record, the queue-triggered function:

1. Downloads and imports the inventory CSV from Blob Storage.
2. Queries Intune managed-device information through Microsoft Graph for the wired IPv4 address.
3. Prefers the first available wired IPv4 address. If no wired address is available, it uses the Wi-Fi IPv4 address from the inventory CSV.
4. Extracts the third octet of the selected IPv4 address as the site subnet identifier.
5. Resolves the corresponding Entra ID device and retrieves its group memberships.
6. Identifies the current location group and looks up the target location group using the group's `SiteSubnetOctet` directory extension attribute.
7. Adds the device to the target group and removes it from the current group when the groups differ.
8. Renames the Intune managed device using the naming format configured in the script.

**Device naming convention — configure your own**

The repository contains an example naming implementation. It should not be treated as a required organizational standard. Before deploying, decide on a device naming convention that fits your environment and update the name-generation logic in `RenameDeviceBasedOnIP.ps1` accordingly.

For example, an organization might choose a format based on a site identifier and serial number, a department and asset identifier, or another locally managed scheme. These are examples only; define the format, separators, length limits, allowed characters, and uniqueness requirements for your own environment.

Also review any logic that identifies desktop devices from their existing names in `GetDeviceReport.ps1`. Replace the example pattern with your own pattern or rely on an appropriate Intune device category/model rule. Do not assume any sample prefix, identifier length, or naming format applies to your environment.

### 3. Processing results

Each recorded device result includes:

| Field | Description |
|---|---|
| `oldName` | Device name before remediation. |
| `newName` | Calculated name; blank when no rename was performed. |
| `ipAddress` | IP address used for site identification. |
| `targetGroup` | Target Entra ID location group. |
| `status` | `Success`, `Failed`, or `Skipped`. |
| `error` | Error or reason for skipping; blank for successful processing. |

The function aggregates the results into success, failure, and skipped totals and posts the report to the Logic App.

## Azure Logic App — email reporting

The Logic App is the reporting component of the workflow. The queue-triggered Azure Function sends it an HTTP POST request after processing the inventory. The Logic App should use an HTTP request trigger to receive the JSON payload, parse the request body, and send an email using the organization's approved mail connector.

### Expected request payload

The function constructs a report with this structure:

```json
{
  "functionName": "RemoveMoveRename",
  "timestamp": "2026-12-30T14:00:00.0000000Z",
  "totalProcessed": 100,
  "successful": 85,
  "failed": 5,
  "skipped": 10,
  "devices": [
    {
      "oldName": "<current-device-name>",
      "newName": "<organization-defined-device-name>",
      "ipAddress": "10.20.30.40",
      "targetGroup": "<organization-defined-location-group>",
      "status": "Success",
      "error": ""
    }
  ]
}
```

The values above are illustrative. The actual request contains the run timestamp, counts, and device results generated during execution.

### Suggested Logic App workflow

1. **When an HTTP request is received** — expose the request endpoint used by the Function App.
2. **Parse JSON** — use the request body and a schema matching the payload above. The `devices` property is an array of per-device results.
3. **Create the email content** — include the function name, timestamp, total processed, successful, failed, and skipped counts.
4. **Build a device-results table** — include at least the old name, new name, IP address, target group, status, and error. This allows administrators to identify which devices were renamed and which require attention.
5. **Send an email** — send the summary and device details to the configured operations or endpoint-management recipients.

A useful email layout is:

- **Subject:** Device Name Remediation Report — `<timestamp>`
- **Summary:** Total processed, successful, failed, and skipped counts.
- **Successful devices:** Devices with `status` equal to `Success`, showing old name, new name, IP, and target group.
- **Failed devices:** Devices with `status` equal to `Failed`, including the error message.
- **Skipped devices:** Devices with `status` equal to `Skipped`, including the reason.

The Logic App should not treat every processed device as a successful rename. Use the per-device `status` field to distinguish successful changes from failures and skips. The payload is a processing report; it does not itself prove that the endpoint has completed a subsequent Windows rename/restart cycle.

### Configure the Function App to call the Logic App

Set the Function App setting used by the deployment to the Logic App HTTP trigger URL. In the current script, the request URL is represented by a placeholder near the end of `RenameDeviceBasedOnIP.ps1`:

```powershell
$uri = # Your url for sending device report
```

Replace this with the configured endpoint or, preferably, retrieve it from an application setting (for example, `LogicAppUrl`) rather than hard-coding the endpoint in source control. The function sends the JSON body using `Invoke-RestMethod` with `Content-Type: application/json`.

Keep the Logic App trigger URL private because it can contain a trigger signature. Do not commit the real URL, credentials, or other secrets to the repository.

> **Implementation note:** The repository contains the Function-side HTTP POST and report payload. The Logic App workflow definition, email connector configuration, recipients, and final email template are not included in the uploaded repository files. Those items must be configured in the Logic App itself.

## Configuration and prerequisites

### Azure resources

The workflow requires:

- An Azure Function App with a timer-triggered function for `GetDeviceReport.ps1`.
- A queue-triggered function for `RenameDeviceBasedOnIP.ps1`.
- An Azure Storage account with a Blob container for the inventory CSV and a queue named `device-inventory-queue`.
- An Azure Logic App with an HTTP request trigger and an email action.
- A managed identity on the Function App, with access to Microsoft Graph and the required Storage resources.

The scripts expect these application settings:

| Setting | Used by | Purpose |
|---|---|---|
| `InventoryStorageAccountName` | Both functions | Storage account containing the inventory blob and queue. |
| `InventoryContainerName` | Both functions | Blob container containing `WindowsDeviceIPs.csv`. |
| `LogicAppUrl` | Reporting configuration | Intended setting for the Logic App request URL. The current script still contains a URL placeholder and must be updated to read this setting if that approach is used. |

The queue name is currently hard-coded as `device-inventory-queue` in `GetDeviceReport.ps1`.

### PowerShell modules

The scripts use Microsoft Graph PowerShell commands and Az PowerShell Storage commands. Ensure the Function App environment has the required modules available, including the relevant Microsoft Graph authentication, device-management, device, and group modules, and `Az.Accounts` / `Az.Storage`.

The Function App must establish its managed-identity connections before executing the scripts. The exact module packaging and startup configuration should match the deployed Function App runtime.

### Microsoft Graph permissions

The Function App's managed identity needs application permissions sufficient to perform the operations in the scripts. At a minimum, review and grant the permissions required for:

- Reading Intune managed-device inventory and managed-device hardware information.
- Reading Entra ID device objects and device group memberships.
- Reading groups and the `SiteSubnetOctet` extension attribute.
- Adding and removing Entra ID group members.
- Updating the Intune managed-device name.
- Starting and retrieving the Intune device inventory export job.

Validate the exact Microsoft Graph application roles against the deployed cmdlets and API endpoints, and grant admin consent. Use least privilege; do not assume that a delegated permission is sufficient for a managed-identity workload.

### Entra ID location-group schema

The script uses a directory extension attribute to associate each location group with a subnet identifier. Configure your own extension attribute and update the extension identifier and property references in `RenameDeviceBasedOnIP.ps1` to match it. Populate the attribute on each target location group with the value that corresponds to the third octet extracted from the device's selected IPv4 address.

The current location-group lookup also relies on a group display-name filter. Replace the example filter in the script with a pattern that identifies only the location groups managed by your deployment. Do not reuse another organization's group names or naming conventions.

## Organization-specific values to define before deployment

This repository is a reusable starting point, not a prescriptive naming or directory design. Each organization must define and configure its own values. At minimum, review:

- **Device naming convention:** Choose the components and format used for renamed devices, then modify the name-generation logic in `RenameDeviceBasedOnIP.ps1`.
- **Location-group naming convention:** Create or identify the Entra ID groups used for site membership and update the script's group-name filters.
- **Subnet mapping attribute:** Create or select a directory extension attribute, update the script's extension identifier/property reference, and populate each site's value.
- **Desktop identification:** Update the device-name pattern in `GetDeviceReport.ps1`, or adjust the filtering logic to use the device category or another reliable attribute.
- **Network mapping:** Confirm that the selected IP address and subnet component uniquely map to a location in your network.

Create and maintain your own device naming format, location-group names, extension attribute, and other tenant-specific values. Do not rely on naming examples from this repository as defaults.

## Deployment checklist

- [ ] Deploy both scripts as the appropriate Azure Functions triggers.
- [ ] Configure the timer schedule in the timer function's `function.json`.
- [ ] Configure the queue trigger to use `device-inventory-queue`.
- [ ] Configure the Storage account, blob container, and queue.
- [ ] Enable the Function App managed identity.
- [ ] Grant the managed identity the required Microsoft Graph application permissions and Azure Storage data-plane permissions.
- [ ] Confirm the Graph and Az modules are available in the Function App.
- [ ] Create or select an Entra ID directory extension attribute for your site/subnet mapping, then update the script to use its identifier and property name.
- [ ] Populate the extension attribute on each target location group with the correct subnet identifier.
- [ ] Define your own location-group naming convention and update the group display-name filter in the script.
- [ ] Define your own device naming convention and update the name-generation logic in the script.
- [ ] Replace the sample desktop device-name filter with a pattern or category rule appropriate for your environment.
- [ ] Configure the Logic App HTTP trigger and email action.
- [ ] Configure the Function App to read the Logic App URL from a protected application setting.
- [ ] Test with a small set of devices and verify group membership, Intune names, and the email report before enabling the production schedule.

## Operational considerations

- **IP-based site mapping:** The workflow assumes the third IPv4 octet uniquely identifies a site within the relevant network design. Confirm this mapping is valid across all sites and network ranges.
- **Wired versus Wi-Fi:** Wired IPv4 is preferred. Wi-Fi IPv4 is used only when no wired IPv4 address is available from Intune.
- **Inventory freshness:** The remediation uses the exported inventory data for the device ID, serial number, and Wi-Fi address, while it separately queries Intune for the wired address. The accuracy of the mapping depends on the freshness and completeness of this data.
- **Group safety:** The script expects one current location group and one target group. Ambiguous or missing group matches should be treated as exceptions and investigated rather than guessed.
- **Naming constraints:** Define your own device naming standard and confirm generated names comply with Windows device-name length and character restrictions. Check that the convention produces unique, predictable names.
- **Monitoring:** Monitor timer execution, export-job failures, queue processing, Blob Storage access, Graph errors, and Logic App/email delivery.
- **Testing:** Validate the add-to-target/remove-from-current sequence and the reporting path in a non-production scope before broad deployment.

## Current repository implementation notes

The following items should be reviewed before treating the repository copy as production-ready:

1. `RenameDeviceBasedOnIP.ps1` contains a placeholder current-group filter (`'Your Group Name'`). Replace it with a group display-name pattern you define for your environment. The sample filter is not a ready-to-use tenant configuration.
2. The Logic App URL assignment is currently a placeholder. Configure it from a protected Function App setting and ensure the Logic App HTTP trigger is deployed.
3. The branch's uploaded files do not include the Azure Functions host files (`host.json`, `function.json`), dependency configuration, startup/profile script, or Logic App definition. Those deployment artifacts are therefore not documented as verified repository contents here.
4. When the Entra device lookup returns a count other than one, the current script writes a warning and continues without adding a `Skipped` result to `$Results`. Consequently, the summary's per-device results and status counts may not account for every inventory row in that particular case.
5. The script derives the site identifier by splitting the IP address and reading the third octet. Validate that the selected address is a valid IPv4 address and that the subnet-to-site mapping is unambiguous in the environment.

## Disclaimer

This project changes Entra ID group membership and Intune managed-device names. Test changes carefully, use a managed identity with appropriately scoped permissions, and retain execution logs and reports for operational auditing.
