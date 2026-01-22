<# 
# DISCLAIMER:
# This script is provided "as is" without warranty of any kind, either expressed or implied.
# Use it at your own risk. The author and contributors assume no responsibility for any loss or damage
# arising from the use or misuse of this script. Before executing in a production environment,
# please review, test, and modify the script to suit your specific requirements.
#
# It is recommended that you backup your data and validate all operations in a safe, non-production
# environment. Ensure that you have the appropriate permissions and that you comply with your organization's
# policies and any applicable regulatory requirements. The script's functionality is provided for informational
# purposes only.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$SourceResourceGroup,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$DestResourceGroup,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$SourceSnapshot,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$DestinationDisk,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$DstLocation,

    [Parameter(Mandatory = $false)]
    [ValidateRange(60, 604800)]
    [int]$DurationSeconds = 3600,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$AzCopyPath = "azcopy"

    ,
    [Parameter(Mandatory = $false)]
    [switch]$Force
)

@'
DISCLAIMER:
This script is provided "as is" without warranty of any kind. Use it at your own risk.
Validate in a non-production environment and ensure you have the proper permissions
and approvals before running in production. v2026-01-22.05
'@ | Write-Output

#-----------------------------------------
# Step 1: Grant SAS access for the source snapshot (read access)
#-----------------------------------------
Write-Output "Granting read access to source snapshot..."
$sourceSasResult = Grant-AzSnapshotAccess -ResourceGroupName $SourceResourceGroup `
                                            -SnapshotName $SourceSnapshot `
                                            -Access Read `
                                            -DurationInSecond $DurationSeconds
$sourceSasUrl = $sourceSasResult.AccessSAS
Write-Output "Source Snapshot SAS URL: $sourceSasUrl"

#-----------------------------------------
# Step 1b: Determine upload size from source snapshot
#-----------------------------------------
Write-Output "Determining source snapshot size..."
$uploadSize = $null

try {
    $headResponse = Invoke-WebRequest -Method Head -Uri $sourceSasUrl -MaximumRedirection 5 -ErrorAction Stop
    $contentLengthHeader = $headResponse.Headers["Content-Length"]

    if ($contentLengthHeader) {
        $contentLengthValue = $contentLengthHeader[0]
        $uploadSize = [int64]$contentLengthValue
        Write-Output "Snapshot Content-Length (bytes): $uploadSize"
    } else {
        Write-Warning "Snapshot HEAD response did not include Content-Length."
    }
} catch {
    Write-Warning "Failed to read snapshot size via SAS: $($_.Exception.Message). Falling back to snapshot metadata."
}

if (-not $uploadSize -or $uploadSize -le 0) {
    Write-Output "Retrieving snapshot metadata for size fallback..."
    $sourceSnapshotInfo = Get-AzSnapshot -ResourceGroupName $SourceResourceGroup -SnapshotName $SourceSnapshot

    if (-not $sourceSnapshotInfo) {
        throw "Snapshot $SourceSnapshot was not found in resource group $SourceResourceGroup."
    }

    $uploadSize = [int64]([math]::Ceiling($sourceSnapshotInfo.DiskSizeGB) * 1GB)
}

$mib = [int64]1MB
$pageBlobPayload = $uploadSize - 512
$remainder = $pageBlobPayload % $mib

if ($remainder -ne 0) {
    $padding = $mib - $remainder
    Write-Warning "Adjusting upload size by $padding bytes to align to a MiB boundary."
    $pageBlobPayload += $padding
    $uploadSize = $pageBlobPayload + 512
}

Write-Output "Calculated upload size (bytes): $uploadSize"

#-----------------------------------------
# Step 2: Create new disk with Upload create option in the destination resource group
#-----------------------------------------
$existingDisk = Get-AzDisk -ResourceGroupName $DestResourceGroup -DiskName $DestinationDisk -ErrorAction SilentlyContinue

if ($existingDisk) {
    if ($Force) {
        Write-Warning "Destination disk $DestinationDisk already exists. Removing because -Force was specified."
        Remove-AzDisk -ResourceGroupName $DestResourceGroup -DiskName $DestinationDisk -Force
    } else {
        throw "Destination disk $DestinationDisk already exists in $DestResourceGroup. Remove it or rerun with -Force."
    }
}

Write-Output "Creating new disk in upload mode..."
$diskConfig = New-AzDiskConfig -Location $DstLocation `
                               -CreateOption Upload `
                               -UploadSizeInBytes $uploadSize
$disk = New-AzDisk -ResourceGroupName $DestResourceGroup `
                   -DiskName $DestinationDisk `
                   -Disk $diskConfig
Write-Output "Created destination disk with ID: $($disk.Id)"

#-----------------------------------------
# Step 3: Grant SAS access for the destination disk (write access)
#-----------------------------------------
Write-Output "Granting write access to destination disk..."
$destSasResult = Grant-AzDiskAccess -ResourceGroupName $DestResourceGroup `
                                    -DiskName $DestinationDisk `
                                    -Access Write `
                                    -DurationInSecond $DurationSeconds
$destSasUrl = $destSasResult.AccessSAS
Write-Output "Destination Disk SAS URL: $destSasUrl"

#-----------------------------------------
# Step 4: Use AzCopy to copy from source snapshot to destination disk
#-----------------------------------------
Write-Output "Starting AzCopy transfer..."
$azCopyArgs = @(
    "copy"
    $sourceSasUrl
    $destSasUrl
    "--blob-type=PageBlob"
)
Write-Output ("AzCopy command: {0} {1}" -f $AzCopyPath, ($azCopyArgs -join ' '))
& $AzCopyPath @azCopyArgs

if ($LASTEXITCODE -ne 0) {
    throw "AzCopy failed with exit code $LASTEXITCODE."
}

#-----------------------------------------
# Step 5: Revoke SAS access after copy completes
#-----------------------------------------
Write-Output "Revoking SAS access for source snapshot and destination disk..."
Revoke-AzSnapshotAccess -ResourceGroupName $SourceResourceGroup -SnapshotName $SourceSnapshot
Revoke-AzDiskAccess -ResourceGroupName $DestResourceGroup -DiskName $DestinationDisk

Write-Output "SAS access revoked and copy operation completed."
