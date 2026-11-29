[CmdletBinding()]
param([switch]$InspectOnly, [ValidateSet('Extend','Shrink','Move')][string]$Operation = 'Extend')

$ErrorActionPreference = 'Stop'
$windowsPath = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
$windowsPowerShell = Join-Path $windowsPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
$storageEngine = {
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$winREType = '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'
$winREFolder = 'Recovery\WindowsRE'
$imageName = "$winREFolder\winre.wim"
$winREConfig = Join-Path $env:windir 'System32\Recovery\ReAgent.xml'
$jobDirectory = $null
$letter = $null
$mountedVolume = $null
$sourceLetter = $null
$sourceVolume = $null
$disabledRecovery = $false
$applied = $false
$source = $null

function Send-Result($Data) {
    [Console]::WriteLine('RESULT ' + (ConvertTo-Json -InputObject $Data -Compress))
}

function Write-Status([string]$Message) { [Console]::WriteLine($Message) }

function Invoke-WindowsTool([string]$Name, [string[]]$CommandArguments) {
    $output = & (Join-Path $env:windir "System32\$Name.exe") @CommandArguments | Out-String
    $code = $LASTEXITCODE
    if ($code -ne 0) { throw "$Name ($code) $($output.Trim())" }
    $output
}

function Invoke-DiskPart([string[]]$Commands) {
    $scriptPath = Join-Path $jobDirectory 'diskpart.txt'
    Set-Content -LiteralPath $scriptPath -Value $Commands -Encoding ASCII
    Invoke-WindowsTool 'diskpart' @('/s', $scriptPath) | Out-Null
}

function Confirm-WinRE($Partition) {
    $state = ([xml](Get-Content -LiteralPath $winREConfig -Raw)).WindowsRE
    $location = Invoke-WindowsTool 'reagentc' @('/info')
    $expected = '(?i)harddisk{0}\\partition{1}\\Recovery\\WindowsRE' -f $Partition.DiskNumber, $Partition.PartitionNumber
    if ($state.InstallState.state -ne '1' -or [uint64]$state.WinreLocation.offset -ne $Partition.Offset -or
        $location -notmatch $expected) {
        throw 'Windows 복구 환경의 실제 위치가 확인되지 않았습니다.'
    }
}

function New-Plan {
    if ($env:SystemDrive -ne 'C:') { throw '이 프로그램은 Windows 시스템 드라이브가 C:인 PC를 지원합니다.' }
    $os = Get-Partition -DriveLetter C
    $disk = Get-Disk -Number $os.DiskNumber
    $volume = Get-Volume -DriveLetter C
    $parts = @(Get-Partition -DiskNumber $disk.Number | Sort-Object Offset)
    if (-not $os.IsBoot -or $disk.PartitionStyle -ne 'GPT' -or $disk.IsOffline -or $disk.IsReadOnly -or
        $disk.HealthStatus -ne 'Healthy' -or $volume.HealthStatus -ne 'Healthy' -or $volume.FileSystem -ne 'NTFS') {
        throw '정상 상태의 GPT 디스크에 있는 NTFS Windows 시스템 드라이브만 지원합니다.'
    }
    $after = @($parts | Where-Object Offset -gt $os.Offset)
    $limits = Get-PartitionSupportedSize -DriveLetter C
    $supportedMax = $limits.SizeMax
    $target = $os.Size
    $kind = 'None'
    $message = switch ($Operation) {
        'Shrink' { 'Windows에서 현재 C:를 더 축소할 수 없습니다.' }
        'Move' { '이동할 수 있는 Windows 복구 파티션과 디스크 끝의 빈 공간이 필요합니다.' }
        default { 'C:가 현재 디스크 구성에서 사용할 수 있는 최대 크기입니다.' }
    }
    $oldRecovery = $null
    $recoverySize = 0
    $recoveryOffset = 0

    if ($Operation -eq 'Shrink' -and $limits.SizeMin -lt ($os.Size - 1MB)) {
        $kind = 'Shrink'
        $message = '축소 후 C: 용량을 입력하세요.'
    }
    if ($Operation -eq 'Extend' -and $supportedMax -gt ($os.Size + 1MB)) {
        $kind = 'Extend'
        $target = $supportedMax
        $message = 'C: 바로 뒤의 미할당 공간을 C:에 합칠 수 있습니다.'
    }
    if ($Operation -ne 'Shrink' -and $after.Count -eq 1 -and $after[0].GptType -eq $winREType -and -not $after[0].IsSystem -and -not $after[0].IsBoot) {
        $oldRecovery = $after[0]
        if ($Operation -eq 'Move' -and ($disk.Size - ($oldRecovery.Offset + $oldRecovery.Size)) -lt 16MB) {
            $message = 'Windows 복구 파티션이 이미 디스크 끝에 있습니다.'
        }
        $recoveryVolume = Get-Volume -Partition $oldRecovery
        if ($recoveryVolume.FileSystem -eq 'NTFS' -and $recoveryVolume.HealthStatus -eq 'Healthy') {
            $usedRecovery = $recoveryVolume.Size - $recoveryVolume.SizeRemaining
            $recoverySize = [math]::Max([uint64](990MB), [uint64]([math]::Ceiling(($usedRecovery + 270MB) / 1MB) * 1MB))
            $diskEnd = [uint64]([math]::Floor(($disk.Size - 34 * $disk.LogicalSectorSize) / 1MB) * 1MB)
            $recoveryOffset = $diskEnd - $recoverySize
            if ($recoverySize -le 4GB -and $recoveryOffset -ge ($oldRecovery.Offset + $oldRecovery.Size) -and
                ($recoveryOffset - $os.Offset) -gt ($target + 16MB)) {
                try {
                    Confirm-WinRE $oldRecovery
                    if ($Operation -eq 'Move') {
                        $kind = 'Relocate'
                        $message = 'Windows 복구 파티션을 디스크 끝으로 옮길 수 있습니다.'
                    } else {
                        $target = $recoveryOffset - $os.Offset
                        $kind = 'Move'
                        $message = 'Windows 복구 파티션을 디스크 끝으로 옮긴 뒤 C:를 확장할 수 있습니다.'
                    }
                } catch {
                    if ($kind -eq 'None') { $message = '뒤쪽 미할당 공간이 있지만, 기존 복구 환경의 위치를 확인할 수 없습니다.' }
                }
            }
        }
    } elseif ($Operation -eq 'Extend' -and $after.Count -gt 0 -and $kind -eq 'None' -and $disk.LargestFreeExtent -gt 16MB) {
        $message = 'C: 뒤에 다른 파티션이 있어 이 프로그램으로 확장할 수 없습니다.'
    }
    if ($kind -ne 'None') {
        $encryption = Get-BitLockerVolume -MountPoint 'C:'
        if ($encryption.VolumeStatus -ne 'FullyDecrypted') {
            $kind = 'None'
            $target = $os.Size
            $message = 'BitLocker 또는 장치 암호화가 적용돼 있어 이 프로그램에서 파티션을 변경할 수 없습니다.'
        }
    }
    $fingerprint = @($disk.UniqueId, $disk.Number, $disk.Size, $Operation, $kind, $target, $recoveryOffset)
    foreach ($part in $parts) {
        $fingerprint += @($part.Guid, $part.PartitionNumber, $part.Offset, $part.Size, $part.GptType)
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $token = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($fingerprint -join '|')))).Replace('-', '') }
    finally { $sha.Dispose() }
    [pscustomobject]@{
        Disk=$disk; OS=$os; Volume=$volume; Kind=$kind; Target=$target; Minimum=$limits.SizeMin; Message=$message; Token=$token
        Recovery=$oldRecovery; RecoverySize=$recoverySize; RecoveryOffset=$recoveryOffset
    }
}

function Get-Preview($Plan) {
    @{
        Disk=[string]$Plan.Disk.FriendlyName
        Current=[long]$Plan.Volume.Size
        Free=[long]$Plan.Volume.SizeRemaining
        Target=[long]$Plan.Target
        Minimum=[long]$Plan.Minimum
        Kind=$Plan.Kind
        Message=$Plan.Message
        Token=$Plan.Token
    }
}

function New-JobDirectory {
    $parent = [IO.Path]::GetFullPath($env:ProgramData)
    $path = Join-Path $parent ('CDriveExtend-' + [Guid]::NewGuid().ToString('N'))
    $security = New-Object Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    foreach ($id in @('S-1-5-18', 'S-1-5-32-544')) {
        $account = New-Object Security.Principal.SecurityIdentifier($id)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($account, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $security.AddAccessRule($rule)
    }
    [IO.Directory]::CreateDirectory($path, $security).FullName
}

function Remove-JobDirectory([string]$Path) {
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    if ([IO.Path]::GetDirectoryName($resolved) -ne [IO.Path]::GetFullPath($env:ProgramData) -or
        [IO.Path]::GetFileName($resolved) -notmatch '^CDriveExtend-[0-9a-f]{32}$' -or
        ((Get-Item -LiteralPath $resolved -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw '임시 작업 폴더를 확인할 수 없습니다.'
    }
    foreach ($item in Get-ChildItem -LiteralPath $resolved -Force) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '임시 폴더에 다시 분석 지점이 있습니다.' }
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

function Get-VolumeLink([string]$Drive) {
    $output = & (Join-Path $env:windir 'System32\mountvol.exe') ($Drive + ':') /L | Out-String
    if ($LASTEXITCODE -eq 0 -and $output -match '\\\\\?\\Volume\{[0-9a-f-]+\}\\') { $Matches[0] }
}

function Get-UnusedLetter {
    $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) })
    foreach ($candidate in 'W','R','V','U','T','S','Z','Y','X','Q','P') {
        if ($candidate -notin $used -and -not (Get-VolumeLink $candidate)) { return $candidate }
    }
    throw '복구 파티션에 임시로 사용할 드라이브 문자가 없습니다.'
}

function Set-VolumeLink([string]$Drive, [string]$VolumePath) {
    if (-not $VolumePath -or (Get-VolumeLink $Drive)) { throw '복구 파티션에 임시 드라이브 문자를 할당할 수 없습니다.' }
    Invoke-WindowsTool 'mountvol' @(($Drive + ':'), $VolumePath) | Out-Null
    if ((Get-VolumeLink $Drive) -ne $VolumePath) { throw '임시 볼륨 연결을 확인할 수 없습니다.' }
}

function Clear-VolumeLink([string]$Drive, [string]$VolumePath) {
    $current = Get-VolumeLink $Drive
    if (-not $current) { return }
    if ($current -ne $VolumePath) { throw '임시 드라이브 문자의 대상이 바뀌었습니다.' }
    Invoke-WindowsTool 'mountvol' @(($Drive + ':'), '/D') | Out-Null
    if (Get-VolumeLink $Drive) { throw '임시 드라이브 문자를 제거하지 못했습니다.' }
}

function Copy-Recovery([string]$From, [string]$To, [string]$CopyMode) {
    $output = & (Join-Path $env:windir 'System32\robocopy.exe') ($From.TrimEnd('\') + '\.') ($To.TrimEnd('\') + '\.') /E /B $CopyMode /DCOPY:DAT /XJ /R:1 /W:1 /XD 'System Volume Information' '$RECYCLE.BIN' /NFL /NDL /NJH /NP | Out-String
    if ($LASTEXITCODE -ge 8) { throw "복구 파일 복사 오류 $LASTEXITCODE $($output.Trim())" }
}

function Assert-RecoveryTree([string]$VolumePath) {
    $folders = New-Object 'System.Collections.Generic.Stack[string]'
    foreach ($entry in Get-ChildItem -LiteralPath $VolumePath -Force) {
        if ($entry.Name -in 'System Volume Information', '$RECYCLE.BIN') { continue }
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '복구 파티션에 이동할 수 없는 링크가 있습니다.' }
        if ($entry.PSIsContainer) { $folders.Push($entry.FullName) }
    }
    while ($folders.Count -gt 0) {
        foreach ($entry in Get-ChildItem -LiteralPath ($folders.Pop()) -Force) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '복구 파티션에 이동할 수 없는 링크가 있습니다.' }
            if ($entry.PSIsContainer) { $folders.Push($entry.FullName) }
        }
    }
}

try {
    if ($Operation -notin 'Extend','Shrink','Move') { throw '지원하지 않는 디스크 작업입니다.' }
    $mutex = New-Object Threading.Mutex($false, 'Global\CDriveExtend.Worker')
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw '다른 C: 확장 작업이 진행 중입니다.' }
    $plan = New-Plan
    if ($Mode -eq 'Analyze') { Send-Result (Get-Preview $plan); exit 0 }
    if ($Mode -ne 'Apply' -or $plan.Kind -eq 'None' -or $plan.Token -ne $ExpectedToken) {
        throw '디스크 구성이 바뀌었거나 적용할 변경이 없습니다. 다시 확인해 주세요.'
    }
    $osVolume = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter = 'C:'"
    $dirty = Invoke-WindowsTool 'fsutil' @('dirty','query','C:')
    if ($osVolume.DirtyBitSet -eq $true -or
        ($null -eq $osVolume.DirtyBitSet -and $dirty -notmatch '(?i)\bnot\s+dirty\b|더티.{0,10}아닙니다|오류가 없습니다')) {
        throw 'C:의 파일 시스템 상태를 확인할 수 없습니다.'
    }
    $diskNumber = $plan.Disk.Number
    if ($plan.Kind -in 'Move','Relocate') {
        $old = $plan.Recovery
        $sourceVolume = (Get-Volume -Partition $old).Path
        if (-not $sourceVolume -or $plan.Volume.SizeRemaining -lt ($old.Size + 512MB)) { throw '복구 파티션을 백업할 공간이 부족합니다.' }
        $sourceLetter = Get-UnusedLetter
        Set-VolumeLink $sourceLetter $sourceVolume
        $source = $sourceLetter + ':\'
        Assert-RecoveryTree $source
        $letter = Get-UnusedLetter
        $jobDirectory = New-JobDirectory
        $backup = Join-Path $jobDirectory 'RecoveryBackup'
        $sourceHash = (Get-FileHash -LiteralPath ($source + $imageName) -Algorithm SHA256).Hash
        Write-Status '복구 파일을 백업하고 있습니다.'
        Copy-Recovery $source $backup '/COPY:DAT'
        if ((Get-FileHash -LiteralPath (Join-Path $backup $imageName) -Algorithm SHA256).Hash -ne $sourceHash) {
            throw '복구 이미지 백업 검증에 실패했습니다.'
        }
        Write-Status '디스크 끝에 새 복구 파티션을 만들고 있습니다.'
        $new = New-Partition -DiskNumber $diskNumber -Offset $plan.RecoveryOffset -Size $plan.RecoverySize -GptType $winREType
        if ($new.DiskNumber -ne $diskNumber -or $new.Offset -ne $plan.RecoveryOffset -or $new.Size -ne $plan.RecoverySize -or
            $new.GptType -ne $winREType -or $new.IsBoot -or $new.IsSystem -or $new.Guid -eq $old.Guid) {
            throw '새 파티션의 위치와 유형이 예상과 다릅니다.'
        }
        Start-Sleep -Seconds 2
        Format-Volume -Partition $new -FileSystem NTFS -NewFileSystemLabel 'Windows RE tools' -Confirm:$false | Out-Null
        Invoke-DiskPart @("select disk $diskNumber", "select partition $($new.PartitionNumber)", 'gpt attributes=0x8000000000000001', 'exit')
        $mountedVolume = (Get-Volume -Partition $new).Path
        Set-VolumeLink $letter $mountedVolume
        $root = $letter + ':\'
        Copy-Recovery $source $root '/COPYALL'
        if ((Get-FileHash -LiteralPath ($root + $imageName) -Algorithm SHA256).Hash -ne $sourceHash -or
            (Get-Volume -Partition $new).SizeRemaining -lt 250MB) {
            throw '새 복구 파티션에 올바른 복구 이미지나 여유 공간이 있는지 확인할 수 없습니다.'
        }
        Write-Status 'Windows 복구 환경을 새 파티션에 등록하고 있습니다.'
        $disabledRecovery = $true
        Invoke-WindowsTool 'reagentc' @('/disable') | Out-Null
        Invoke-WindowsTool 'reagentc' @('/setreimage','/path',($root + $winREFolder)) | Out-Null
        Invoke-WindowsTool 'reagentc' @('/enable') | Out-Null
        Confirm-WinRE $new
        if ((Get-FileHash -LiteralPath ($root + $imageName) -Algorithm SHA256).Hash -ne $sourceHash) {
            throw '등록된 복구 이미지가 백업과 일치하지 않습니다.'
        }
        Clear-VolumeLink $letter $mountedVolume
        $mountedVolume = $null
        Confirm-WinRE $new
        $disabledRecovery = $false
        Clear-VolumeLink $sourceLetter $sourceVolume
        $sourceVolume = $null
        $verify = Get-Partition -DiskNumber $diskNumber -PartitionNumber $old.PartitionNumber
        if ($verify.Guid -ne $old.Guid -or $verify.Offset -ne $old.Offset -or $verify.Size -ne $old.Size -or
            $verify.GptType -ne $winREType -or $verify.IsBoot -or $verify.IsSystem) {
            throw '기존 복구 파티션의 정보가 바뀌었습니다.'
        }
        Invoke-DiskPart @("select disk $diskNumber", "select partition $($old.PartitionNumber)", 'delete partition override', 'exit')
        $currentParts = @(Get-Partition -DiskNumber $diskNumber)
        $new = $currentParts | Where-Object { $_.Guid -eq $new.Guid -and $_.Offset -eq $plan.RecoveryOffset }
        if (-not $new -or ($currentParts | Where-Object Guid -eq $old.Guid)) { throw '복구 파티션 교체 결과를 확인할 수 없습니다.' }
        Confirm-WinRE $new
    }
    $osNow = Get-Partition -DriveLetter C
    if ($osNow.Guid -ne $plan.OS.Guid -or $osNow.Offset -ne $plan.OS.Offset -or $osNow.Size -ne $plan.OS.Size) {
        throw '작업 직전 C:의 정보가 바뀌었습니다.'
    }
    $requested = $osNow.Size
    if ($plan.Kind -ne 'Relocate') {
        $currentLimits = Get-PartitionSupportedSize -DriveLetter C
        if ($plan.Kind -eq 'Shrink') {
            $requested = [uint64]$RequestedMiB * 1MB
            if ($requested -lt $currentLimits.SizeMin -or $requested -ge $osNow.Size) { throw '현재 허용 범위 안에서 축소 후 용량을 입력하세요.' }
            Write-Status 'C:를 축소하고 있습니다.'
        } else {
            $requested = $currentLimits.SizeMax
            if ($requested -ne $plan.Target) { throw '확장 직전 사용할 수 있는 공간이 바뀌었습니다.' }
            Write-Status 'C:를 확장하고 있습니다.'
        }
        Resize-Partition -DriveLetter C -Size $requested -Confirm:$false
    }
    $final = Get-Partition -DriveLetter C
    $finalVolume = Get-Volume -DriveLetter C
    if ($final.Size -ne $requested -or $finalVolume.HealthStatus -ne 'Healthy') {
        throw '디스크 변경 후 결과를 확인하지 못했습니다.'
    }
    if ($plan.Kind -in 'Move','Relocate') { Confirm-WinRE $new }
    $applied = $true
    if ($jobDirectory) {
        try { Remove-JobDirectory $jobDirectory }
        catch { Write-Status "복구 파일 백업이 남았습니다. $jobDirectory" }
    }
    $finalVolume = Get-Volume -DriveLetter C
    $doneMessage = switch ($plan.Kind) {
        'Shrink' { 'C: 축소를 완료했습니다.' }
        'Relocate' { 'Windows 복구 파티션 이동을 완료했습니다.' }
        default { 'C: 확장을 완료했습니다.' }
    }
    Send-Result @{
        Disk=[string]$plan.Disk.FriendlyName; Current=[long]$finalVolume.Size; Free=[long]$finalVolume.SizeRemaining
        Target=[long]$finalVolume.Size; Minimum=[long]$finalVolume.Size; Kind='None'; Message=$doneMessage; Token=''
    }
    exit 0
} catch {
    if ($disabledRecovery) {
        try {
            $state = ([xml](Get-Content -LiteralPath $winREConfig -Raw)).WindowsRE
            if ($state.InstallState.state -ne '1') {
                if ($sourceVolume -and (Get-VolumeLink $sourceLetter) -eq $sourceVolume) {
                    if (-not (Test-Path -LiteralPath ($source + $imageName))) {
                        Copy-Item -LiteralPath (Join-Path $backup $imageName) -Destination ($source + $imageName) -Force
                    }
                    Invoke-WindowsTool 'reagentc' @('/setreimage','/path',($source + $winREFolder)) | Out-Null
                }
                Invoke-WindowsTool 'reagentc' @('/enable') | Out-Null
                Write-Status 'Windows 복구 환경을 다시 활성화했습니다.'
            }
        } catch { Write-Status "Windows 복구 환경을 다시 활성화하지 못했습니다. $($_.Exception.Message)" }
    }
    Write-Status $_.Exception.Message
    if ($jobDirectory -and -not $applied) { Write-Status "임시 복구 파일 위치: $jobDirectory" }
    exit 1
} finally {
    if ($letter -and $mountedVolume) {
        try { Clear-VolumeLink $letter $mountedVolume }
        catch { Write-Status $_.Exception.Message }
    }
    if ($sourceLetter -and $sourceVolume) {
        try { Clear-VolumeLink $sourceLetter $sourceVolume }
        catch { Write-Status $_.Exception.Message }
    }
    if ($locked) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
}
$script:encodedStorageEngine = $null

function Get-EncodedStorageEngine {
    if ($null -eq $script:encodedStorageEngine) {
        $buffer = New-Object IO.MemoryStream
        try {
            $zip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionMode]::Compress, $true)
            try {
                $engine = [Text.Encoding]::UTF8.GetBytes($storageEngine.ToString())
                $zip.Write($engine, 0, $engine.Length)
            } finally { $zip.Dispose() }
            $script:encodedStorageEngine = [Convert]::ToBase64String($buffer.ToArray())
        } finally { $buffer.Dispose() }
    }
    $script:encodedStorageEngine
}

function Start-StorageWorker([string]$Mode, [string]$Token, [string]$Action, [long]$TargetMiB) {
    if ($Mode -ne 'Analyze' -and ($Mode -ne 'Apply' -or $Token -cnotmatch '^[0-9A-F]{64}$')) {
        throw '유효한 디스크 계획이 없습니다.'
    }
    if ($Action -notin 'Extend','Shrink','Move' -or $TargetMiB -lt 0) { throw '지원하지 않는 작업입니다.' }
    $command = @'
$Mode = 'WORKER_MODE'
$ExpectedToken = 'PLAN_TOKEN'
$Operation = 'WORKER_ACTION'
$RequestedMiB = TARGET_MIB
$bytes = [Convert]::FromBase64String('GZIP_PAYLOAD')
$stream = [IO.MemoryStream]::new($bytes)
$zip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Decompress)
$reader = [IO.StreamReader]::new($zip, [Text.Encoding]::UTF8)
try { $source = $reader.ReadToEnd() } finally { $reader.Dispose() }
& ([ScriptBlock]::Create($source))
'@
    $command = $command.Replace('WORKER_MODE', $Mode).Replace('PLAN_TOKEN', $Token).Replace('WORKER_ACTION', $Action)
    $command = $command.Replace('TARGET_MIB', $TargetMiB.ToString([cultureinfo]::InvariantCulture)).Replace('GZIP_PAYLOAD', (Get-EncodedStorageEngine))
    $argument = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $windowsPowerShell
    $start.Arguments = '-NoLogo -NoProfile -NonInteractive -EncodedCommand ' + $argument
    $start.WorkingDirectory = Join-Path $windowsPath 'System32'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    $start.EnvironmentVariables['windir'] = $windowsPath
    $start.EnvironmentVariables['SystemRoot'] = $windowsPath
    $start.EnvironmentVariables['ProgramData'] = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw '디스크 검사 프로세스를 시작하지 못했습니다.' }
        [pscustomobject]@{Process=$process; Next=$process.StandardOutput.ReadLineAsync(); Error=$process.StandardError.ReadToEndAsync(); Closed=$false; Preview=$null}
    } catch {
        $process.Dispose()
        throw
    }
}

function Format-Capacity($Size) { '{0:N1} GB' -f ($Size / 1GB) }

function Get-ShrinkTarget($View) { [long][math]::Floor($View.SizeInput.Value * 1024) }

function Test-CanApply($View) {
    $preview = $View.Preview
    if (-not $preview) { return $false }
    switch ($preview.Kind) {
        'Shrink' {
            $bytes = (Get-ShrinkTarget $View) * 1MB
            return $bytes -ge $preview.Minimum -and $bytes -lt $preview.Current
        }
        'Relocate' { return $true }
        { $_ -in 'Move','Extend' } { return $preview.Target -gt $preview.Current }
    }
    $false
}

function Read-StorageOutput($Worker, [scriptblock]$OnStatus) {
    while (-not $Worker.Closed -and $Worker.Next.IsCompleted) {
        $line = $Worker.Next.GetAwaiter().GetResult()
        if ($null -eq $line) { $Worker.Closed = $true; break }
        if ($line.StartsWith('RESULT ')) { $Worker.Preview = $line.Substring(7) | ConvertFrom-Json }
        elseif ($line.Trim()) { & $OnStatus $line }
        $Worker.Next = $Worker.Process.StandardOutput.ReadLineAsync()
    }
    $Worker.Closed -and $Worker.Error.IsCompleted -and $Worker.Process.HasExited
}

function Get-StoragePreview([string]$Action) {
    $worker = Start-StorageWorker 'Analyze' '' $Action 0
    $messages = New-Object 'System.Collections.Generic.List[string]'
    try {
        while (-not (Read-StorageOutput $worker { param($line) $messages.Add($line) })) { Start-Sleep -Milliseconds 50 }
        if ($worker.Process.ExitCode -ne 0 -or -not $worker.Preview) {
            throw (($messages -join [Environment]::NewLine) + $worker.Error.GetAwaiter().GetResult())
        }
        $worker.Preview
    } finally { $worker.Process.Dispose() }
}

function New-TextLabel($Text, $ForeColor, $Margin) {
    $label = New-Object Windows.Forms.Label
    $label.Text = $Text
    $label.AutoSize = $true
    $label.ForeColor = $ForeColor
    $label.Margin = $Margin
    $label
}

function New-StorageWindow {
    $ink = [Drawing.SystemColors]::ControlText
    $muted = [Drawing.SystemColors]::ControlText
    $font = New-Object Drawing.Font('Malgun Gothic', 9.5)
    $form = New-Object Windows.Forms.Form
    $form.Text = '파티션 도구'
    $form.Font = $font
    $form.ForeColor = $ink
    $form.StartPosition = 'CenterScreen'
    $form.AutoScaleMode = 'Dpi'
    $form.ClientSize = New-Object Drawing.Size(620, 398)
    $form.MinimumSize = New-Object Drawing.Size(560, 400)

    $layout = New-Object Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'
    $layout.Padding = New-Object Windows.Forms.Padding(22,17,22,14)
    $layout.ColumnCount = 1
    $layout.RowCount = 8
    [void]$layout.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
    foreach ($row in 0..7) {
        $rowStyle = if ($row -eq 6) { New-Object Windows.Forms.RowStyle('Percent',100) } else { New-Object Windows.Forms.RowStyle('AutoSize') }
        [void]$layout.RowStyles.Add($rowStyle)
    }
    $form.Controls.Add($layout)

    $heading = New-TextLabel '파티션 도구' $ink (New-Object Windows.Forms.Padding(0,0,0,3))
    $heading.Font = New-Object Drawing.Font($font.FontFamily, 21, [Drawing.FontStyle]::Bold)
    $layout.Controls.Add($heading,0,0)
    $model = New-TextLabel '시스템 디스크를 확인하고 있습니다.' $muted (New-Object Windows.Forms.Padding(1,0,0,16))
    $layout.Controls.Add($model,0,1)

    $options = New-Object Windows.Forms.FlowLayoutPanel
    $options.Dock = 'Fill'
    $options.AutoSize = $true
    $options.WrapContents = $false
    $options.Margin = New-Object Windows.Forms.Padding(0,0,0,13)
    $options.Controls.Add((New-TextLabel '작업' $muted (New-Object Windows.Forms.Padding(0,4,7,0))))
    $mode = New-Object Windows.Forms.ComboBox
    $mode.DropDownStyle = 'DropDownList'
    $mode.Width = 167
    $mode.AccessibleName = '작업'
    $mode.Items.AddRange([object[]]@('C: 확장','C: 축소','복구 파티션 이동'))
    $mode.SelectedIndex = 0
    $options.Controls.Add($mode)
    $sizeLabel = New-TextLabel '축소 후 용량 (GB)' $muted (New-Object Windows.Forms.Padding(16,5,7,0))
    $sizeInput = New-Object Windows.Forms.NumericUpDown
    $sizeInput.DecimalPlaces = 1
    $sizeInput.Increment = [decimal]1
    $sizeInput.Maximum = [decimal]1000000
    $sizeInput.Width = 100
    $sizeInput.AccessibleName = '축소 후 용량 (GB)'
    $sizeInput.Visible = $false
    $sizeLabel.Visible = $false
    $options.Controls.Add($sizeLabel)
    $options.Controls.Add($sizeInput)
    $layout.Controls.Add($options,0,2)

    $cards = New-Object Windows.Forms.TableLayoutPanel
    $cards.ColumnCount = 3
    $cards.RowCount = 1
    $cards.AutoSize = $true
    $cards.Dock = 'Fill'
    $cards.Margin = New-Object Windows.Forms.Padding(0,0,0,12)
    $metricValues = @()
    $labels = @('현재 C: 용량','작업 후 C: 용량','현재 여유 공간')
    foreach ($index in 0..2) {
        [void]$cards.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',33.333)))
        $card = New-Object Windows.Forms.TableLayoutPanel
        $card.AutoSize = $true
        $card.Dock = 'Fill'
        $card.ColumnCount = 1
        $card.RowCount = 2
        $card.Padding = New-Object Windows.Forms.Padding(0,3,7,5)
        $card.Margin = if ($index -lt 2) { New-Object Windows.Forms.Padding(0,0,9,0) } else { New-Object Windows.Forms.Padding(0) }
        [void]$card.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
        $card.Controls.Add((New-TextLabel $labels[$index] $muted (New-Object Windows.Forms.Padding(0,0,0,4))),0,0)
        $value = New-TextLabel '–' $ink (New-Object Windows.Forms.Padding(0))
        $value.Font = New-Object Drawing.Font($font.FontFamily, 17, [Drawing.FontStyle]::Bold)
        $metricValues += $value
        $card.Controls.Add($value,0,1)
        $cards.Controls.Add($card,$index,0)
    }
    $layout.Controls.Add($cards,0,3)

    $status = New-TextLabel '디스크 상태 확인 중' $ink (New-Object Windows.Forms.Padding(0,0,0,13))
    $status.MinimumSize = New-Object Drawing.Size(0,30)
    $status.MaximumSize = New-Object Drawing.Size(540,0)
    $status.Dock = 'Fill'
    $layout.Controls.Add($status,0,4)
    $layout.Controls.Add((New-TextLabel '작업 세부 정보' $muted (New-Object Windows.Forms.Padding(0,0,0,5))),0,5)
    $details = New-Object Windows.Forms.TextBox
    $details.Dock = 'Fill'
    $details.Multiline = $true
    $details.ReadOnly = $true
    $details.ScrollBars = 'Vertical'
    $details.BackColor = [Drawing.SystemColors]::Window
    $details.Margin = New-Object Windows.Forms.Padding(0)
    $details.BorderStyle = 'FixedSingle'
    $layout.Controls.Add($details,0,6)

    $buttons = New-Object Windows.Forms.FlowLayoutPanel
    $buttons.FlowDirection = 'RightToLeft'
    $buttons.WrapContents = $false
    $buttons.Dock = 'Fill'
    $buttons.AutoSize = $true
    $buttons.Margin = New-Object Windows.Forms.Padding(0,13,0,0)
    $apply = New-Object Windows.Forms.Button
    $refresh = New-Object Windows.Forms.Button
    $apply.Text = 'C: 확장'
    $refresh.Text = '다시 확인'
    $apply.Enabled = $false
    foreach ($button in @($apply,$refresh)) {
        $button.FlatStyle = 'System'
        $button.Size = New-Object Drawing.Size(118,32)
        $button.Margin = New-Object Windows.Forms.Padding(9,0,0,0)
        $button.AccessibleName = $button.Text
    }
    $buttons.Controls.Add($apply)
    $buttons.Controls.Add($refresh)
    $layout.Controls.Add($buttons,0,7)
    [pscustomobject]@{Form=$form; Model=$model; Values=$metricValues; Status=$status; Details=$details; Apply=$apply; Refresh=$refresh;
        Mode=$mode; SizeLabel=$sizeLabel; SizeInput=$sizeInput; Preview=$null; Worker=$null}
}

function Set-StoragePreview($View, $Preview) {
    $View.Preview = $Preview
    $View.Model.Text = $Preview.Disk + '  ·  Windows 시스템 드라이브'
    $View.Values[0].Text = Format-Capacity $Preview.Current
    $View.Values[1].Text = Format-Capacity $Preview.Target
    $View.Values[2].Text = Format-Capacity $Preview.Free
    $View.Status.Text = $Preview.Message
    if ($Preview.Kind -eq 'Shrink') {
        $minimum = [decimal]([math]::Ceiling(($Preview.Minimum + 1MB) / 1GB * 10) / 10)
        $maximum = [decimal]([math]::Floor(($Preview.Current - 1MB) / 1GB * 10) / 10)
        if ($maximum -ge $minimum) {
            $View.SizeInput.Minimum = 0
            $View.SizeInput.Maximum = $maximum
            $View.SizeInput.Minimum = $minimum
            $View.SizeInput.Value = [math]::Max($minimum, ($maximum - [decimal]0.1))
            $View.SizeLabel.Visible = $true
            $View.SizeInput.Visible = $true
            $View.Values[1].Text = Format-Capacity ((Get-ShrinkTarget $View) * 1MB)
            $View.Status.Text = $Preview.Message + ' 최소 ' + ($minimum.ToString('N1')) + ' GB입니다.'
        } else { $View.Status.Text = '0.1 GB 단위로 축소할 수 있는 공간이 부족합니다.' }
    }
    $View.Apply.Enabled = (Test-CanApply $View) -and ($Preview.Kind -ne 'Shrink' -or $View.SizeInput.Visible)
    if (-not $View.Apply.Enabled -and -not $View.Details.Text) {
        $View.Details.Text = '디스크 상태 확인 완료.'
    }
}

function Invoke-StorageWindow {
    [Windows.Forms.Application]::EnableVisualStyles()
    $script:uiView = New-StorageWindow
    $script:uiTimer = New-Object Windows.Forms.Timer
    $script:uiTimer.Interval = 120
    $script:uiTimer.add_Tick({
        $view = $script:uiView
        $worker = $view.Worker
        if (-not $worker) { return }
        try {
            $finished = Read-StorageOutput $worker { param($line) $script:uiView.Details.AppendText($line + [Environment]::NewLine) }
            if (-not $finished) { return }
            if ($worker.Process.ExitCode -ne 0 -or -not $worker.Preview) {
                if (-not $view.Details.Text) { $view.Details.Text = $worker.Error.GetAwaiter().GetResult() }
                throw '디스크 작업이 중단됐습니다.'
            }
            Set-StoragePreview $view $worker.Preview
        } catch {
            $view.Preview = $null
            $view.Apply.Enabled = $false
            $view.Status.Text = '작업이 중단됐습니다. 세부 정보를 확인해 주세요.'
            $view.Details.AppendText($_.Exception.Message + [Environment]::NewLine)
        }
        $script:uiTimer.Stop()
        $worker.Process.Dispose()
        $view.Worker = $null
        $view.Refresh.Enabled = $true
        $view.Mode.Enabled = $true
        $view.SizeInput.Enabled = $true
    })
    $script:uiView.Form.add_Shown({ Start-WindowWork 'Analyze' '' })
    $script:uiView.Refresh.add_Click({ Start-WindowWork 'Analyze' '' })
    $script:uiView.Mode.add_SelectedIndexChanged({ Start-WindowWork 'Analyze' '' })
    $script:uiView.SizeInput.add_ValueChanged({
        $view = $script:uiView
        if ($view.Preview -and $view.Preview.Kind -eq 'Shrink' -and -not $view.Worker) {
            $view.Values[1].Text = Format-Capacity ((Get-ShrinkTarget $view) * 1MB)
            $view.Apply.Enabled = Test-CanApply $view
        }
    })
    $script:uiView.Apply.add_Click({
        $view = $script:uiView
        $preview = $view.Preview
        if (-not (Test-CanApply $view)) { return }
        $requested = 0
        $message = switch ($preview.Kind) {
            'Shrink' { $requested = Get-ShrinkTarget $view; 'C:를 ' + (Format-Capacity ($requested * 1MB)) + '로 축소합니다.' }
            'Relocate' { 'Windows 복구 파티션을 디스크 끝으로 옮깁니다.' }
            default { 'C:를 ' + (Format-Capacity $preview.Target) + '까지 확장합니다.' }
        }
        if ($preview.Kind -in 'Move','Relocate') { $message += [Environment]::NewLine + [Environment]::NewLine + '복구 파일을 백업하고 새 복구 파티션을 등록한 뒤, 이전 복구 파티션을 제거합니다.' }
        $message += [Environment]::NewLine + [Environment]::NewLine + '계속하시겠습니까?'
        $answer = [Windows.Forms.MessageBox]::Show($view.Form, $message, '파티션 작업 확인', 'YesNo', 'Warning', 'Button2')
        if ($answer -eq [Windows.Forms.DialogResult]::Yes) { Start-WindowWork 'Apply' $preview.Token $requested }
    })
    $script:uiView.Form.add_FormClosing({ param($sender, $e) if ($script:uiView.Worker) { $e.Cancel = $true } })
    try { [Windows.Forms.Application]::Run($script:uiView.Form) }
    finally { $script:uiTimer.Dispose(); $script:uiView.Form.Dispose() }
}

function Start-WindowWork([string]$Mode, [string]$PlanToken, [long]$TargetMiB = 0) {
    $view = $script:uiView
    if ($view.Worker) { return }
    $view.Preview = $null
    $view.Mode.Enabled = $false
    $view.SizeInput.Enabled = $false
    $view.SizeLabel.Visible = $false
    $view.SizeInput.Visible = $false
    $view.Apply.Enabled = $false
    $view.Refresh.Enabled = $false
    $view.Apply.Text = @('C: 확장','C: 축소','복구 파티션 이동')[$view.Mode.SelectedIndex]
    $view.Apply.AccessibleName = $view.Apply.Text
    $view.Details.Clear()
    $view.Status.Text = if ($Mode -eq 'Apply') { '디스크 작업을 준비하고 있습니다.' } else { '디스크 상태 확인 중' }
    try {
        $action = @('Extend','Shrink','Move')[$view.Mode.SelectedIndex]
        $view.Worker = Start-StorageWorker $Mode $PlanToken $action $TargetMiB
        $script:uiTimer.Start()
    } catch {
        $view.Status.Text = '작업을 시작할 수 없습니다.'
        $view.Details.AppendText($_.Exception.Message + [Environment]::NewLine)
        $view.Mode.Enabled = $true
        $view.Refresh.Enabled = $true
    }
}

# Launcher entry point
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if ($InspectOnly) { throw '디스크 검사에는 관리자 권한이 필요합니다.' }
    try {
        Start-Process -FilePath $windowsPowerShell -Verb RunAs -WindowStyle Hidden -ArgumentList @(
            '-NoProfile','-STA','-ExecutionPolicy','RemoteSigned','-File',('"' + $PSCommandPath + '"')
        )
    } catch {
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show('관리자 승인을 받아야 디스크 상태를 확인할 수 있습니다.', '파티션 도구', 'OK', 'Information')
    }
    return
}
if ($InspectOnly) { Get-StoragePreview $Operation | ConvertTo-Json -Compress; return }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Invoke-StorageWindow
