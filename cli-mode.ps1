<#
  DSH 插件安装器 · 命令行模式（给愿意敲命令的人用）
  ------------------------------------------------------------------
  用法示例：
    powershell -File 命令行模式.ps1 -Action status
    powershell -File 命令行模式.ps1 -Action install -PluginPath "C:\...\dsh-unrestricted-0.2.4" -Profiles desktop
    powershell -File 命令行模式.ps1 -Action uninstall -PluginName dsh-unrestricted -Profiles desktop
    powershell -File 命令行模式.ps1 -Action unlock          # 解除插件版本限制
    powershell -File 命令行模式.ps1 -Action restore-official # 还原官方文件
    powershell -File 命令行模式.ps1 -Action autoheal        # DSH 更新后自动重打补丁
    powershell -File 命令行模式.ps1 -Action list-plugins   # 列出已装插件 + 体检
    powershell -File 命令行模式.ps1 -Action purge -PluginName dsh-xxx   # 彻底卸载并清残留
    powershell -File 命令行模式.ps1 -Action disable-all    # 急救：停用全部第三方插件
    powershell -File 命令行模式.ps1 -Action restore-all    # 急救恢复
    powershell -File 命令行模式.ps1 -Action dir-on          # 应急：改用目录加载（绕开 asar 校验）
    powershell -File 命令行模式.ps1 -Action dir-off         # 应急：还原成 asar 加载
    powershell -File 命令行模式.ps1 -Action fuse-off        # 应急：降低 exe 里的检测强度
    powershell -File 命令行模式.ps1 -Action fuse-restore    # 应急：恢复 exe 官方状态
    powershell -File 命令行模式.ps1 -Action skill-list      # 列出技能目录和已装技能
    powershell -File 命令行模式.ps1 -Action skill-install -SkillPath "C:\...\my-skill"     # 装技能（文件夹 / SKILL.md / ZIP）
    powershell -File 命令行模式.ps1 -Action skill-install -SkillPath "C:\...\包.zip" -SkillName my-skill -SkillDesc "它做什么"
    powershell -File 命令行模式.ps1 -Action skill-remove -SkillName my-skill               # 卸载技能（移到备份目录）
#>

param(
    [ValidateSet('install', 'uninstall', 'status', 'list', 'unlock', 'restore-official', 'autoheal', 'dir-on', 'dir-off', 'fuse-off', 'fuse-restore',
        'list-plugins', 'purge', 'toggle-on', 'toggle-off', 'disable-all', 'restore-all',
        'skill-list', 'skill-install', 'skill-remove')]
    [string]$Action = 'status',
    [string]$PluginPath = '',
    [string[]]$Profiles = @(),
    [string]$PluginName = '',
    [string]$SkillPath = '',
    [string]$SkillName = '',
    [string]$SkillDesc = '',
    [switch]$EnableConfig,
    [switch]$ForceVersion,
    [switch]$ManualMode,
    [switch]$Overwrite,
    [switch]$AllowUnmanaged
)

$ErrorActionPreference = 'Stop'
$core = Join-Path $PSScriptRoot 'core\dsh-plugin-core.ps1'
if (-not (Test-Path -LiteralPath $core)) { throw "找不到核心文件：$core" }
. $core
$unlockCore = Join-Path $PSScriptRoot 'core\dsh-unlock-core.ps1'
if (-not (Test-Path -LiteralPath $unlockCore)) { throw "找不到核心文件：$unlockCore" }
. $unlockCore
$manageCore = Join-Path $PSScriptRoot 'core\dsh-manage-core.ps1'
if (-not (Test-Path -LiteralPath $manageCore)) { throw "找不到核心文件：$manageCore" }
. $manageCore
$fallbackCore = Join-Path $PSScriptRoot 'core\dsh-fallback-core.ps1'
if (-not (Test-Path -LiteralPath $fallbackCore)) { throw "找不到核心文件：$fallbackCore" }
. $fallbackCore
$skillCore = Join-Path $PSScriptRoot 'core\dsh-skill-core.ps1'
if (-not (Test-Path -LiteralPath $skillCore)) { throw "找不到核心文件：$skillCore" }
. $skillCore

$logDir = Join-Path $PSScriptRoot 'logs'
$logPath = Join-Path $logDir ('cli-{0}-{1}.log' -f $Action, (Get-Date -Format 'yyyyMMdd-HHmmss'))

if ($Action -eq 'list') {
    Write-Host '=== 发现到的插件 ==='
    $cands = Find-CandidatePlugins
    if (@($cands).Count -eq 0) { Write-Host '（没有找到，试试 -Action install -PluginPath <文件夹>）' }
    foreach ($c in $cands) { Write-Host ('  ' + $c.Label + '  ->  ' + $c.Path) }
    Write-Host ''
    Write-Host '=== 配置目录 ==='
    foreach ($p in (Get-DshProfiles)) {
        Write-Host ('  ' + $p.Name + '  初始化=' + $p.Initialized + '  依赖数=' + $p.DependencyCount + '  ' + $p.Dir)
    }
    exit 0
}

if ($Action -eq 'list-plugins') {
    $r = Invoke-PluginListWorkflow -LogFile $logPath
    Write-Host ''
    Write-Host $r.Text
    Write-Host ''
    foreach ($row in @($r.Rows)) {
        Write-Host ('  ' + $row.Status + '  ' + $row.Name + $(if ($row.Version) { '  v' + $row.Version } else { '' }) + '    [' + (@($row.DeclaredIn) -join ', ') + ']')
        foreach ($n in @($row.Notes)) { Write-Host ('        · ' + $n) }
    }
    Write-Host ''
    Write-Host ('日志：' + $logPath)
    exit 0
}

if ($Action -eq 'purge') {
    if (-not $PluginName) { throw '彻底卸载需要 -PluginName <插件名>（先跑 -Action list-plugins 看名字）' }
    $r = Invoke-PurgePluginWorkflow -PluginName $PluginName -Profiles $Profiles -LogFile $logPath
    Write-Host ''
    if ($r.Ok) {
        Write-Host $r.Text
        if (@($r.Actions).Count -gt 0) { Write-Host '已清理：'; foreach ($a in @($r.Actions)) { Write-Host ('  · ' + $a) } }
        if (@($r.Left).Count -gt 0) { Write-Host '还有残留：'; foreach ($l in @($r.Left)) { Write-Host ('  · ' + $l) } }
        Write-Host ''
        Write-Host '请重启 DeepSeek Harness 生效。'
        exit 0
    }
    Write-Host ('失败：' + $r.Error)
    Write-Host ('日志：' + $logPath)
    exit 1
}

if ($Action -eq 'toggle-on' -or $Action -eq 'toggle-off') {
    if (-not $PluginName) { throw '需要 -PluginName <插件名>' }
    $enable = ($Action -eq 'toggle-on')
    $r = Invoke-TogglePluginWorkflow -PluginName $PluginName -Profiles $Profiles -Enable $enable -LogFile $logPath
    Write-Host ''
    if ($r.Ok) { Write-Host $r.Text; exit 0 }
    Write-Host ('失败：' + $r.Error); exit 1
}

if ($Action -eq 'disable-all' -or $Action -eq 'restore-all') {
    if ($Action -eq 'disable-all') { $r = Invoke-DisableAllWorkflow -Profiles $Profiles -LogFile $logPath }
    else { $r = Invoke-RestoreAllWorkflow -Profiles $Profiles -LogFile $logPath }
    Write-Host ''
    if ($r.Ok) { Write-Host $r.Text; Write-Host ('日志：' + $logPath); exit 0 }
    Write-Host ('失败：' + $r.Error); exit 1
}
if ($Action -eq 'unlock' -or $Action -eq 'restore-official' -or $Action -eq 'autoheal') {
    $st = Get-UnlockStatus
    Write-Host ('解除限制可用：' + $st.Supported + '（' + $st.Reason + '）')
    Write-Host ('当前状态：' + $(if ($st.Applied) { '已解除' } else { '未解除（官方原版）' }))
    Write-Host ('补丁位置：' + $st.ModuleEntry + ' / ' + $st.PatchId + '   自动修复：' + $st.AutoHeal)
    if (-not $st.Supported) { exit 1 }
    if ($Action -eq 'unlock') {
        $r = Invoke-UnlockWorkflow -LogFile $logPath
    } elseif ($Action -eq 'autoheal') {
        $r = Invoke-UnlockWorkflow -LogFile $logPath -AutoHeal
    } else {
        $r = Invoke-UnlockWorkflow -LogFile $logPath -Restore
    }
    Write-Host ''
    if ($r.Ok) { Write-Host $r.Message; Write-Host '请重启 DeepSeek Harness 生效。'; exit 0 }
    Write-Host ('失败：' + $r.Error)
    Write-Host ('日志：' + $logPath)
    exit 1
}

if ($Action -in @('dir-on', 'dir-off', 'fuse-off', 'fuse-restore')) {
    $fb = Get-FallbackStatus
    $modeText = if ($fb.DirMode) { '目录模式' } else { 'asar 模式' }
    $fuseText = if ($fb.FuseIntegrityOn) { '开' } else { '关' }
    $signText = if ($fb.SignatureOk) { '有效' } else { '已失效' }
    Write-Host ('应急开关可用：' + $fb.Supported + '（' + $fb.Reason + '）')
    Write-Host ('当前模式：' + $modeText + '   完整性校验=' + $fuseText + '   签名=' + $signText)
    if (-not $fb.Supported) { exit 1 }
    $r = Invoke-FallbackWorkflow -LogFile $logPath -Action $Action
    Write-Host ''
    if ($r.Ok) { Write-Host $r.Message; Write-Host '请重启 DeepSeek Harness 生效。'; exit 0 }
    Write-Host ('失败：' + $r.Error)
    Write-Host ('日志：' + $logPath)
    exit 1
}

if ($Action -eq 'skill-list') {
    try { $root = Get-SkillInstallRoot } catch { $root = '（无法确定）' }
    Write-Host '=== 技能目录（rank 小者优先） ==='
    Write-Host ('  安装器写入：' + $root)
    foreach ($row in @(Get-SkillRootsInfo)) {
        Write-Host ('  ' + $row.Rank + '  ' + $row.Path + $(if ($row.Exists) { '' } else { '（不存在）' }))
    }
    Write-Host ''
    Write-Host '=== 已装技能 ==='
    $skills = @(Get-InstalledSkills)
    if ($skills.Count -eq 0) {
        Write-Host '（还没有技能。用 -Action skill-install -SkillPath <路径> 装一个）'
        exit 0
    }
    foreach ($s in $skills) {
        Write-Host ('  ' + $s.State + '  ' + $s.Name + '  ' + $s.Description)
        Write-Host ('        ' + $s.Path)
    }
    Write-Host ''
    Write-Host '装完或卸载后，请打开新的 DSH 会话让其生效。'
    exit 0
}

if ($Action -eq 'skill-install') {
    if (-not $SkillPath) { throw '安装技能需要 -SkillPath <文件夹 / SKILL.md / ZIP>' }
    Set-InstallerLogFile $logPath
    $candidates = @()
    try {
        $candidates = @(Get-SkillCandidates $SkillPath)
        $pick = $null
        if ($SkillName) {
            $pick = @($candidates | Where-Object { $_.Name -eq $SkillName -or $_.Label -eq $SkillName })[0]
            if (-not $pick -and $candidates.Count -eq 1) {
                # 只有一个技能时，-SkillName 就是「装成什么 ID」，不必和来源里的名字一致
                $pick = $candidates[0]
            }
            if (-not $pick) {
                Write-Host ('来源里没有叫 ' + $SkillName + ' 的技能。可选：')
                foreach ($c in $candidates) { Write-Host ('  ' + $c.Name + '   [' + $c.Label + ']') }
                exit 1
            }
        } elseif ($candidates.Count -eq 1) {
            $pick = $candidates[0]
        } else {
            Write-Host ('这个来源里有 ' + $candidates.Count + ' 个技能，用 -SkillName 指定要装哪一个：')
            foreach ($c in $candidates) { Write-Host ('  ' + $c.Name + '   [' + $c.Label + ']') }
            exit 1
        }
        $name = if ($SkillName) { $SkillName } else { $pick.Name }
        $desc = if ($SkillDesc) { $SkillDesc } else { $pick.Description }
        $r = Install-Skill -Candidate $pick -Name $name -Description $desc -WhenToUse $pick.WhenToUse -Overwrite:$Overwrite
        Write-Host ''
        Write-Host ('安装成功：' + $r.Path + '（' + $r.Files + ' 个文件）')
        Write-Host ('下一步：打开新的 DSH 会话，技能清单里会多出 ' + $r.Name + '。')
        $compatibilityNotice = Get-DshBuiltInSkillNotice $r.Name
        if ($compatibilityNotice) { Write-Host ('兼容提示：' + $compatibilityNotice) }
        Write-Host ('日志：' + $logPath)
        exit 0
    } catch {
        Write-Host ('安装失败：' + $_.Exception.Message)
        exit 1
    } finally {
        Remove-SkillStaging $candidates
    }
}

if ($Action -eq 'skill-remove') {
    if (-not $SkillName) { throw '卸载技能需要 -SkillName <技能 ID>（先跑 -Action skill-list 看名字）' }
    Set-InstallerLogFile $logPath
    try {
        $moved = Uninstall-Skill $SkillName -AllowUnmanaged:$AllowUnmanaged
        Write-Host ''
        Write-Host ('已卸载，目录已移到备份：' + $moved)
        Write-Host '请打开新的 DSH 会话，确认技能清单里不再有它。'
        exit 0
    } catch {
        Write-Host ('卸载失败：' + $_.Exception.Message)
        exit 1
    }
}

if (@($Profiles).Count -eq 0) { $Profiles = @('desktop') }

switch ($Action) {
    'status' {
        $r = Invoke-StatusWorkflow -PluginPath $PluginPath -LogFile $logPath
        Write-Host ''
        if ($r.Ok) { Write-Host ('检查完成，日志：' + $logPath) } else { Write-Host ('检查失败：' + $r.Error); exit 1 }
    }
    'install' {
        $r = Invoke-InstallWorkflow -PluginPath $PluginPath -Profiles $Profiles -EnableConfig:$EnableConfig `
            -ForceVersion:$ForceVersion -ManualMode:$ManualMode -LogFile $logPath
        Write-Host ''
        if ($r.Ok) {
            Write-Host ('安装成功：' + $r.Message)
            Write-Host '下一步：启动 DSH，在「插件」页面确认插件已开启。'
        } else {
            Write-Host ('安装失败：' + $r.Error)
            Write-Host ('日志：' + $logPath)
            exit 1
        }
    }
    'uninstall' {
        if (-not $PluginName) { throw '卸载需要 -PluginName <插件名>' }
        $r = Invoke-UninstallWorkflow -PluginName $PluginName -Profiles $Profiles -DeleteCopy $true -LogFile $logPath
        Write-Host ''
        if ($r.Ok) { Write-Host ('卸载完成：' + $r.Message) } else { Write-Host ('卸载失败：' + $r.Error); exit 1 }
    }
}
