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

$SchemaID = "ext47ztqsgx_siteinformation"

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

        # Validate serial number from CSV
        if ([string]::IsNullOrWhiteSpace($SerialNumber)) {
            $Results.Add(@{
                oldName     = $DeviceName
                newName     = ""
                ipAddress   = $DeviceIP
                targetGroup = ""
                status      = "Skipped"
                error       = "No serial number found in inventory CSV"
            })

            Write-Warning "Skipping $DeviceName - no serial number found"
            continue
        }

        # Extract third octet
        $SiteSubnet = $DeviceIP.Split('.')[2]

        Write-Host "Device: $DeviceName"
        Write-Host "Serial Number: $SerialNumber"
        Write-Host "Connection: $ConnectionType"
        Write-Host "IP Address: $DeviceIP"
        Write-Host "Site Subnet: $SiteSubnet"

        # Find the associated Entra device
        $ManagedDevice = Get-MgBetaDeviceManagementManagedDevice `
            -ManagedDeviceId $DeviceId `
            -Property "id,deviceName,azureADDeviceId" `
            -ErrorAction Stop

        $EntraDeviceId = $ManagedDevice.AzureADDeviceId

        # Retrieve the Entra device object
        $EntraDevices = @(Get-MgDevice `
            -Filter "deviceId eq '$EntraDeviceId'" `
            -ErrorAction Stop)

        if ($EntraDevices.Count -ne 1) {
        Write-Warning "Skipping $DeviceName - expected one Entra device, found $($EntraDevices.Count)"
        continue
        }

        $EntraDevice = $EntraDevices[0]

        # Get the device's group memberships
        $Groups = Get-MgDeviceMemberOf `
            -DeviceId $EntraDevice.Id `
            -All `
            -ErrorAction Stop

        # Find current location groups
        $CurrentGroups = @(
            $Groups |
                ForEach-Object { $_.AdditionalProperties.displayName } |
                Where-Object { $_ -like 'OU[A-Z][A-Z][A-Z][A-Z] (*' } |
                Select-Object -Unique
        )

        if ($CurrentGroups.Count -ne 1) {
            $Results.Add(@{
                oldName     = $DeviceName
                newName     = ""
                ipAddress   = $DeviceIP
                targetGroup = ""
                status      = "Skipped"
                error       = "Expected one current location group, found $($CurrentGroups.Count)"
            })

            Write-Warning "Skipping $DeviceName - expected one current location group, found $($CurrentGroups.Count)"
            continue
        }

        If ($DeviceName.substring(0,6) -eq $CurrentGroups.substring(0,6)) {
            $Results.Add(@{
                oldName     = $DeviceName
                newName     = ""
                ipAddress   = $DeviceIP
                targetGroup = ""
                status      = "Skipped"
                error       = "Device is already in the correct location group"
            })

            Write-Warning "Skipping $DeviceName - device is already in the correct location group"
            continue
        }

        # Retrieve current group object
        $CurrentGroupResults = @(
            Get-MgGroup `
                -Filter "displayName eq '$($CurrentGroups[0])'" `
                -Property "id,displayName,$SchemaID" `
                -ErrorAction Stop
        )

        if ($CurrentGroupResults.Count -ne 1) {
            $Results.Add(@{
                oldName     = $DeviceName
                newName     = ""
                ipAddress   = $DeviceIP
                targetGroup = ""
                status      = "Skipped"
                error       = "Expected one current group object, found $($CurrentGroupResults.Count)"
            })

            Write-Warning "Skipping $DeviceName - expected one current group object, found $($CurrentGroupResults.Count)"
            continue
        }

        $CurrentGroup = $CurrentGroupResults[0]

        # Find target group using device subnet
        $Filter = "$SchemaID/SiteSubnetOctet eq '$SiteSubnet'"

        $TargetGroups = @(Get-MgGroup `
            -Filter $Filter `
            -Property "id,displayName,$SchemaID" `
            -All `
            -ErrorAction Stop
        )

        if ($TargetGroups.Count -ne 1) {
            $Results.Add(@{
                oldName     = $DeviceName
                newName     = ""
                ipAddress   = $DeviceIP
                targetGroup = ""
                status      = "Skipped"
                error       = "Expected one target group for subnet $SiteSubnet, found $($TargetGroups.Count)"
            })

            Write-Warning "Skipping $DeviceName - expected one target group for subnet $SiteSubnet, found $($TargetGroups.Count)"
            continue
        }

        $TargetGroup = $TargetGroups[0]

        # Construct new computer name using CSV serial number
        $NewGroupName = $TargetGroup.DisplayName.Substring(0,6)
        $NewComputerName = "$NewGroupName-$SerialNumber"

        # Move device only if location group is incorrect
        if ($CurrentGroup.Id -ne $TargetGroup.Id) {

            $IsInTargetGroup = @(
                $Groups | Where-Object { $_.Id -eq $TargetGroup.Id }
            ).Count -gt 0

            if (-not $IsInTargetGroup) {
                New-MgGroupMemberByRef `
                    -GroupId $TargetGroup.Id `
                    -BodyParameter @{
                        "@odata.id" = "https://graph.microsoft.com/v1.0/directoryObjects/$($EntraDevice.Id)"
                    } `
                    -ErrorAction Stop
            }

            Remove-MgGroupMemberByRef `
                -GroupId $CurrentGroup.Id `
                -DirectoryObjectId $EntraDevice.Id `
                -ErrorAction Stop
        }

        # Rename regardless of whether group membership changed
        if ($DeviceName -ne $NewComputerName) {
            Set-MgBetaDeviceManagementManagedDeviceName `
                -ManagedDeviceId $DeviceId `
                -DeviceName $NewComputerName `
                -ErrorAction Stop
        }

        # Record successful processing
        $Results.Add(@{
            oldName     = $DeviceName
            newName     = $NewComputerName
            ipAddress   = $DeviceIP
            targetGroup = $TargetGroup.DisplayName
            status      = "Success"
            error       = ""
        })
    }
    catch {
        $Results.Add(@{
            oldName     = $DeviceName
            newName     = $NewComputerName
            ipAddress   = $DeviceIP
            targetGroup = if ($null -ne $TargetGroup) { $TargetGroup.DisplayName } else { "" }
            status      = "Failed"
            error       = $_.Exception.Message
        })

        Write-Warning "Failed processing $DeviceName : $($_.Exception.Message)"
        continue
    }
}

# Generate report after all devices have been processed
$Successful = @($Results | Where-Object { $_.status -eq "Success" }).Count
$Failed     = @($Results | Where-Object { $_.status -eq "Failed" }).Count
$Skipped    = @($Results | Where-Object { $_.status -eq "Skipped" }).Count

$Body = @{
    functionName   = "RemoveMoveRename"
    timestamp      = (Get-Date).ToUniversalTime().ToString("o")
    totalProcessed = $Devices.Count
    successful     = $Successful
    failed         = $Failed
    skipped        = $Skipped
    devices        = @($Results)
}

$JsonBody = $Body | ConvertTo-Json -Depth 10
$uri = "https://prod-21.northcentralus.logic.azure.com:443/workflows/47b105364e18409d9e8b46a36c7de817/triggers/When_an_HTTP_request_is_received/paths/invoke?api-version=2016-10-01&sp=%2Ftriggers%2FWhen_an_HTTP_request_is_received%2Frun&sv=1.0&sig=8nsaPXS60TnRTrowwX_x_Ryr6ero9fdVBXFMbZrXstg"

Invoke-RestMethod `
    -Method POST `
    -Uri $uri `
    -Body $JsonBody `
    -ContentType "application/json" `
    -ErrorAction Stop
