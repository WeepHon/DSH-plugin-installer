<#
  DSH 插件安装器 · 插件管理引擎（查看已装插件 / 体检 / 彻底卸载 / 急救停用）

  解决的问题：
    插件装上后如果和当前 DSH 不兼容，DSH 会起不来、连不上 AI。而"卸载"往往
    只删掉了依赖声明，cordis.patch.yml 里的开关、node_modules 里的残留、
    compatibility.json 里的版本豁免 都还在，结果 DSH 仍然报错。

  这里做三件事：
    1) 列出每个配置目录里装了哪些插件，并逐个体检（缺文件 / 只剩配置 / 开关残留）。
    2) 彻底卸载：依赖 + bundles + node_modules + cordis.patch.yml 引用 +
       版本豁免 + local-plugins 副本，全清，最后再复核一遍有没有残留。
    3) 急救：一键停用全部第三方插件（只改 bundles 与 patch 文件，不动磁盘文件），
       随时可一键恢复。
#>

if (-not (Get-Command 'Get-DshProfiles' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'dsh-plugin-core.ps1')
}

# ------------------------------------------------------------------ 基础判断

<#
  官方内置的 bundle（@deepseek-ai/*）不是"装的插件"，管理列表里要排掉。
#>
function Test-InternalPlugin {
    param([string]$Name)
    if (-not $Name) { return $true }
    if ($Name -like '@deepseek-ai/*') { return $true }
    if ($Name -like 'dsh-*' -and $Name -like '@deepseek-ai*') { return $true }
    if ($Name -eq 'dsh') { return $true }
    return $false
}

<#
  package.json 里的依赖写法可能是 file:C:/x/y、link:C:/x/y，也可能是版本号。
  这里把本地路径取出来；不是本地路径则返回空串。
#>
function Resolve-PluginSpecTarget {
    param([string]$Spec)
    if (-not $Spec) { return '' }
    $value = $Spec.Trim()
    foreach ($prefix in @('file:', 'link:')) {
        if ($value.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $tail = $value.Substring($prefix.Length).Trim()
            while ($tail.StartsWith('//')) { $tail = $tail.Substring(2) }
            return ($tail -replace '/', '\')
        }
    }
    return ''
}

function Get-InstalledPatchIds {
    param([string]$PluginName, [string[]]$ProfileDirs = @())
    $ids = New-Object System.Collections.ArrayList
    foreach ($dir in @($ProfileDirs)) {
        if (-not $dir) { continue }
        $pkgDir = Join-Path (Join-Path $dir 'node_modules') $PluginName
        $pkg = Join-Path $pkgDir 'package.json'
        if (-not (Test-Path -LiteralPath $pkg)) { continue }
        try {
            $j = Get-Content -LiteralPath $pkg -Raw -Encoding UTF8 | ConvertFrom-Json
            $rel = ''
            if ($j.dsh -and $j.dsh.bundle -and $j.dsh.bundle.patch) { $rel = [string]$j.dsh.bundle.patch }
            if (-not $rel) { continue }
            $patchPath = Join-Path $pkgDir ($rel -replace '/', '\')
            if (-not (Test-Path -LiteralPath $patchPath)) { continue }
            foreach ($line in @(Get-Content -LiteralPath $patchPath -Encoding UTF8)) {
                $m = [regex]::Match([string]$line, '^\s*-\s*id:\s*[''"]?([^''"#\s]+)')
                if ($m.Success) {
                    $id = $m.Groups[1].Value.Trim()
                    if ($id -and -not $ids.Contains($id)) { [void]$ids.Add($id) }
                }
            }
        } catch { }
    }
    return $ids.ToArray()
}

# ------------------------------------------------------------------ 体检

<#
  给一个插件出一份体检报告。返回 { Bad = 严重问题数; Notes = 说明行数组 }
  Bad > 0 表示"很可能就是它让 DSH 出不来"。
#>
function Get-PluginHealth {
    param(
        [string]$PluginName,
        [string]$ProfileName,
        $State,
        [string[]]$PatchRefs = @(),
        $Exemptions = @{}
    )
    $notes = New-Object System.Collections.ArrayList
    $bad = 0
    $profileDir = (Get-DshProfileInfo -Name $ProfileName).Dir

    if ($State.Declared -and -not $State.InNodeModules) {
        [void]$notes.Add('配置里还写着它，但 node_modules 里已经没有这个包了 —— DSH 启动时可能因此报错')
        $bad++
    }
    if ($State.InBundles -and -not $State.InNodeModules) {
        [void]$notes.Add('它在 bundles（启用清单）里，但文件不在 —— 这是"DSH 打不开"的常见原因')
        $bad++
    }

    $target = Resolve-PluginSpecTarget -Spec $State.Spec
    if ($target) {
        if (-not (Test-Path -LiteralPath $target)) {
            [void]$notes.Add('依赖指向的本地文件夹不见了：' + $target)
            $bad++
        }
    }

    $nmPath = Join-Path (Join-Path $profileDir 'node_modules') $PluginName
    if (Test-Path -LiteralPath $nmPath) {
        $item = Get-Item -LiteralPath $nmPath -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType) {
            [void]$notes.Add('node_modules 里是链接（' + $item.LinkType + '），指向：' + (($item.Target | ForEach-Object { [string]$_ }) -join '; '))
        }
    }

    if (@($PatchRefs).Count -gt 0) {
        [void]$notes.Add('cordis.patch.yml 里引用了它：' + (@($PatchRefs) -join ' / '))
    }
    $keys = @()
    foreach ($k in @($Exemptions.Keys)) {
        if ($k -eq $PluginName -or $k.StartsWith($PluginName + '@')) { $keys += $k }
    }
    if (@($keys).Count -gt 0) {
        [void]$notes.Add('有版本豁免记录：' + (@($keys) -join ', '))
    }

    return [pscustomobject]@{ Bad = $bad; Notes = $notes.ToArray() }
}

# ------------------------------------------------------------------ 已装插件列表

function Get-PatchReferences {
    param([string]$ProfileDir, [string[]]$Names)
    $patchPath = Join-Path $ProfileDir 'cordis.patch.yml'
    if (-not (Test-Path -LiteralPath $patchPath)) { return @() }
    $text = ''
    try { $text = [System.IO.File]::ReadAllText($patchPath, [System.Text.Encoding]::UTF8) } catch { return @() }
    $hits = New-Object System.Collections.ArrayList
    $lines = @($text -split "`r?`n")
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        foreach ($n in @($Names)) {
            if (-not $n) { continue }
            if ($line -match ('(?i)\b' + [regex]::Escape($n) + '\b')) {
                $t = '第 ' + ($i + 1) + ' 行：' + $line.Trim()
                if (-not $hits.Contains($t)) { [void]$hits.Add($t) }
            }
        }
    }
    return $hits.ToArray()
}

<#
  扫描所有（或指定）配置目录，返回一张插件表。GUI 与命令行共用。
#>
function Get-InstalledPluginRows {
    param([string[]]$Profiles = @())

    $targets = @(Get-DshProfiles | Where-Object { $_.Initialized })
    if (@($Profiles).Count -gt 0) {
        $targets = @($targets | Where-Object { $Profiles -contains $_.Name })
    }

    $order = New-Object System.Collections.ArrayList
    $map = @{}

    foreach ($p in $targets) {
        try { $manifest = Read-ProfileManifest -ProfileDir $p.Dir } catch { continue }
        if (-not $manifest.dependencies) { continue }
        $bundles = @(Get-ProfileBundleList $manifest)
        foreach ($prop in $manifest.dependencies.PSObject.Properties) {
            $name = [string]$prop.Name
            if (Test-InternalPlugin $name) { continue }
            if (-not $map.ContainsKey($name)) {
                $map[$name] = [pscustomobject]@{
                    Name      = $name
                    Specs     = @{}
                    DeclaredIn = @()
                    EnabledIn = @()
                    Version   = ''
                    Kind      = ''
                    SizeKB    = 0
                    Bad       = 0
                    Notes     = @()
                    Status    = ''
                    Detail    = ''
                }
                [void]$order.Add($name)
            }
            $map[$name].Specs[$p.Name] = [string]$prop.Value
            $map[$name].DeclaredIn += $p.Name
            if ($bundles -contains $name) { $map[$name].EnabledIn += $p.Name }
        }
    }

    $rows = New-Object System.Collections.ArrayList
    foreach ($name in $order) {
        $row = $map[$name]
        $allNotes = New-Object System.Collections.ArrayList

        foreach ($p in $targets) {
            $state = Get-PluginInstallState -PluginName $name -ProfileName $p.Name
            $patchRefs = Get-PatchReferences -ProfileDir $p.Dir -Names @($name)
            $exempt = Get-ProfileVersionExemptions -ProfileName $p.Name
            $health = Get-PluginHealth -PluginName $name -ProfileName $p.Name -State $state -PatchRefs $patchRefs -Exemptions $exempt
            $row.Bad += [int]$health.Bad
            foreach ($n in @($health.Notes)) {
                $text = '[' + $p.Name + '] ' + $n
                if (-not $allNotes.Contains($text)) { [void]$allNotes.Add($text) }
            }

            if (-not $row.Version -and $state.InstalledVersion) {
                $row.Version = $state.InstalledVersion
                $nmPath = Join-Path (Join-Path $p.Dir 'node_modules') $name
                $item = Get-Item -LiteralPath $nmPath -Force -ErrorAction SilentlyContinue
                if ($item -and $item.LinkType) { $row.Kind = $item.LinkType } elseif ($item) { $row.Kind = '目录' }
                try {
                    $sum = (Get-ChildItem -LiteralPath $nmPath -Recurse -File -Force -ErrorAction SilentlyContinue |
                            Measure-Object -Property Length -Sum).Sum
                    if ($sum) { $row.SizeKB = [math]::Round($sum / 1KB, 0) }
                } catch { }
            }
        }

        $row.Notes = $allNotes.ToArray()
        if ($row.Bad -gt 0) { $row.Status = '⚠ ' }
        elseif (@($row.EnabledIn).Count -gt 0) { $row.Status = '启用' }
        else { $row.Status = '停用' }

        $line = $row.Name
        if ($row.Version) { $line += '  v' + $row.Version }
        $row.Detail = $line + '   [' + (@($row.DeclaredIn) -join ', ') + ']'
        [void]$rows.Add($row)
    }

    return $rows.ToArray()
}

function Invoke-PluginListWorkflow {
    param([string]$LogFile = $null)
    if ($LogFile) { Set-InstallerLogFile -Path $LogFile }
    Write-InstallLog '扫描已安装的插件…'
    $rows = @(Get-InstalledPluginRows)
    if (@($rows).Count -eq 0) {
        Write-InstallLog '没有发现第三方插件。' 'warn'
    }
    foreach ($r in $rows) {
        $flag = 'ok'
        if ($r.Bad -gt 0) { $flag = 'warn' }
        $text = $r.Name
        if ($r.Version) { $text += ' v' + $r.Version }
        $text += '  · ' + $r.Status + ' · 配置目录：' + (@($r.DeclaredIn) -join ', ')
        Write-InstallLog $text $flag
        foreach ($n in @($r.Notes)) { Write-InstallLog ('   ' + $n) }
    }
    $badCount = @($rows | Where-Object { $_.Bad -gt 0 }).Count
    return [pscustomobject]@{
        Ok    = $true
        Rows  = $rows
        Count = @($rows).Count
        Bad   = $badCount
        Text  = ('发现 ' + @($rows).Count + ' 个第三方插件，其中 ' + $badCount + ' 个有问题')
    }
}

# ------------------------------------------------------------------ 彻底卸载

function Remove-PathEntry {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.LinkType) { $item.Delete(); return $true }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

<#
  从 cordis.patch.yml 里删掉引用某插件的整个配置块（按 name:/id: 匹配）。
  安装器自己写的开关由 Remove-ProfilePatchEntry 负责，这里补上"用户手写"的情况。
#>
function Remove-PatchBlockByNames {
    param([string]$ProfileDir, [string[]]$Names)
    $patchPath = Join-Path $ProfileDir 'cordis.patch.yml'
    if (-not (Test-Path -LiteralPath $patchPath)) { return 0 }
    $targets = @($Names | Where-Object { $_ } | ForEach-Object { [regex]::Escape([string]$_) })
    if (@($targets).Count -eq 0) { return 0 }

    $lines = @(Get-Content -LiteralPath $patchPath -Encoding UTF8)
    $pattern = '^\s*(?:-\s+)?(?:name|id)\s*:\s*[''"]?(' + ($targets -join '|') + ')[''"]?\s*$'
    $drop = New-Object 'bool[]' $lines.Count
    $changed = 0

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        if ($line.Trim().Length -eq 0) { continue }
        if (-not [regex]::IsMatch($line, $pattern)) { continue }

        $indent = $line.Length - $line.TrimStart().Length
        $start = $i
        # 往上找这一项的起始行（缩进更浅的 "- " 行）
        for ($k = $i - 1; $k -ge 0; $k--) {
            $prev = [string]$lines[$k]
            if ($prev.Trim().Length -eq 0) { continue }
            $prevIndent = $prev.Length - $prev.TrimStart().Length
            if ($prevIndent -lt $indent -and $prev.TrimStart().StartsWith('-')) { $start = $k; break }
            if ($prevIndent -lt $indent -and -not $prev.TrimStart().StartsWith('#')) { break }
            if ($prevIndent -eq $indent -and $prev.Trim().StartsWith('- ')) { $start = $k; break }
        }
        # 顺带吃掉紧挨着的安装器标记注释
        while ($start -gt 0) {
            $above = [string]$lines[$start - 1]
            if ($above.Trim().StartsWith('# dsh-plugin-installer:')) { $start--; continue }
            break
        }

        $baseIndent = ([string]$lines[$start]).Length - ([string]$lines[$start]).TrimStart().Length
        $end = $start
        for ($k = $start + 1; $k -lt $lines.Count; $k++) {
            $cur = [string]$lines[$k]
            if ($cur.Trim().Length -eq 0) { $end = $k; continue }
            $curIndent = $cur.Length - $cur.TrimStart().Length
            if ($curIndent -le $baseIndent) { break }
            $end = $k
        }

        for ($k = $start; $k -le $end; $k++) { $drop[$k] = $true }
    }

    if (-not ($drop -contains $true)) { return 0 }

    $out = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($drop[$i]) { continue }
        $line = [string]$lines[$i]
        if ($line.Trim().Length -eq 0 -and $out.Count -gt 0 -and ([string]$out[$out.Count - 1]).Trim().Length -eq 0) { continue }
        [void]$out.Add($line)
    }
    while ($out.Count -gt 0 -and ([string]$out[$out.Count - 1]).Trim().Length -eq 0) { $out.RemoveAt($out.Count - 1) }

    $changed = $lines.Count - $out.Count
    Backup-ProfileFile -ProfileDir $ProfileDir -FileName 'cordis.patch.yml' | Out-Null
    [System.IO.File]::WriteAllText($patchPath, (($out -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    return $changed
}

function Remove-ProfileExemptionsForPlugin {
    param([string]$ProfileName, [string]$PluginName)
    $data = Get-ProfileVersionExemptions -ProfileName $ProfileName
    $keys = @($data.Keys)
    if ($keys.Count -eq 0) { return 0 }

    $keep = [ordered]@{}
    $removed = 0
    foreach ($k in $keys) {
        if ($k -eq $PluginName -or $k.StartsWith($PluginName + '@')) { $removed++; continue }
        $keep[$k] = @($data[$k])
    }
    if ($removed -eq 0) { return 0 }

    $path = Get-ProfileCompatibilityPath -ProfileName $ProfileName
    if (@($keep.Keys).Count -eq 0) {
        Backup-ProfileFile -ProfileDir (Split-Path -Parent $path) -FileName 'compatibility.json' | Out-Null
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return $removed
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("{`r`n")
    $kk = @($keep.Keys)
    for ($i = 0; $i -lt $kk.Count; $i++) {
        $vals = @($keep[$kk[$i]])
        [void]$sb.Append('  "' + $kk[$i] + '": [')
        for ($j = 0; $j -lt $vals.Count; $j++) {
            [void]$sb.Append('"' + $vals[$j] + '"')
            if ($j -lt $vals.Count - 1) { [void]$sb.Append(', ') }
        }
        [void]$sb.Append(']')
        if ($i -lt $kk.Count - 1) { [void]$sb.Append(',') }
        [void]$sb.Append("`r`n")
    }
    [void]$sb.Append("}`r`n")
    Backup-ProfileFile -ProfileDir (Split-Path -Parent $path) -FileName 'compatibility.json' | Out-Null
    [System.IO.File]::WriteAllText($path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    return $removed
}

<#
  卸一个插件去掉某配置目录里的所有痕迹（不含 local-plugins 副本）。
  返回 { Ok; Removed = 动作行; Left = 残留检查行 }
#>
function Remove-PluginFromProfile {
    param(
        [string]$PluginName,
        [string]$ProfileName,
        [string[]]$InsertIds = @()
    )
    $removed = New-Object System.Collections.ArrayList
    $left = New-Object System.Collections.ArrayList
    $profile = Get-DshProfileInfo -Name $ProfileName
    if (-not $profile.Initialized) { return [pscustomobject]@{ Ok = $true; Removed = @(); Left = @() } }

    # 1) 依赖 + bundles
    Backup-ProfileFile -ProfileDir $profile.Dir -FileName 'package.json' | Out-Null
    $manifest = Read-ProfileManifest -ProfileDir $profile.Dir
    $deps = [ordered]@{}
    $hitDep = $false
    if ($manifest.dependencies) {
        foreach ($prop in $manifest.dependencies.PSObject.Properties) {
            if ($prop.Name -eq $PluginName) { $hitDep = $true; continue }
            $deps[$prop.Name] = $prop.Value
        }
    }
    if ($hitDep) {
        $manifest.dependencies = [pscustomobject]$deps
        [void]$removed.Add('依赖声明')
    }
    $bundles = @(Get-ProfileBundleList $manifest)
    $newBundles = @($bundles | Where-Object { $_ -ne $PluginName })
    if ($newBundles.Count -ne $bundles.Count) {
        if ($manifest.dsh -and $manifest.dsh.profile) {
            if ($manifest.dsh.profile.PSObject.Properties['bundles']) { $manifest.dsh.profile.bundles = $newBundles }
            else { $manifest.dsh.profile | Add-Member -MemberType NoteProperty -Name bundles -Value $newBundles }
        }
        [void]$removed.Add('启用清单（bundles）')
    }
    if ($hitDep -or ($newBundles.Count -ne $bundles.Count)) {
        Write-ProfileManifest -ProfileDir $profile.Dir -Manifest $manifest
    }

    # 2) node_modules（联接 / 实体目录 / 删不掉就隔离）
    $nmPath = Join-Path (Join-Path $profile.Dir 'node_modules') $PluginName
    if (Test-Path -LiteralPath $nmPath) {
        if (Remove-PathEntry -Path $nmPath) {
            [void]$removed.Add('node_modules 里的目录')
        } else {
            $quarantineRoot = Join-Path (Get-DshHomePath) 'plugin-installer-quarantine'
            if (-not (Test-Path -LiteralPath $quarantineRoot)) { New-Item -ItemType Directory -Force -Path $quarantineRoot | Out-Null }
            $qq = Join-Path $quarantineRoot (($PluginName -replace '[/\\]', '__') + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            try {
                Move-Item -LiteralPath $nmPath -Destination $qq -Force -ErrorAction Stop
                [void]$removed.Add('node_modules 里的目录（删不掉，已隔离到 ' + $qq + '）')
            } catch {
                [void]$left.Add('node_modules 里的目录删不掉，可能被占用：' + $nmPath)
            }
        }
    }

    # 3) cordis.patch.yml：安装器开关 + 用户手写引用
    try { Remove-ProfilePatchEntry -PluginName $PluginName -ProfileName $ProfileName } catch { }
    $names = @($PluginName) + @($InsertIds)
    $n = 0
    try { $n = Remove-PatchBlockByNames -ProfileDir $profile.Dir -Names $names } catch { $n = 0 }
    if ($n -gt 0) { [void]$removed.Add('cordis.patch.yml 里的引用（' + $n + ' 行）') }

    # 4) 版本豁免
    try {
        $ex = Remove-ProfileExemptionsForPlugin -ProfileName $ProfileName -PluginName $PluginName
        if ($ex -gt 0) { [void]$removed.Add('版本豁免记录 ' + $ex + ' 条') }
    } catch { }

    return [pscustomobject]@{ Ok = $true; Removed = $removed.ToArray(); Left = $left.ToArray() }
}

function Find-PluginLeftovers {
    param([string]$PluginName, [string[]]$Profiles = @())
    $left = New-Object System.Collections.ArrayList
    $targets = @(Get-DshProfiles | Where-Object { $_.Initialized })
    if (@($Profiles).Count -gt 0) { $targets = @($targets | Where-Object { $Profiles -contains $_.Name }) }

    foreach ($p in $targets) {
        try {
            $manifest = Read-ProfileManifest -ProfileDir $p.Dir
            if ($manifest.dependencies -and $manifest.dependencies.PSObject.Properties[$PluginName]) {
                [void]$left.Add('[' + $p.Name + '] package.json 里还有依赖声明')
            }
            if (@(Get-ProfileBundleList $manifest) -contains $PluginName) {
                [void]$left.Add('[' + $p.Name + '] bundles 里还有它')
            }
        } catch { }
        $nmPath = Join-Path (Join-Path $p.Dir 'node_modules') $PluginName
        if (Test-Path -LiteralPath $nmPath) { [void]$left.Add('[' + $p.Name + '] node_modules 里还有目录') }
        $refs = @(Get-PatchReferences -ProfileDir $p.Dir -Names @($PluginName))
        if ($refs.Count -gt 0) { [void]$left.Add('[' + $p.Name + '] cordis.patch.yml 里还有 ' + $refs.Count + ' 处引用') }
        $ex = Get-ProfileVersionExemptions -ProfileName $p.Name
        foreach ($k in @($ex.Keys)) {
            if ($k -eq $PluginName -or $k.StartsWith($PluginName + '@')) {
                [void]$left.Add('[' + $p.Name + '] compatibility.json 里还有豁免：' + $k)
            }
        }
    }
    return $left.ToArray()
}

function Get-LocalPluginCopyDirs {
    param([string]$PluginName)
    $root = Join-Path (Get-DshHomePath) 'local-plugins'
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    $flat = $PluginName -replace '[/\\]', '__'
    $hits = @()
    Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
        $n = $_.Name
        if ($n -eq $PluginName -or $n -eq $flat -or $n -like ($flat + '-*') -or $n -like ($PluginName + '-*')) {
            $hits += $_.FullName
        }
    }
    return $hits
}

function Invoke-PurgePluginWorkflow {
    param(
        [string]$PluginName,
        [string[]]$Profiles = @(),
        [string]$LogFile = $null,
        [bool]$TryCli = $true
    )
    $name = ''
    if ($PluginName) { $name = $PluginName.Trim() }
    if (-not $name) { return [pscustomobject]@{ Ok = $false; Error = '没有指定要卸载的插件名' } }
    if ($LogFile) { Set-InstallerLogFile -Path $LogFile }

    Write-InstallLog ('开始彻底卸载：' + $name) 'step'
    if (Test-DshDesktopRunning) {
        Write-InstallLog '提示：DeepSeek Harness 正在运行，卸载不会影响已打开的程序，但请稍后重启它。' 'warn'
    }

    $targets = @(Get-DshProfiles | Where-Object { $_.Initialized })
    if (@($Profiles).Count -gt 0) { $targets = @($targets | Where-Object { $Profiles -contains $_.Name }) }
    if ($targets.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Error = '没有可用的配置目录（先用 DSH 启动一次，或确认选对了配置）' }
    }
    $dirs = @($targets | ForEach-Object { $_.Dir })

    # 先记下插件的 patch id（删掉文件之后就读不到了）
    $insertIds = @(Get-InstalledPatchIds -PluginName $name -ProfileDirs $dirs)
    if (@($insertIds).Count -gt 0) { Write-InstallLog ('这个插件写入的开关 id：' + (@($insertIds) -join ', ')) }

    # 1) 优先让官方命令行做一遍（它懂 pnpm 的记账方式）
    if ($TryCli) {
        $cli = Find-DshCli
        if ($cli) {
            foreach ($t in $targets) {
                $r = Invoke-DshPluginCli -Cli $cli -ProfileName $t.Name -Arguments @('remove', $name)
                if ($r.ExitCode -ne 0) { Write-InstallLog ('官方命令行没能删掉（退出码 ' + $r.ExitCode + '），改用直接清理') 'warn' }
            }
        } else {
            Write-InstallLog '没找到官方命令行，直接清理配置文件' 'warn'
        }
    }

    # 2) 逐个配置目录清干净
    $actionLines = New-Object System.Collections.ArrayList
    $leftLines = New-Object System.Collections.ArrayList
    $anyChange = $false
    foreach ($t in $targets) {
        Write-InstallLog ('处理配置目录：' + $t.Name)
        $r = Remove-PluginFromProfile -PluginName $name -ProfileName $t.Name -InsertIds $insertIds
        foreach ($a in @($r.Removed)) { [void]$actionLines.Add('[' + $t.Name + '] ' + $a); $anyChange = $true }
        foreach ($l in @($r.Left)) { [void]$leftLines.Add($l) }
    }

    # 3) local-plugins 里的副本（别的配置目录还在用就留着）
    $stillUsed = $false
    foreach ($p in @(Get-DshProfiles | Where-Object { $_.Initialized })) {
        try {
            $manifest = Read-ProfileManifest -ProfileDir $p.Dir
            if ($manifest.dependencies -and $manifest.dependencies.PSObject.Properties[$name]) { $stillUsed = $true }
        } catch { }
    }
    foreach ($copy in @(Get-LocalPluginCopyDirs -PluginName $name)) {
        if ($stillUsed) {
            [void]$leftLines.Add('本地副本仍被某个配置目录引用，先保留：' + $copy)
            continue
        }
        try {
            Remove-Item -LiteralPath $copy -Recurse -Force -ErrorAction Stop
            [void]$actionLines.Add('本地副本 ' + $copy)
            $anyChange = $true
        } catch {
            [void]$leftLines.Add('本地副本删不掉：' + $copy)
        }
    }

    # 4) 复核
    Write-InstallLog '复核有没有残留…'
    foreach ($l in @(Find-PluginLeftovers -PluginName $name -Profiles $Profiles)) { if (-not $leftLines.Contains($l)) { [void]$leftLines.Add($l) } }

    foreach ($a in @($actionLines)) { Write-InstallLog ('已清理：' + $a) 'ok' }
    foreach ($l in @($leftLines)) { Write-InstallLog ('还留着：' + $l) 'warn' }

    if (-not $anyChange -and $leftLines.Count -eq 0) {
        Write-InstallLog ('配置里没有找到 ' + $name + '，可能已经卸干净了。') 'warn'
    }
    if ($leftLines.Count -eq 0) {
        Write-InstallLog ('完成：' + $name + ' 已彻底清除，重启 DeepSeek Harness 即可。') 'ok'
    } else {
        Write-InstallLog ('完成，但还有 ' + $leftLines.Count + ' 处没清掉（见上面「还留着」）。') 'warn'
    }

    return [pscustomobject]@{
        Ok      = $true
        Name    = $name
        Actions = $actionLines.ToArray()
        Left    = $leftLines.ToArray()
        Text    = $(if ($leftLines.Count -eq 0) { '已彻底卸载 ' + $name } else { '已卸载 ' + $name + '，还有 ' + $leftLines.Count + ' 处残留' })
    }
}

# ------------------------------------------------------------------ 急救：停用 / 恢复

function Get-DisableStatePath {
    return (Join-Path (Get-DshHomePath) 'plugin-installer-disabled.json')
}

function Read-DisableState {
    $path = Get-DisableStatePath
    $state = @{}
    if (-not (Test-Path -LiteralPath $path)) { return $state }
    try {
        $json = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($prop in $json.PSObject.Properties) {
            $state[$prop.Name] = @($prop.Value)
        }
    } catch { }
    return $state
}

function Write-DisableState {
    param($State)
    $path = Get-DisableStatePath
    $out = [ordered]@{}
    foreach ($k in $State.Keys) { $out[$k] = @($State[$k]) }
    $json = $out | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

<#
  急救停用：只把第三方插件从 bundles（启用清单）里摘掉，并把 cordis.patch.yml
  改名藏起来。磁盘上的文件一个都不动 —— 所以随时能一键恢复。
#>
function Invoke-DisableAllWorkflow {
    param([string[]]$Profiles = @(), [string]$LogFile = $null)
    if ($LogFile) { Set-InstallerLogFile -Path $LogFile }
    Write-InstallLog '开始停用全部第三方插件（急救模式）' 'step'

    $targets = @(Get-DshProfiles | Where-Object { $_.Initialized })
    if (@($Profiles).Count -gt 0) { $targets = @($targets | Where-Object { $Profiles -contains $_.Name }) }
    if ($targets.Count -eq 0) { return [pscustomobject]@{ Ok = $false; Error = '没有可用的配置目录' } }

    $state = Read-DisableState
    $total = 0
    foreach ($t in $targets) {
        try {
            $manifest = Read-ProfileManifest -ProfileDir $t.Dir
        } catch {
            Write-InstallLog ('跳过 ' + $t.Name + '：package.json 读不出来') 'warn'
            continue
        }
        $bundles = @(Get-ProfileBundleList $manifest)
        $third = @($bundles | Where-Object { -not (Test-InternalPlugin $_) })
        if ($third.Count -gt 0) {
            $keep = @($bundles | Where-Object { Test-InternalPlugin $_ })
            Backup-ProfileFile -ProfileDir $t.Dir -FileName 'package.json' | Out-Null
            if ($manifest.dsh -and $manifest.dsh.profile) {
                if ($manifest.dsh.profile.PSObject.Properties['bundles']) { $manifest.dsh.profile.bundles = $keep }
                else { $manifest.dsh.profile | Add-Member -MemberType NoteProperty -Name bundles -Value $keep }
            }
            Write-ProfileManifest -ProfileDir $t.Dir -Manifest $manifest
            $state[$t.Name] = $third
            $total += $third.Count
            Write-InstallLog ('[' + $t.Name + '] 已停用 ' + $third.Count + ' 个：' + ($third -join ', ')) 'ok'
        } else {
            Write-InstallLog ('[' + $t.Name + '] 没有第三方插件在启用清单里') 'warn'
        }

        $patchPath = Join-Path $t.Dir 'cordis.patch.yml'
        $hiddenPath = Join-Path $t.Dir 'cordis.patch.yml.off-plugininstaller'
        if ((Test-Path -LiteralPath $patchPath) -and -not (Test-Path -LiteralPath $hiddenPath)) {
            try {
                Move-Item -LiteralPath $patchPath -Destination $hiddenPath -Force -ErrorAction Stop
                Write-InstallLog ('[' + $t.Name + '] 已临时藏起 cordis.patch.yml') 'ok'
            } catch {
                Write-InstallLog ('[' + $t.Name + '] cordis.patch.yml 改名失败：' + $_.Exception.Message) 'warn'
            }
        }
    }

    [void](Write-DisableState -State $state)
    Write-InstallLog ('完成：共停用 ' + $total + ' 个插件。现在可以启动 DeepSeek Harness 试试。') 'ok'
    return [pscustomobject]@{ Ok = $true; Count = $total; Text = ('已停用 ' + $total + ' 个第三方插件') }
}

function Invoke-RestoreAllWorkflow {
    param([string[]]$Profiles = @(), [string]$LogFile = $null)
    if ($LogFile) { Set-InstallerLogFile -Path $LogFile }
    Write-InstallLog '恢复被急救停用的插件' 'step'

    $state = Read-DisableState
    $targets = @(Get-DshProfiles | Where-Object { $_.Initialized })
    if (@($Profiles).Count -gt 0) { $targets = @($targets | Where-Object { $Profiles -contains $_.Name }) }
    $total = 0

    foreach ($t in $targets) {
        $want = @()
        if ($state.ContainsKey($t.Name)) { $want = @($state[$t.Name]) }
        if ($want.Count -gt 0) {
            try {
                $manifest = Read-ProfileManifest -ProfileDir $t.Dir
                $bundles = New-Object System.Collections.ArrayList
                foreach ($b in @(Get-ProfileBundleList $manifest)) { if (-not $bundles.Contains($b)) { [void]$bundles.Add($b) } }
                $added = 0
                foreach ($w in $want) {
                    if (-not $bundles.Contains($w)) { [void]$bundles.Add($w); $added++ }
                }
                if ($added -gt 0) {
                    Backup-ProfileFile -ProfileDir $t.Dir -FileName 'package.json' | Out-Null
                    if ($manifest.dsh -and $manifest.dsh.profile) {
                        if ($manifest.dsh.profile.PSObject.Properties['bundles']) { $manifest.dsh.profile.bundles = $bundles.ToArray() }
                        else { $manifest.dsh.profile | Add-Member -MemberType NoteProperty -Name bundles -Value $bundles.ToArray() }
                    }
                    Write-ProfileManifest -ProfileDir $t.Dir -Manifest $manifest
                    $total += $added
                    Write-InstallLog ('[' + $t.Name + '] 已恢复 ' + $added + ' 个') 'ok'
                }
            } catch {
                Write-InstallLog ('[' + $t.Name + '] 恢复失败：' + $_.Exception.Message) 'warn'
            }
            $state.Remove($t.Name)
        }

        $patchPath = Join-Path $t.Dir 'cordis.patch.yml'
        $hiddenPath = Join-Path $t.Dir 'cordis.patch.yml.off-plugininstaller'
        if (Test-Path -LiteralPath $hiddenPath) {
            if (Test-Path -LiteralPath $patchPath) {
                Write-InstallLog ('[' + $t.Name + '] 已有新的 cordis.patch.yml，旧的那份保留为 ' + $hiddenPath) 'warn'
            } else {
                try {
                    Move-Item -LiteralPath $hiddenPath -Destination $patchPath -Force -ErrorAction Stop
                    Write-InstallLog ('[' + $t.Name + '] 已恢复 cordis.patch.yml') 'ok'
                } catch {
                    Write-InstallLog ('[' + $t.Name + '] cordis.patch.yml 恢复失败：' + $_.Exception.Message) 'warn'
                }
            }
        }
    }

    [void](Write-DisableState -State $state)
    Write-InstallLog ('完成：共恢复 ' + $total + ' 个插件。') 'ok'
    return [pscustomobject]@{ Ok = $true; Count = $total; Text = ('已恢复 ' + $total + ' 个插件') }
}

<#
  启用 / 停用单个插件（只改 bundles，不删文件）。
  $Enable = $true 加入启用清单，$false 从启用清单移除。
#>
function Invoke-TogglePluginWorkflow {
    param(
        [string]$PluginName,
        [string[]]$Profiles = @(),
        [bool]$Enable = $true,
        [string]$LogFile = $null
    )
    if (-not $PluginName) { return [pscustomobject]@{ Ok = $false; Error = '没有指定插件名' } }
    if ($LogFile) { Set-InstallerLogFile -Path $LogFile }
    $targets = @(Get-DshProfiles | Where-Object { $_.Initialized })
    if (@($Profiles).Count -gt 0) { $targets = @($targets | Where-Object { $Profiles -contains $_.Name }) }
    $changed = 0
    foreach ($t in $targets) {
        try { $manifest = Read-ProfileManifest -ProfileDir $t.Dir } catch { continue }
        $bundles = New-Object System.Collections.ArrayList
        foreach ($b in @(Get-ProfileBundleList $manifest)) { if (-not $bundles.Contains($b)) { [void]$bundles.Add($b) } }
        $has = $bundles.Contains($PluginName)
        if ($Enable -eq $has) { continue }
        if ($Enable) { [void]$bundles.Add($PluginName) } else { [void]$bundles.Remove($PluginName) }
        Backup-ProfileFile -ProfileDir $t.Dir -FileName 'package.json' | Out-Null
        if ($manifest.dsh -and $manifest.dsh.profile) {
            if ($manifest.dsh.profile.PSObject.Properties['bundles']) { $manifest.dsh.profile.bundles = $bundles.ToArray() }
            else { $manifest.dsh.profile | Add-Member -MemberType NoteProperty -Name bundles -Value $bundles.ToArray() }
        }
        Write-ProfileManifest -ProfileDir $t.Dir -Manifest $manifest
        $changed++
        $what = '启用'
        if (-not $Enable) { $what = '停用' }
        Write-InstallLog ('[' + $t.Name + '] 已' + $what + '：' + $PluginName) 'ok'
    }
    $what2 = '启用'
    if (-not $Enable) { $what2 = '停用' }
    return [pscustomobject]@{ Ok = $true; Count = $changed; Text = ($what2 + ' ' + $PluginName + '（影响 ' + $changed + ' 个配置目录）') }
}
