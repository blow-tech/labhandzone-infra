# Isolated entry-point tests. Every Windows storage command is a fixture.
$ErrorActionPreference = 'Stop'
$entry = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Initialize-LabStorage.ps1'
$manifestPath = [IO.Path]::GetTempFileName()
$manifest = @{
    ComputerName = [Environment]::MachineName
    Role = 'Target'
    Disks = @(
        @{UniqueId='approved-a'; SizeBytes=100; BusType='SAS'; DriveLetter='Q'; Label='Quorum'}
        @{UniqueId='approved-b'; SizeBytes=200; BusType='SAS'; DriveLetter='S'; Label='SQLData'}
    )
}
$global:ProvisionDisks = @{}
$global:ProvisionLetters = @{}
$global:ProvisionCalls = @()
foreach ($spec in $manifest.Disks) {
    $global:ProvisionDisks[$spec.UniqueId] = [pscustomobject]@{
        UniqueId=$spec.UniqueId; Size=$spec.SizeBytes; BusType=$spec.BusType
        Number=$global:ProvisionDisks.Count; NumberOfPartitions=0; PartitionStyle='RAW'
        IsReadOnly=$false; IsBoot=$false; IsSystem=$false; IsOffline=$false; IsClustered=$false
    }
}
function Get-Disk {
    param($iSCSISession)
    if ($iSCSISession) { return $global:ProvisionDisks['approved-a'] }
    $global:ProvisionDisks.Values
}
function Get-Partition { $global:ProvisionLetters.Values }
function Get-PSDrive { param($Name) }
function Get-Volume { param($DriveLetter) $global:ProvisionLetters[$DriveLetter] }
function Set-Disk { throw 'Unexpected disk state change' }
function Get-IscsiSession { [pscustomobject]@{TargetNodeAddress='iqn.fixture'; IsConnected=$true} }
function Initialize-Disk {
    param($UniqueId, $PartitionStyle, [switch]$PassThru)
    $global:ProvisionCalls += $UniqueId
    $global:ProvisionDisks[$UniqueId].PartitionStyle = $PartitionStyle
    $global:ProvisionDisks[$UniqueId]
}
function New-Partition {
    param([Parameter(ValueFromPipeline)]$Disk, [switch]$UseMaximumSize, $DriveLetter)
    process {
        $Disk.NumberOfPartitions = 1
        $part = [pscustomobject]@{DriveLetter=$DriveLetter; DiskNumber=$Disk.Number; FileSystem=''; FileSystemLabel=''; HealthStatus='Healthy'}
        $global:ProvisionLetters[$DriveLetter] = $part
        $part
    }
}
function Format-Volume {
    param([Parameter(ValueFromPipeline)]$Partition, $FileSystem, $NewFileSystemLabel, $Confirm)
    process { $Partition.FileSystem=$FileSystem; $Partition.FileSystemLabel=$NewFileSystemLabel }
}
try {
    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifestPath
    & $entry -ManifestPath $manifestPath | Out-Null
    & $entry -ManifestPath $manifestPath -Apply -WhatIf | Out-Null
    if ($global:ProvisionCalls.Count) { throw 'Preview changed disk state' }
    $global:ProvisionDisks['approved-b'].IsSystem = $true
    $rejected = $false
    try { & $entry -ManifestPath $manifestPath -Apply -Confirm:$false | Out-Null }
    catch { if ($_.Exception.Message -notmatch 'eligibility') { throw }; $rejected = $true }
    if (-not $rejected -or $global:ProvisionCalls.Count) { throw 'Second disk must fail before first write' }
    $global:ProvisionDisks['approved-b'].IsSystem = $false
    & $entry -ManifestPath $manifestPath -Apply -Confirm:$false | Out-Null
    & $entry -ManifestPath $manifestPath -Apply -Confirm:$false | Out-Null
    if (($global:ProvisionCalls -join ',') -ne 'approved-a,approved-b') { throw 'Initialize each approved RAW disk exactly once' }
    $global:ProvisionLetters['Q'].FileSystemLabel = 'unexpected'
    $rejected = $false
    try { & $entry -ManifestPath $manifestPath -Apply -Confirm:$false | Out-Null }
    catch { if ($_.Exception.Message -notmatch 'Existing volume differs') { throw }; $rejected = $true }
    if (-not $rejected -or $global:ProvisionCalls.Count -ne 2) { throw 'Existing volume mismatch must stop' }
    $global:ProvisionLetters['Q'].FileSystemLabel = 'Quorum'
    $manifest.Role = 'Initiator'
    $manifest.TargetIqn = 'iqn.fixture'
    foreach ($spec in $manifest.Disks) {
        $spec.BusType = 'iSCSI'
        $global:ProvisionDisks[$spec.UniqueId].BusType = 'iSCSI'
    }
    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifestPath
    $rejected = $false
    try { & $entry -ManifestPath $manifestPath -Apply -Confirm:$false | Out-Null }
    catch { if ($_.Exception.Message -notmatch 'approved target session') { throw }; $rejected = $true }
    if (-not $rejected -or $global:ProvisionCalls.Count -ne 2) { throw 'Foreign LUN must stop the run' }
    Write-Output 'PASS iSCSI target binding.'
    Write-Output 'PASS manifest preflight, preview, WhatIf, RAW-only apply, rerun and mismatched-volume refusal.'
} finally {
    Remove-Item -LiteralPath $manifestPath -Force
}
