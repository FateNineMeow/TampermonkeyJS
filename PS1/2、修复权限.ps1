<#
.SYNOPSIS
    修复指定文件夹及其子项的 NTFS 权限，使当前登录用户可以正常访问和运行其中的程序。
.DESCRIPTION
    脚本需要管理员权限：启动时若发现当前不是管理员，会自动请求 UAC 提权，并在新的管理员窗口中
    重新启动本脚本；原非管理员实例启动新实例后退出。提权时会保留原始参数和工作目录。

    旧版的问题：
    - 只对根目录执行了 /inheritance:e，子文件/子目录仍然处于“保护继承”状态，无法重新继承根目录权限。
    - 只显式授权给 Administrators 和 SYSTEM。普通双击运行使用的是经过 UAC 筛选的令牌，
      Administrators 组在该令牌中是“仅拒绝”，所以当前用户仍然打不开 Ditto.exe。
    - 对整个目录树授予带 (OI)(CI) 的规则，并忽略 icacls/takeown 的退出码和失败项。

    修复后的做法：
    1. 先把整棵目录树的原始权限备份为 JSON（脚本所在目录的 ACL-Backups）。
    2. 只在根目录操作：保留已有显式规则，补上当前登录用户、SYSTEM、Administrators 的完全控制，
       并阻止根目录继续继承上级目录里的旧账户/宽泛规则。
    3. 从浅到深重置所有子项，让它们只继承根目录的干净权限（icacls /reset）。
    4. 逐项验证：子项不能仍是受保护的 ACL，且当前用户必须有 Allow 的 FullControl。
    5. 备份、重置、验证阶段显示百分比进度（每 5% 一档：0%、5%、10%……100%），结束时输出完成统计、耗时和最终结果。
.PARAMETER Path
    要修复的根目录，默认 D:\Soft\System\Ditto。
.PARAMETER BackupDirectory
    权限备份目录，默认是脚本所在目录下的 ACL-Backups。
#>

[CmdletBinding()]
param(
    [string]$Path,
    [string]$BackupDirectory
)

$ErrorActionPreference = 'Stop'

# ---------- 管理员检查与自动提权 ----------
$isAdministrator = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdministrator) {
    Write-Host "当前不是以管理员身份运行，正在请求管理员权限并重新启动..." -ForegroundColor Yellow

    # 提权后的新进程仍不是管理员时不再递归重启，避免无限弹出 UAC。
    if ($env:ACL_REPAIR_ELEVATED_LAUNCH -eq '1') {
        Write-Error "已尝试以管理员身份重新启动，但当前进程仍没有管理员权限。请关闭本窗口，右键 PowerShell 选择「以管理员身份运行」后再执行脚本。" -ErrorAction Continue
        exit 1
    }

    # 只转发本脚本声明的参数，并正确转义单引号。
    $elevatedParameters = @()
    foreach ($name in @('Path', 'BackupDirectory')) {
        if (-not $PSBoundParameters.ContainsKey($name)) { continue }
        $escapedValue = ([string]$PSBoundParameters[$name]).Replace("'", "''")
        $elevatedParameters += ('-' + $name + " '" + $escapedValue + "'")
    }

    # 用 EncodedCommand 传递重新启动命令，避免路径中的空格、中文、单引号或末尾反斜杠破坏引号。
    $escapedScriptPath = $PSCommandPath.Replace("'", "''")
    $elevatedCommand = "`$env:ACL_REPAIR_ELEVATED_LAUNCH = '1'; "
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
        Write-Error "请求管理员权限失败或已取消：$($_.Exception.Message)" -ErrorAction Continue
        Write-Host "脚本未继续执行。请重试，或手动右键 PowerShell 选择「以管理员身份运行」。" -ForegroundColor Yellow
        exit 1
    }

    Write-Host "已启动管理员实例，当前非管理员实例即将退出。" -ForegroundColor Green
    exit 0
}

$Path = $Path.Trim().Trim('"')
while (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Container)) {
    if ($Path) { Write-Warning "路径不存在或不是文件夹: $Path" }
    $Path = (Read-Host "请输入要清理的文件夹路径（例如 D:\Soft\System\Ditto）").Trim().Trim('"')
}
try {
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "路径不存在或不是文件夹。"
    }
    $Path = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
} catch {
    Write-Error "无法解析路径: $($_.Exception.Message)"
    exit 1
}

if ([string]::IsNullOrWhiteSpace($BackupDirectory)) {
    $BackupDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'ACL-Backups'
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

function Get-AclBackupRecord {
    param([string]$LiteralPath)
    $acl = Get-Acl -LiteralPath $LiteralPath -ErrorAction Stop
    return [pscustomobject]@{
        Path                     = $LiteralPath
        Owner                    = $acl.Owner
        Protected                = $acl.AreAccessRulesProtected
        Sddl                     = $acl.Sddl
        SecurityDescriptorBase64 = [Convert]::ToBase64String($acl.GetSecurityDescriptorBinaryForm())
    }
}

# ---------- 收集目录树（含根目录） ----------
$repairTimer = [System.Diagnostics.Stopwatch]::StartNew()
Write-Host "正在收集目录树..." -ForegroundColor Cyan
try {
    $rootItem = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $children = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction Stop)
} catch {
    Write-Error "无法枚举目标目录: $($_.Exception.Message)"
    exit 1
}
$allItems = @($rootItem) + @($children | Sort-Object @{ Expression = { ($_.FullName.TrimEnd('\') -split '[\\/]').Count } }, FullName)
$totalObjects = $allItems.Count

# ---------- 修改前备份 ----------
try {
    if (-not (Test-Path -LiteralPath $BackupDirectory -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $BackupDirectory -Force -ErrorAction Stop
    }
    $records = New-Object System.Collections.Generic.List[object]
    Show-ConsoleProgress -Label '备份进度' -Completed 0 -Total $totalObjects
    for ($backupIndex = 0; $backupIndex -lt $totalObjects; $backupIndex++) {
        Show-ConsoleProgress -Label '备份进度' -Completed $backupIndex -Total $totalObjects
        $records.Add((Get-AclBackupRecord -LiteralPath $allItems[$backupIndex].FullName))
    }
    if ($totalObjects -gt 0) {
        Show-ConsoleProgress -Label '备份进度' -Completed $totalObjects -Total $totalObjects
    }
    $backupFile = Join-Path $BackupDirectory ("permission-repair-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
    $json = ConvertTo-Json -InputObject @($records.ToArray()) -Depth 5
    Set-Content -LiteralPath $backupFile -Value $json -Encoding utf8 -ErrorAction Stop
} catch {
    Write-Host ""
    Write-Error "备份原始权限失败，未做任何修改：$($_.Exception.Message)"
    exit 1
}

Write-Host "目标目录: $Path" -ForegroundColor Cyan
Write-Host "对象数量: $($allItems.Count)（1 个根目录 + $($children.Count) 个子项）"
Write-Host "原始权限备份: $backupFile" -ForegroundColor Green

# ---------- 第 1 步：在根目录建立干净、明确的权限 ----------
$currentIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$currentSid      = $currentIdentity.User

# 使用 icacls 而不是 Set-Acl：后者在权限已经正确、对象已受保护时可能报
# “SeSecurityPrivilege”错误，导致脚本无法重复运行。/grant:r 只替换指定 SID 的显式规则，
# 不会动其他账户已有的显式规则；这些规则只用在根目录这个文件夹上。
$grantSpecs = @(
    ("*{0}:(OI)(CI)F" -f $currentSid.Value)
    '*S-1-5-18:(OI)(CI)F'     # NT AUTHORITY\SYSTEM
    '*S-1-5-32-544:(OI)(CI)F' # BUILTIN\Administrators
)

try {
    foreach ($spec in $grantSpecs) {
        $output = & icacls.exe $Path /grant:r $spec 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "icacls /grant:r $spec 失败（退出码 $LASTEXITCODE）: $($output -join ' ')"
        }
    }

    # 禁用根目录的继承并移除从上级继承来的旧账户/宽泛规则；已有显式规则全部保留。
    $output = & icacls.exe $Path /inheritance:r 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "icacls /inheritance:r 失败（退出码 $LASTEXITCODE）: $($output -join ' ')"
    }
} catch {
    Write-Error "设置根目录权限失败（如果目录不属于当前用户，请以管理员身份运行）：$($_.Exception.Message)" -ErrorAction Continue
    Write-Error "已备份原始权限，可据此恢复: $backupFile" -ErrorAction Continue
    exit 1
}

$rootCheck = Get-Acl -LiteralPath $Path -ErrorAction Stop
$rootHasCurrentUser = @($rootCheck.Access | Where-Object {
    $_.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow -and
    -not $_.IsInherited -and
    $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]) -eq $currentSid -and
    ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl) -eq [System.Security.AccessControl.FileSystemRights]::FullControl
}).Count -gt 0

if (-not $rootCheck.AreAccessRulesProtected -or -not $rootHasCurrentUser) {
    Write-Error "根目录权限写回后验证失败。备份位于: $backupFile"
    exit 1
}
Write-Host "`n根目录已设置：当前用户 $($currentIdentity.Name)、SYSTEM、Administrators 均有完全控制。" -ForegroundColor Green

# ---------- 第 2 步：递归重置子项为“只继承根目录” ----------
$resetFailed = New-Object System.Collections.Generic.List[string]
$childItems = @($allItems | Select-Object -Skip 1)
$childCount = $childItems.Count
$resetDone = 0
Show-ConsoleProgress -Label '重置权限进度' -Completed 0 -Total $childCount
foreach ($item in $childItems) {
    Show-ConsoleProgress -Label '重置权限进度' -Completed $resetDone -Total $childCount
    $resetDone++
    $output = & icacls.exe $item.FullName /reset /q 2>&1
    if ($LASTEXITCODE -ne 0) {
        $resetFailed.Add("$($item.FullName) -> $($output -join ' ')")
    }
}
if ($childCount -gt 0) {
    Show-ConsoleProgress -Label '重置权限进度' -Completed $childCount -Total $childCount
}

# ---------- 第 3 步：逐项验证 ----------
$verifyFailed = New-Object System.Collections.Generic.List[string]
$verifyDone = 0
Show-ConsoleProgress -Label '验证进度' -Completed 0 -Total $childCount
foreach ($item in $childItems) {
    Show-ConsoleProgress -Label '验证进度' -Completed $verifyDone -Total $childCount
    $verifyDone++
    try {
        $childAcl = Get-Acl -LiteralPath $item.FullName -ErrorAction Stop
        $hasCurrentFullControl = @($childAcl.Access | Where-Object {
            $_.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow -and
            $_.IsInherited -and
            $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]) -eq $currentSid -and
            ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl) -eq [System.Security.AccessControl.FileSystemRights]::FullControl
        }).Count -gt 0

        if ($childAcl.AreAccessRulesProtected -or -not $hasCurrentFullControl) {
            $verifyFailed.Add("$($item.FullName) -> Protected=$($childAcl.AreAccessRulesProtected); 当前用户继承 FullControl=$hasCurrentFullControl")
        }
    } catch {
        $verifyFailed.Add("$($item.FullName) -> $($_.Exception.Message)")
    }
}
if ($childCount -gt 0) {
    Show-ConsoleProgress -Label '验证进度' -Completed $childCount -Total $childCount
}

$repairTimer.Stop()
$resetPassedCount = $childCount - $resetFailed.Count
$verifyPassedCount = $childCount - $verifyFailed.Count

Write-Host "`n==================== 修复完成统计 ====================" -ForegroundColor Cyan
Write-Host ("  目标目录                  : {0}" -f $Path)
Write-Host ("  对象总数                  : {0}（根目录 1 + 子项 {1}）" -f $totalObjects, $childCount)
Write-Host "  根目录权限设置与验证      : 成功（受保护，不再继承上级旧规则）"
Write-Host ("  原始权限备份              : 成功 {0}/{1} ({2})" -f $records.Count, $totalObjects, (Format-PercentText $records.Count $totalObjects))
Write-Host ("  子项继承重置成功          : {0}/{1} ({2})" -f $resetPassedCount, $childCount, (Format-PercentText $resetPassedCount $childCount))
Write-Host ("  子项权限验证通过          : {0}/{1} ({2})" -f $verifyPassedCount, $childCount, (Format-PercentText $verifyPassedCount $childCount))
Write-Host ("  icacls /reset 失败数      : {0}" -f $resetFailed.Count)
Write-Host ("  权限验证失败数            : {0}" -f $verifyFailed.Count)
Write-Host ("  执行耗时                  : {0}" -f $repairTimer.Elapsed.ToString('hh\:mm\:ss\.fff'))
Write-Host ("  原始权限备份文件          : {0}" -f $backupFile)

if ($resetFailed.Count -gt 0) {
    Write-Warning "以下子项重置失败："
    $resetFailed | ForEach-Object { Write-Warning "  $_" }
}
if ($verifyFailed.Count -gt 0) {
    Write-Warning "以下子项验证失败："
    $verifyFailed | ForEach-Object { Write-Warning "  $_" }
}

if ($resetFailed.Count -gt 0 -or $verifyFailed.Count -gt 0) {
    Write-Host "  最终结果                  : 失败（请检查上方失败项）" -ForegroundColor Red
    exit 1
}
Write-Host "  最终结果                  : 成功" -ForegroundColor Green
Write-Host "`n全部子项均已恢复继承，当前用户可以正常访问。" -ForegroundColor Green
exit 0
