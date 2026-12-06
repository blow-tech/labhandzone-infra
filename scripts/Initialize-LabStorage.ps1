#requires -Version 5.1
<#
.SYNOPSIS
    Preview the two approved disks for one lab host, or provision its blank disks.
.DESCRIPTION
    Run locally with a reviewed JSON manifest. For shared disks first fence all
    other writers and verify SAN ownership. An interrupted GPT/partition operation
    requires manual inspection. Existing partitions are never reformatted.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact='High')]
param(
    [Parameter(Mandatory)][string]$ManifestPath,
    [switch]$Apply
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
if ($manifest.ComputerName -ne [Environment]::MachineName -or
    $manifest.Role -notin 'Target','Initiator' -or @($manifest.Disks).Count -ne 2) {
    throw 'Expected an exact local computer name, Target/Initiator role and two disk mappings.'
}
$ids = @{}
$letters = @{}
foreach ($spec in $manifest.Disks) {
    if ([string]::IsNullOrWhiteSpace($spec.UniqueId) -or $spec.UniqueId -match '[*?\[\]]' -or
        $spec.DriveLetter -cnotmatch '^[D-Z]$' -or [long]$spec.SizeBytes -le 0 -or
        $spec.Label -notmatch '^[a-zA-Z0-9_-]{1,32}$' -or $ids.ContainsKey($spec.UniqueId) -or
        $letters.ContainsKey($spec.DriveLetter)) { throw 'Invalid or duplicate manifest entry.' }
    if (($manifest.Role -eq 'Initiator' -and $spec.BusType -ne 'iSCSI') -or
        ($manifest.Role -eq 'Target' -and $spec.BusType -notin 'SCSI','SAS','SATA','RAID','NVMe','Virtual','File Backed Virtual')) {
        throw 'Storage transport does not match the approved role.'
    }
    $ids[$spec.UniqueId] = $true
    $letters[$spec.DriveLetter] = $true
}

function Get-ApprovedDisk($Spec) {
    $matches = @(Get-Disk -ErrorAction Stop | Where-Object { $_.UniqueId -ceq $Spec.UniqueId })
    if ($matches.Count -ne 1) { throw "Missing or ambiguous disk $($Spec.UniqueId)." }
    $disk = $matches[0]
    if ($disk.IsBoot -or $disk.IsSystem -or $disk.IsClustered -or $disk.IsReadOnly -or
        $disk.Size -ne [long]$Spec.SizeBytes -or $disk.BusType -ne $Spec.BusType) {
        throw "Disk eligibility or capacity changed for $($Spec.UniqueId)."
    }
    if ($manifest.Role -eq 'Initiator') {
        if ($manifest.TargetIqn -notmatch '^iqn\.') { throw 'An exact target IQN is required.' }
        $sessions = @(Get-IscsiSession -ErrorAction Stop | Where-Object { $_.IsConnected -and $_.TargetNodeAddress -ceq $manifest.TargetIqn })
        $targetDisks = @(foreach ($session in $sessions) {
            Get-Disk -iSCSISession $session -ErrorAction Stop | Where-Object { $_.UniqueId -ceq $Spec.UniqueId }
        })
        if (-not $sessions.Count -or -not $targetDisks.Count) { throw 'LUN does not belong to the approved target session.' }
    }
    $occupied = @(Get-Partition -ErrorAction Stop | Where-Object { $_.DriveLetter -eq $Spec.DriveLetter })
    if ($disk.PartitionStyle -eq 'RAW') {
        if ($occupied.Count -or $disk.NumberOfPartitions -gt 0 -or (Get-PSDrive -Name $Spec.DriveLetter -ErrorAction SilentlyContinue)) {
            throw 'RAW disk or requested drive letter is already in use.'
        }
    } else {
        if ($disk.PartitionStyle -ne 'GPT' -or $disk.IsOffline -or $occupied.Count -ne 1 -or
            $occupied[0].DiskNumber -ne $disk.Number) { throw 'Existing layout needs manual inspection.' }
        $vol = Get-Volume -DriveLetter $Spec.DriveLetter -ErrorAction Stop
        if ($vol.FileSystem -ne 'NTFS' -or $vol.FileSystemLabel -ne $Spec.Label -or $vol.HealthStatus -ne 'Healthy') {
            throw 'Existing volume differs from the approved layout.'
        }
    }
    return $disk
}

# Check the whole manifest before the first write. Resolve the immutable ID
# again after confirmation and after bringing a previously offline disk online.
foreach ($spec in $manifest.Disks) {
    $disk = Get-ApprovedDisk $spec
    [pscustomobject]@{UniqueId=$disk.UniqueId; SizeBytes=$disk.Size; Style=$disk.PartitionStyle; DriveLetter=$spec.DriveLetter; Label=$spec.Label}
}
if (-not $Apply) { return }
foreach ($spec in $manifest.Disks) {
    $disk = Get-ApprovedDisk $spec
    if ($disk.PartitionStyle -ne 'RAW') { continue }
    if (-not $PSCmdlet.ShouldProcess($spec.UniqueId, "Initialize GPT and create NTFS $($spec.DriveLetter): ($($spec.Label))")) { continue }
    $disk = Get-ApprovedDisk $spec
    if ($disk.PartitionStyle -ne 'RAW') { throw 'Disk changed during confirmation.' }
    if ($disk.IsOffline) {
        Set-Disk -UniqueId $spec.UniqueId -IsOffline $false -ErrorAction Stop
        $disk = Get-ApprovedDisk $spec
        if ($disk.IsOffline -or $disk.PartitionStyle -ne 'RAW') { throw 'Disk changed while coming online.' }
    }
    $partition = Initialize-Disk -UniqueId $spec.UniqueId -PartitionStyle GPT -PassThru -ErrorAction Stop |
        New-Partition -UseMaximumSize -DriveLetter $spec.DriveLetter -ErrorAction Stop
    $partition | Format-Volume -FileSystem NTFS -NewFileSystemLabel $spec.Label -Confirm:$false -ErrorAction Stop | Out-Null
    $null = Get-ApprovedDisk $spec
}
