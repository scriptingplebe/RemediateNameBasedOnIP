param($QueueItem, $TriggerMetadata)

# Storage configuration
$StorageAccount = $env:InventoryStorageAccountName
$ContainerName  = $env:InventoryContainerName

# Queue message contains blob filename
$BlobName = $QueueItem

# Create storage context
$StorageContext = New-AzStorageContext `
    -StorageAccountName $StorageAccount `
    -UseConnectedAccount

# Temporary download location
$TempPath = Join-Path $env:TEMP $BlobName

# Download CSV from Blob Storage
Get-AzStorageBlobContent `
    -Container $ContainerName `
    -Blob $BlobName `
    -Destination $TempPath `
    -Context $StorageContext `
    -Force

# Import CSV
$Devices = Import-Csv -Path $TempPath

$SchemaID = "# Your Schema extension"

$Results = [System.Collections.Generic.List[object]]::new()

foreach ($Device in $Devices) {

    $DeviceName = $Device.DeviceName
    $DeviceIP = ""
    $TargetGroup = $null
    $NewComputerName = ""
    $SerialNumber = $Device.SerialNumber

    try {
        $DeviceId = $Device.DeviceId

        # Retrieve wired IPv4 address from Intune
        $ManagedDeviceUri = "https://graph.microsoft.com/beta/deviceManagement/managedDevices/$DeviceId" +
        '?$select=id,deviceName,azureADDeviceId,hardwareInformation'

        $ManagedDevice = Invoke-MgGraphRequest `
            -Uri $ManagedDeviceUri `
            -Method GET `
            -ErrorAction Stop

        # Prefer wired IP
        $WiredIP = @($ManagedDevice.hardwareInformation.wiredIPv4Addresses) |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            Select-Object -First 1

        if ($WiredIP) {
            $DeviceIP = $WiredIP
            $ConnectionType = "Wired"
        }
        elseif ($Device.WiFiIPv4Address) {
            $DeviceIP = $Device.WiFiIPv4Address
            $ConnectionType = "Wi-Fi"
        }
        else {
            $Results.Add(@{
                oldName     = $DeviceName
                newName     = ""
                ipAddress   = ""
                targetGroup = ""
                status      = "Skipped"
                error       = "No wired or Wi-Fi IPv4 address found"
            })

            Write-Warning "No wired or Wi-Fi IPv4 address found for $DeviceName. Skipping."
            continue
        }

        # Extract third octet
        $SiteSubnet = $DeviceIP.Split('.')[2]

        Write-Host "Device: $DeviceName"
        Write-Host "Serial Number: $SerialNumber"
        Write-Host "Connection: $ConnectionType"
        Write-Host "IP Address: $DeviceIP"
        Write-Host "Site Subnet: $SiteSubnet"

        # Find target group using device subnet
        $Filter = "$SchemaID/SiteSubnetOctet eq '$SiteSubnet'"

        $TargetGroup = @(Get-MgGroup `
            -Filter $Filter `
            -Property "id,displayName,$SchemaID" `
            -All `
            -ErrorAction Stop
        )

        if ($TargetGroup.Count -ne 1) {
            $Results.Add(@{
                oldName     = $DeviceName
                newName     = ""
                ipAddress   = $DeviceIP
                targetGroup = ""
                status      = "Skipped"
                error       = "Expected one target group for subnet $SiteSubnet, found $($TargetGroup.Count)"
            })

            Write-Warning "Skipping $DeviceName - expected one target group for subnet $SiteSubnet, found $($TargetGroup.Count)"
            continue
        }

        # Find the associated Entra device using its device ID
        $EntraDeviceId = $ManagedDevice.azureADDeviceId

        $EntraDevices = @(Get-MgDevice `
            -Filter "deviceId eq '$EntraDeviceId'" `
            -Property "id,deviceId,displayName" `
            -ErrorAction Stop)

        if ($EntraDevices.Count -ne 1) {
        throw "Expected one Entra device, found $($EntraDevices.Count)"
        }

        $EntraDevice = $EntraDevices[0]

        # Get the device's group memberships
        $Groups = Get-MgDeviceMemberOf `
            -DeviceId $EntraDevice.Id `
            -All `
            -ErrorAction Stop

        # Find current location groups
        $CurrentGroup = @(
            $Groups | Where-Object {
                $_.AdditionalProperties.displayName -like '# Your device group naming convention'
            }
        )

        if ([string]::IsNullOrWhiteSpace($SerialNumber)) {
        throw "No serial number found in inventory CSV"
        }

        # Construct new computer name using CSV serial number
        $NewGroupName = $TargetGroup.DisplayName.Substring(0,6)
        $NewComputerName = "$NewGroupName-$SerialNumber"

        $GroupChanged = $false
        $NameChanged = $false

        # Check whether device is already in target group
        $IsInTargetGroup = $CurrentGroup.Id -contains $TargetGroup[0].Id

        # Add device to target group if necessary
        if (-not $IsInTargetGroup) {

            New-MgGroupMemberByRef `
                -GroupId $TargetGroup[0].Id `
                -BodyParameter @{
                    "@odata.id" = "https://graph.microsoft.com/v1.0/directoryObjects/$($EntraDevice.Id)"
                } `
                -ErrorAction Stop
            $GroupChanged = $true
        }
        # Remove device from all incorrect location groups
        foreach ($Group in $CurrentGroup) {

            if ($Group.Id -ne $TargetGroup[0].Id) {

            Remove-MgGroupMemberByRef `
                -GroupId $Group.Id `
                -DirectoryObjectId $EntraDevice.Id `
                -ErrorAction Stop
                $GroupChanged = $true
            }
        }
        # Rename regardless of whether group membership changed
        if ($DeviceName -ne $NewComputerName) {

            Set-MgBetaDeviceManagementManagedDeviceName `
                -ManagedDeviceId $DeviceId `
                -DeviceName $NewComputerName `
                -ErrorAction Stop

            $NameChanged = $true
        }
        # Determine processing status
        $Status = if ($GroupChanged -or $NameChanged) {
        "Success"
        }
        else {
        "Unchanged"
        }

        # Record processing result
        $Results.Add(@{
            oldName     = $DeviceName
            newName     = $NewComputerName
            ipAddress   = $DeviceIP
            targetGroup = $TargetGroup[0].DisplayName
            status      = $Status
            error       = ""
        })
    }
    catch {
        $Results.Add(@{
            oldName     = $DeviceName
            newName     = $NewComputerName
            ipAddress   = $DeviceIP
            targetGroup = if ($null -ne $TargetGroup) { $TargetGroup[0].DisplayName } else { "" }
            status      = "Failed"
            error       = $_.Exception.Message
        })

        Write-Warning "Failed processing $DeviceName : $($_.Exception.Message)"
        continue
    }
}
$Successful = @($Results | Where-Object { $_.status -eq "Success" }).Count
$Unchanged  = @($Results | Where-Object { $_.status -eq "Unchanged" }).Count
$Failed     = @($Results | Where-Object { $_.status -eq "Failed" }).Count
$Skipped    = @($Results | Where-Object { $_.status -eq "Skipped" }).Count

$Body = @{
    functionName   = "RemoveMoveRename"
    timestamp      = (Get-Date).ToUniversalTime().ToString("o")
    totalProcessed = $Devices.Count
    successful     = $Successful
    unchanged      = $Unchanged 
    failed         = $Failed
    skipped        = $Skipped
    devices        = @($Results)
}

$JsonBody = $Body | ConvertTo-Json -Depth 10
$uri = # Your logic app url

Invoke-RestMethod `
    -Method POST `
    -Uri $uri `
    -Body $JsonBody `
    -ContentType "application/json" `
    -ErrorAction Stop
