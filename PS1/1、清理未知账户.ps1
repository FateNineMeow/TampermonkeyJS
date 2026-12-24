<#
.SYNOPSIS
    清理指定路径下“当前无法解析为账户名”的目标 SID（S-1-5-21-*、S-1-4-*）的 NTFS 权限条目。
.DESCRIPTION
    脚本启动时，会先在控制台显示用途、执行流程、注意事项和用法示例，然后再开始检查与执行。
    若当前不是以管理员身份运行，脚本会自动请求 UAC 提权，并在新的管理员窗口中重新启动；
    原非管理员实例在成功启动新实例后退出。提权时会保留原始参数和工作目录。
    扫描、备份和清理阶段会显示百分比进度（每 5% 一档：0%、5%、10%……100%）；
    结束时输出完成统计（成功、无需改动、跳过、失败及耗时）。

    分两阶段执行：
    阶段 1/2：只读扫描（包含目标目录本身及其全部后代），列出匹配到的 SID、受影响条目数和示例路径。
    阶段 2/2：输入完整的 "yes"（区分大小写）后才会修改；会先把原始权限备份到 ACL-Backups。

    安全规则：
    - 只移除目标 SID 的 Allow/Deny 权限条目，不修改其他账户的权限。
    - 如果目标条目是从上级继承来的，先在当前对象上把“全部继承权限”原样复制为显式权限，
      然后再只删除目标 SID。不会再像旧版那样用 SetAccessRuleProtection($true, $false) 丢弃其他账户的权限。
    - 如果移除后对象没有任何 Allow 条目，则跳过该对象并报告，避免留下无法访问的文件。
    - 目标目录本身也会被扫描；旧版漏掉了它。
    - 确认执行后，如果对象已被删除或移动，会提示并跳过该项，继续处理其他对象。

    默认只处理无法解析为账户名的 S-1-5-21-* 与 S-1-4-* SID。
    其中 S-1-4-* 属于非唯一授权机构（Non-unique Authority），可能是应用程序、服务或外部介质带入的 SID，
    并不等同于普通本地用户；同样要核对扫描结果并保留备份。
    使用 -IncludeKnownAccounts 会处理所有上述前缀的 SID（包括当前用户、Administrator 等可解析账户），非常危险。

    注意：“无法解析”可能是账户已删除，也可能是域控制器暂时不可达；请先看清扫描结果并保留备份。
.PARAMETER TargetPath
    要清理的根文件夹路径。未通过参数指定或路径无效时，会交互式提示输入；建议只指定确需处理的小范围目录。
.PARAMETER IncludeKnownAccounts
    默认只清理未知账户。加此开关后会一并移除可解析为正常账户名的 S-1-5-21-*、S-1-4-* 权限，请谨慎使用。
.PARAMETER BackupDirectory
    权限备份目录，默认是脚本所在目录下的 ACL-Backups。
#>

[CmdletBinding()]
param(
    [string]$TargetPath ,
    [switch]$IncludeKnownAccounts,
    [string]$BackupDirectory
)

# ---------- 运行前说明 ----------
Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  NTFS 未知 SID 权限清理工具 - 运行前说明" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "【脚本用途】" -ForegroundColor Yellow
Write-Host "  查找并清理目标目录及其所有子项中，以 S-1-5-21- 或 S-1-4- 开头、当前无法解析为账户名的 Windows SID 权限条目。"
Write-Host ""
Write-Host "【执行流程】" -ForegroundColor Yellow
Write-Host "  0. 管理员检查：若当前不是管理员，会弹出 UAC 提权并在新窗口自动重新启动本脚本。"
Write-Host "  1. 只读扫描：列出命中的 SID、受影响对象数量和示例路径，不修改任何权限。"
Write-Host "  2. 人工确认：必须输入完整的半角小写 yes 才会继续，其他输入直接取消。"
Write-Host "  3. 先备份后修改：把待处理对象当前权限备份到 ACL-Backups，再只删除命中的 SID 条目。"
Write-Host "  4. 遇到对象已不存在、或清理后没有任何允许访问规则时，会提示并跳过该项。"
Write-Host "  5. 各批量阶段显示百分比进度（每 5% 一档）；结束后显示完成统计和耗时。"
Write-Host ""
Write-Host "【注意事项】" -ForegroundColor Red
Write-Host "  * 提权时会弹出 UAC 确认窗口，请选择「是」；若取消，脚本不会继续执行。"
Write-Host "  * 脚本只修改 NTFS 权限，不改文件内容或所有者；权限变更仍需谨慎，建议先建立系统还原点。"
Write-Host "  * 「无法解析」可能是账户已删除，也可能是域控制器暂时不可达；请逐项核对扫描结果，不要盲目确认。"
Write-Host "  * 请只指定确需处理的具体文件夹（例如 D:\Soft\System\Ditto），不要对整个磁盘或系统目录运行。"
Write-Host "  * 为删除从上级继承来的 SID，受影响对象会停止继承上级权限，并把原继承权限转为显式；以后修改上级权限不会自动作用于这些对象。"
Write-Host "  * S-1-4-* 是非唯一授权机构的 SID，可能是应用或外部介质带入的标识，不等于普通本地用户；请确认后再清理。"
Write-Host "  * -IncludeKnownAccounts 会把当前用户、管理员等所有可解析的上述前缀账户也作为清理目标，风险极高，非必要勿用。"
Write-Host "  * 备份位于脚本目录的 ACL-Backups（或 -BackupDirectory 指定位置）；备份不是自动回滚按钮，请保留原脚本和备份文件。"
Write-Host ""
Write-Host "用法示例：" -ForegroundColor Green
Write-Host "  .\1、清理未知账户.ps1 -TargetPath 'D:\Soft\System\Ditto'"
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

# ---------- 管理员检查与自动提权 ----------
$isAdministrator = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdministrator) {
    Write-Host "当前不是以管理员身份运行，正在请求管理员权限并重新启动..." -ForegroundColor Yellow

    # 提权后的新进程仍不是管理员时不再递归重启，避免无限弹出 UAC。
    if ($env:SID_CLEANUP_ELEVATED_LAUNCH -eq '1') {
        Write-Error "已尝试以管理员身份重新启动，但当前进程仍没有管理员权限。请关闭本窗口，右键 PowerShell 选择「以管理员身份运行」后再执行脚本。"
        exit 1
    }

    # 只转发本脚本声明的参数，并正确转义单引号；Switch 参数仅在为 true 时转发。
    $elevatedParameters = @()
    foreach ($name in @('TargetPath', 'IncludeKnownAccounts', 'BackupDirectory')) {
        if (-not $PSBoundParameters.ContainsKey($name)) { continue }
        if ($name -eq 'IncludeKnownAccounts') {
            if ($PSBoundParameters[$name].IsPresent) {
                $elevatedParameters += '-IncludeKnownAccounts'
            }
            continue
        }
        $escapedValue = ([string]$PSBoundParameters[$name]).Replace("'", "''")
        $elevatedParameters += ('-' + $name + " '" + $escapedValue + "'")
    }

    # 用 EncodedCommand 传递重新启动命令，避免路径中的空格、中文、单引号或末尾反斜杠破坏引号。
    $escapedScriptPath = $PSCommandPath.Replace("'", "''")
    $elevatedCommand = "`$env:SID_CLEANUP_ELEVATED_LAUNCH = '1'; "
    if ($PWD.Provider.Name -eq 'FileSystem') {
        $escapedWorkingDirectory = $PWD.ProviderPath.Replace("'", "''")
        $elevatedCommand += "Set-Location -LiteralPath '$escapedWorkingDirectory'; "
    }
    $elevatedCommand += "& '$escapedScriptPath'"
    if ($elevatedParameters.Count -gt 0) {
        $elevatedCommand += ' ' + ($elevatedParameters -join ' ')
    }

    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($elevatedCommand))

    # 使用当前 PowerShell 版本对应的控制台程序（Windows PowerShell 或 PowerShell 7）；
    # 即使在 PowerShell ISE 中运行，也会启动 powershell.exe 而不是 powershell_ise.exe。
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $powerShellExe = Join-Path -Path $PSHOME -ChildPath 'pwsh.exe'
    } else {
        $powerShellExe = Join-Path -Path $PSHOME -ChildPath 'powershell.exe'
    }
    if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) {
        $powerShellExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    }

    try {
        Start-Process -FilePath $powerShellExe -ArgumentList ("-NoProfile -ExecutionPolicy Bypass -EncodedCommand " + $encodedCommand) -Verb RunAs -ErrorAction Stop
    } catch {
        Write-Error "请求管理员权限失败或已取消：$($_.Exception.Message)"
        Write-Host "脚本未继续执行。请重试，或手动右键 PowerShell 选择「以管理员身份运行」。" -ForegroundColor Yellow
        exit 1
    }

    Write-Host "已启动管理员实例，当前非管理员实例即将退出。" -ForegroundColor Green
    exit 0
}

# ---------- 获取并验证目标文件夹 ----------
if ($null -eq $TargetPath) { $TargetPath = "" }
$TargetPath = $TargetPath.Trim().Trim('"')
while (-not $TargetPath -or -not (Test-Path -LiteralPath $TargetPath -PathType Container)) {
    if ($TargetPath) { Write-Warning "路径不存在或不是文件夹: $TargetPath" }
    $TargetPath = (Read-Host "请输入要清理的文件夹路径（例如 D:\Soft\System\Ditto）").Trim().Trim('"')
}

try {
    $TargetPath = (Resolve-Path -LiteralPath $TargetPath -ErrorAction Stop).Path
} catch {
    Write-Error "无法解析路径: $($_.Exception.Message)"
    exit 1
}

if ([string]::IsNullOrWhiteSpace($BackupDirectory)) {
    $BackupDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'ACL-Backups'
}

# ---------- SID 判定辅助函数 ----------
$script:sidCache = @{}

function Get-RuleSid {
    param($IdentityReference)
    try {
        if ($IdentityReference -is [System.Security.Principal.SecurityIdentifier]) {
            return $IdentityReference.Value
        }
        return $IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
    } catch {
        return $IdentityReference.Value
    }
}

function Test-IsTargetSid {
    param([string]$Sid)
    if ([string]::IsNullOrWhiteSpace($Sid)) { return $false }
    if ($Sid -notlike "S-1-5-21-*" -and $Sid -notlike "S-1-4-*") { return $false }
    if ($IncludeKnownAccounts) { return $true }

    if ($script:sidCache.ContainsKey($Sid)) { return $script:sidCache[$Sid] }

    $isTarget = $false
    try {
        $sidObj = New-Object System.Security.Principal.SecurityIdentifier($Sid)
        $null = $sidObj.Translate([System.Security.Principal.NTAccount])
        $isTarget = $false   # 能解析为账户名 → 不是未知账户
    } catch {
        $isTarget = $true    # 无法解析 → 属于未知账户
    }

    $script:sidCache[$Sid] = $isTarget
    return $isTarget
}

function Set-FileSystemAcl {
    param(
        [Parameter(Mandatory = $true)][string]$LiteralPath,
        [Parameter(Mandatory = $true)][System.Security.AccessControl.FileSystemSecurity]$Acl
    )
    $item = Get-Item -LiteralPath $LiteralPath -Force -ErrorAction Stop

    # 不用 PowerShell 的 Set-Acl：在移除一个“无法解析为账户名”的 SID 规则后，
    # Windows PowerShell 的 Set-Acl 可能误报 SeSecurityPrivilege 并拒绝写回。
    # 直接调用 .NET 的 FileSystemSecurity 写入接口可以正确写回 DACL。
    if ($PSVersionTable.PSVersion.Major -le 5) {
        if ($item -is [System.IO.DirectoryInfo]) {
            $item.SetAccessControl([System.Security.AccessControl.DirectorySecurity]$Acl)
        } else {
            $item.SetAccessControl([System.Security.AccessControl.FileSecurity]$Acl)
        }
    } else {
        if ($item -is [System.IO.DirectoryInfo]) {
            [System.IO.FileSystemAclExtensions]::SetAccessControl($item, [System.Security.AccessControl.DirectorySecurity]$Acl)
        } else {
            [System.IO.FileSystemAclExtensions]::SetAccessControl($item, [System.Security.AccessControl.FileSecurity]$Acl)
        }
    }
}

function Test-IsPathMissingError {
    param($ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($null -ne $exception) {
        if ($exception -is [System.IO.FileNotFoundException] -or
            $exception -is [System.IO.DirectoryNotFoundException] -or
            $exception -is [System.Management.Automation.ItemNotFoundException]) {
            return $true
        }
        $exception = $exception.InnerException
    }

    return ($ErrorRecord.CategoryInfo.Category -eq [System.Management.Automation.ErrorCategory]::ObjectNotFound)
}

$script:progressStates = @{}
function Show-ConsoleProgress {
    param(
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][int]$Completed,
        [Parameter(Mandatory = $true)][int]$Total
    )

    if ($Total -lt 0) { $Total = 0 }
    if ($Completed -lt 0) { $Completed = 0 }
    if ($Completed -gt $Total) { $Completed = $Total }

    # 百分比按 5% 一档显示：0%、5%、10%……100%；括号中的完成数量仍为实际值。
    $percent = if ($Total -eq 0) { 100 } else { [int]([Math]::Floor(($Completed * 100.0) / $Total / 5.0) * 5) }
    if (-not $script:progressStates.ContainsKey($Label)) {
        $script:progressStates[$Label] = @{ Percent = -1 }
    }
    $state = $script:progressStates[$Label]

    # 同一档百分比不重复输出；每个进度各占一行，便于控制台查看和日志留存。
    if ($state.Percent -eq $percent -and $Completed -ne $Total) { return }
    $state.Percent = $percent

    $text = '{0}: {1,3}% ({2}/{3})' -f $Label, $percent, $Completed, $Total
    Write-Host $text -ForegroundColor Cyan
    if ($Completed -ge $Total) {
        $script:progressStates.Remove($Label)
    }
}

function Format-PercentText {
    param([int]$Part, [int]$Total)
    if ($Total -le 0) { return '--' }
    return ('{0:0.0}%' -f (($Part * 100.0) / $Total))
}

# ---------- 扫描模式提示 ----------
$modeText = if ($IncludeKnownAccounts) {
    "全部目标前缀（S-1-5-21-*、S-1-4-*，含可解析的已知账户）"
} else {
    "仅未知账户（默认，目标前缀 S-1-5-21-*、S-1-4-*，跳过可解析为账户名的 SID）"
}

Write-Host "`n目标路径: $TargetPath" -ForegroundColor Cyan
Write-Host "扫描模式: $modeText" -ForegroundColor Cyan
if ($IncludeKnownAccounts) {
    Write-Warning "已启用 -IncludeKnownAccounts：将同时移除 S-1-5-21-* 与 S-1-4-* 权限（包括可解析的当前用户、Administrator 等），请确认这是你预期的操作！"
}

# ============================================================
# 阶段 1/2：只读扫描
# ============================================================
Write-Host "`n=== 阶段 1/2：只读扫描（不会修改任何权限）===" -ForegroundColor Cyan

$sidStats      = @{}   # SID -> 受影响条目数
$samplePaths   = @{}   # SID -> 示例路径列表（最多 3 条）
$plan          = New-Object System.Collections.Generic.List[object]  # 待处理对象
$totalItems    = 0
$affectedPaths = 0
$scanErrors    = @()

# 旧版只用 Get-ChildItem，漏掉了根目录本身。这里把根目录也加入只读扫描。
$items = New-Object System.Collections.Generic.List[System.IO.FileSystemInfo]
$rootItem = Get-Item -LiteralPath $TargetPath -Force -ErrorAction Stop
[void]$items.Add($rootItem)
Get-ChildItem -LiteralPath $TargetPath -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable +scanErrors | ForEach-Object {
    [void]$items.Add($_)
}

Show-ConsoleProgress -Label '扫描进度' -Completed 0 -Total $items.Count
foreach ($item in $items) {
    Show-ConsoleProgress -Label '扫描进度' -Completed $totalItems -Total $items.Count
    $totalItems++

    try {
        $acl = Get-Acl -LiteralPath $item.FullName -ErrorAction Stop
    } catch {
        $scanErrors += "无法读取权限: $($item.FullName) - $($_.Exception.Message)"
        continue
    }
    if (-not $acl) { continue }

    $targetSidSet = New-Object System.Collections.Generic.HashSet[string]
    foreach ($rule in @($acl.Access)) {
        $ruleSid = Get-RuleSid $rule.IdentityReference
        if (Test-IsTargetSid $ruleSid) {
            $null = $targetSidSet.Add($ruleSid)
        }
    }
    if ($targetSidSet.Count -eq 0) { continue }

    $affectedPaths++
    $sidArray = @($targetSidSet)
    $plan.Add([pscustomobject]@{
        Path  = $item.FullName
        SIDs  = $sidArray
        Depth = ($item.FullName.TrimEnd('\') -split '[\\/]').Count
    })

    foreach ($s in $sidArray) {
        if (-not $sidStats.ContainsKey($s)) {
            $sidStats[$s]    = 0
            $samplePaths[$s] = New-Object System.Collections.Generic.List[string]
        }
        $sidStats[$s]++
        if ($samplePaths[$s].Count -lt 3) {
            $samplePaths[$s].Add($item.FullName)
        }
    }
}
if ($items.Count -gt 0) {
    Show-ConsoleProgress -Label '扫描进度' -Completed $totalItems -Total $items.Count
}

Write-Host "`n扫描完成：" -ForegroundColor Cyan
Write-Host "  扫描对象总数  : $totalItems"
Write-Host "  受影响对象数  : $affectedPaths"
Write-Host "  匹配到 SID 数 : $($sidStats.Count)"
if ($scanErrors.Count -gt 0) {
    Write-Warning "扫描期间出现 $($scanErrors.Count) 个错误，扫描结果可能不完整："
    $scanErrors | Select-Object -First 10 | ForEach-Object { Write-Warning "  $_" }
}

if ($sidStats.Count -eq 0) {
    Write-Host "`n未发现目标 SID，无需清理。" -ForegroundColor Green
    if ($scanErrors.Count -gt 0) { exit 1 }
    exit 0
}

Write-Host "`n匹配到的 SID 及受影响条目数（按条目数降序）：" -ForegroundColor Yellow
$sidStats.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object {
    $sid   = $_.Key
    $count = $_.Value
    Write-Host ("  {0}  ->  {1} 个条目" -f $sid, $count) -ForegroundColor Yellow
    foreach ($p in $samplePaths[$sid]) {
        Write-Host ("      示例: {0}" -f $p) -ForegroundColor DarkGray
    }
}

# ============================================================
# 阶段 2/2：确认执行
# ============================================================
Write-Host "`n=== 阶段 2/2：确认执行 ===" -ForegroundColor Cyan
Write-Host "即将检查以下 $affectedPaths 个对象：" -ForegroundColor Yellow
Write-Host "  1) 若目标 SID 是显式条目：原地移除该条目，不改变权限继承。"
Write-Host "  2) 若目标 SID 是继承条目：仅在该对象上停止继承，把当前全部继承权限原样转为显式，再只移除目标 SID。"
Write-Host "  3) 其他账户的权限不会丢失；若移除后没有 Allow 条目则跳过并报告。"
Write-Host "写入前会把原始权限描述符备份到 JSON 文件。" -ForegroundColor DarkGray

$confirm = Read-Host "`n如需继续，请输入完整的 'yes'（区分大小写，必须完整单词）；输入其他任何内容将取消"
if ($confirm -cne 'yes') {
    Write-Host "`n已取消操作，未做任何修改。" -ForegroundColor Green
    exit 0
}

# 先按层级从浅到深排列：父目录清理后，子目录中原本继承自它的目标 SID 通常会一起消失。
$pending = @($plan | Sort-Object Depth, Path)
$plannedTotal = $pending.Count
$runTimer = [System.Diagnostics.Stopwatch]::StartNew()

$processedCount      = 0
$alreadyCleanCount   = 0
$skippedCount        = 0
$skippedMissingCount = 0
$failedCount         = 0

# ---------- 修改前备份 ----------
try {
    if (-not (Test-Path -LiteralPath $BackupDirectory -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $BackupDirectory -Force -ErrorAction Stop
    }
    $backupRecords = New-Object System.Collections.Generic.List[object]
    $availableEntries = New-Object System.Collections.Generic.List[object]
    $backupDone = 0
    Show-ConsoleProgress -Label '备份进度' -Completed 0 -Total $plannedTotal
    foreach ($entry in $pending) {
        Show-ConsoleProgress -Label '备份进度' -Completed $backupDone -Total $plannedTotal
        $backupDone++
        try {
            $backupAcl = Get-Acl -LiteralPath $entry.Path -ErrorAction Stop
        } catch {
            # 确认之后、备份之前对象被删除/移动：只跳过该项，其他对象继续处理。
            if (Test-IsPathMissingError $_) {
                $skippedMissingCount++
                Write-Warning "跳过（对象已不存在或已被移动）: $($entry.Path)"
                continue
            }
            throw
        }
        $backupRecords.Add([pscustomobject]@{
            Path                     = $entry.Path
            Owner                    = $backupAcl.Owner
            Protected                = $backupAcl.AreAccessRulesProtected
            Sddl                     = $backupAcl.Sddl
            SecurityDescriptorBase64 = [Convert]::ToBase64String($backupAcl.GetSecurityDescriptorBinaryForm())
        })
        $availableEntries.Add($entry)
    }
    if ($plannedTotal -gt 0) {
        Show-ConsoleProgress -Label '备份进度' -Completed $plannedTotal -Total $plannedTotal
    }
    $pending = $availableEntries.ToArray()
    $backupFile = Join-Path $BackupDirectory ("unknown-sid-cleanup-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
    $backupJson = ConvertTo-Json -InputObject @($backupRecords.ToArray()) -Depth 5
    Set-Content -LiteralPath $backupFile -Value $backupJson -Encoding utf8 -ErrorAction Stop
} catch {
    Write-Host ""
    Write-Error "备份原始权限失败，未做任何修改：$($_.Exception.Message)"
    exit 1
}
Write-Host "`n已备份原始权限: $backupFile" -ForegroundColor Green

# ============================================================
# 执行清理（只移除目标 SID，保留其他允许/拒绝规则）
# ============================================================
Write-Host "`n开始执行清理..." -ForegroundColor Cyan

$applyTotal = $pending.Count
$applyDone = 0
Show-ConsoleProgress -Label '清理进度' -Completed 0 -Total $applyTotal
foreach ($entry in $pending) {
    Show-ConsoleProgress -Label '清理进度' -Completed $applyDone -Total $applyTotal
    $applyDone++
    try {
        $acl = Get-Acl -LiteralPath $entry.Path -ErrorAction Stop
        if (-not $acl) { throw "Get-Acl 未返回权限对象。" }

        # 重新读取当前 ACL，不能直接相信修改前的清单：上级的清理结果可能已自动继承下来。
        $targetRules = @($acl.Access | Where-Object {
            Test-IsTargetSid (Get-RuleSid $_.IdentityReference)
        })

        if ($targetRules.Count -eq 0) {
            $alreadyCleanCount++
            continue
        }

        # 安全阀：不允许把对象清成“没有任何 Allow 条目”的状态。
        $remainingAllow = @($acl.Access | Where-Object {
            $_.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow -and
            -not (Test-IsTargetSid (Get-RuleSid $_.IdentityReference))
        })
        if ($remainingAllow.Count -eq 0) {
            $skippedCount++
            Write-Warning "跳过（移除目标 SID 后将没有任何 Allow 权限，请先为可信账户授予访问权）: $($entry.Path)"
            continue
        }

        # 关键修复：preserveInheritance 必须为 $true，让 Windows 把继承来的全部权限
        # 复制为显式权限，随后只删目标 SID，其他账户的权限一条都不丢。
        #
        # 注意：内存中的 FileSecurity 在 SetAccessRuleProtection($true, $true) 后仍会把
        # 原规则标记为 inherited；必须先写回一次，再重新读取，才能按显式规则精确删除。
        # 这一步不会删除目标 SID，也不会删除任何其他权限；即使后续步骤失败，对象仍可访问。
        if (@($targetRules | Where-Object { $_.IsInherited }).Count -gt 0) {
            $acl.SetAccessRuleProtection($true, $true)
            Set-FileSystemAcl -LiteralPath $entry.Path -Acl $acl

            $acl = Get-Acl -LiteralPath $entry.Path -ErrorAction Stop
            $targetRules = @($acl.Access | Where-Object {
                Test-IsTargetSid (Get-RuleSid $_.IdentityReference)
            })
            if ($targetRules.Count -eq 0) {
                $alreadyCleanCount++
                continue
            }
        }

        foreach ($rule in $targetRules) {
            $acl.RemoveAccessRuleSpecific($rule)
        }

        $leftTarget = @($acl.Access | Where-Object {
            Test-IsTargetSid (Get-RuleSid $_.IdentityReference)
        })
        if ($leftTarget.Count -gt 0) {
            throw "内部校验失败：移除后仍存在目标 SID 规则。"
        }

        Set-FileSystemAcl -LiteralPath $entry.Path -Acl $acl

        $verifiedAcl = Get-Acl -LiteralPath $entry.Path -ErrorAction Stop
        $leftAfterWrite = @($verifiedAcl.Access | Where-Object {
            Test-IsTargetSid (Get-RuleSid $_.IdentityReference)
        })
        if ($leftAfterWrite.Count -gt 0) {
            throw "写回后仍检测到目标 SID 规则。"
        }

        Write-Host "✅ 已清理: $($entry.Path)  [SID: $($entry.SIDs -join ', ')]" -ForegroundColor Green
        $processedCount++
    } catch {
        # 备份后、写回前对象被删除/移动：正常提示并跳过，不计为失败，也不抛异常。
        if (Test-IsPathMissingError $_) {
            $skippedMissingCount++
            Write-Warning "跳过（对象已不存在或已被移动）: $($entry.Path)"
        } else {
            Write-Warning "❌ 处理失败: $($entry.Path) - $($_.Exception.Message)"
            $failedCount++
        }
    }
}
if ($applyTotal -gt 0) {
    Show-ConsoleProgress -Label '清理进度' -Completed $applyTotal -Total $applyTotal
}

$runTimer.Stop()
$successfulCount = $processedCount + $alreadyCleanCount
$handledCount = $successfulCount + $skippedCount + $skippedMissingCount + $failedCount

Write-Host "`n==================== 清理完成统计 ====================" -ForegroundColor Cyan
Write-Host ("  待处理对象总数    : {0}" -f $plannedTotal)
Write-Host ("  成功项            : {0} ({1})  [已清理 + 无需改动]" -f $successfulCount, (Format-PercentText $successfulCount $plannedTotal))
Write-Host ("    已清理          : {0} ({1})" -f $processedCount, (Format-PercentText $processedCount $plannedTotal))
Write-Host ("    无需改动        : {0} ({1})" -f $alreadyCleanCount, (Format-PercentText $alreadyCleanCount $plannedTotal))
Write-Host ("  安全跳过项数      : {0} ({1})" -f $skippedCount, (Format-PercentText $skippedCount $plannedTotal))
Write-Host ("  对象不存在跳过数  : {0} ({1})" -f $skippedMissingCount, (Format-PercentText $skippedMissingCount $plannedTotal))
Write-Host ("  失败项数          : {0} ({1})" -f $failedCount, (Format-PercentText $failedCount $plannedTotal))
Write-Host ("  已统计项合计      : {0}/{1}" -f $handledCount, $plannedTotal)
Write-Host ("  扫描错误数        : {0}" -f $scanErrors.Count)
Write-Host ("  执行耗时          : {0}" -f $runTimer.Elapsed.ToString('hh\:mm\:ss\.fff'))
Write-Host ("  原始权限备份      : {0}" -f $backupFile)

if ($failedCount -gt 0 -or $scanErrors.Count -gt 0) {
    Write-Host "  最终结果          : 失败（请检查上方失败项或扫描错误）" -ForegroundColor Red
    exit 1
}
if ($skippedMissingCount -gt 0 -or $skippedCount -gt 0) {
    Write-Host "  最终结果          : 完成（存在已跳过的对象）" -ForegroundColor Yellow
} else {
    Write-Host "  最终结果          : 成功" -ForegroundColor Green
}
exit 0
