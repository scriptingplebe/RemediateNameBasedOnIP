param($Timer)

$Uri = "https://graph.microsoft.com/beta/deviceManagement/reports/exportJobs"

$Body = @{
    reportName = "DevicesWithInventory.Windows"
    format     = "csv"
    select     = @(
        "DeviceName"
        "DeviceId"
        "SerialNumber"
        "CategoryName"
        "WiFiIPv4Address"
        "OS"
    )
}

$Response = Invoke-MgGraphRequest `
    -Uri $Uri `
    -Method POST `
    -Body ($Body | ConvertTo-Json -Depth 5 -Compress) `
    -ContentType "application/json"

$Response

$JobUri = "$Uri/$($Response.id)"

do {
    Start-Sleep -Seconds 5

    $Job = Invoke-MgGraphRequest -Uri $JobUri -Method GET

    Write-Host "Export Status: $($Job.status)"

} until ($Job.status -eq "completed" -or $Job.status -eq "failed")

# Define Blob Storage configuration
$StorageAccount = $env:InventoryStorageAccountName
$ContainerName  = $env:InventoryContainerName
$QueueName      = "device-inventory-queue"

if ($Job.status -eq "completed") {
# Create authenticated storage context
$Context = New-AzStorageContext `
    -StorageAccountName $StorageAccount `
    -UseConnectedAccount

# Define local temporary paths
$TempDirectory = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
$ZipPath = Join-Path $TempDirectory "DeviceInventory.zip"
$ExtractPath = Join-Path $TempDirectory "Extracted"
$FilteredCsvPath = Join-Path $TempDirectory "WindowsDeviceIPs.csv"

New-Item -Path $ExtractPath -ItemType Directory -Force | Out-Null

# Download ZIP from Microsoft Graph
Invoke-WebRequest -Uri $Job.url -OutFile $ZipPath

# Extract ZIP
Expand-Archive -Path $ZipPath -DestinationPath $ExtractPath -Force

$CSV = Get-ChildItem -Path $ExtractPath -Filter "*.csv" |
    Select-Object -First 1

$Devices = Import-Csv $CSV.FullName

# Filter for Windows devices and desktop naming convention
$WindowsDevices = $Devices | Where-Object {
    ($_.OS -match "Windows") -and (
        ($_."Device name" -match '^OU[A-Z]{4}-') -or
        ($_.Category -eq "Desktop")
    )
}


# Export selected columns locally
$WindowsDevices |
    Select-Object `
        @{Name="DeviceName"; Expression={$_."Device name"}},
        @{Name="DeviceId"; Expression={$_."Device ID"}},
        @{Name="WiFiIPv4Address"; Expression={$_."WiFiIPv4Address"}},
        @{Name="SerialNumber"; Expression={$_."Serial number"}} |
    Export-Csv -Path $FilteredCsvPath -NoTypeInformation

# Upload filtered CSV to Blob Storage
Set-AzStorageBlobContent `
    -File $FilteredCsvPath `
    -Container $ContainerName `
    -Blob "WindowsDeviceIPs.csv" `
    -Context $Context `
    -Force

# Get Azure Storage Queue
$Queue = Get-AzStorageQueue `
    -Name $QueueName `
    -Context $Context `
    -ErrorAction Stop

# Prepare message
$QueueMessage = "WindowsDeviceIPs.csv"

# Base64 encode for Azure Functions Queue Trigger
$QueueMessageBytes = [System.Text.Encoding]::UTF8.GetBytes($QueueMessage)
$QueueMessageBase64 = [Convert]::ToBase64String($QueueMessageBytes)

# Submit message
$Queue.QueueClient.SendMessage($QueueMessageBase64)

Write-Host "Queue message successfully submitted."
}
elseif ($Job.status -eq "failed") {
    throw "Intune export failed."
}
