<#
  dsh-skill-core.ps1
  ------------------------------------------------------------------
  DSH 插件安装器 · 技能（Skill）安装引擎

  安装落点遵循 DSH 官方技能发现规则（同一层内 rank 小者优先）：
    100 <项目根>\.dsh\skills
    200 <项目根>\.agents\skills
    300 Config.customSkillDirs
    400 <DSH_HOME>\skills          ← 本安装器写这里
    500 <AGENTS_HOME>\skills
    600 Config.bundledSkillDir

  一个技能是一个目录包：<DSH_HOME>\skills\<name>\SKILL.md（可带 references\、scripts\、assets\ 等
  同级资源）。也支持把单个 .md 文件安装成目录包。

  设计约束（与项目其余部分一致）：
    1. 只接受 UTF-8 文本和普通文件；源目录里的符号链接一律跳过，不解释执行任何内容。
    2. 安装前备份，卸载用「移到备份目录」而不是直接删除，随时能翻回来。
    3. 不覆盖不是本安装器管理的同名目录。
    4. 兼容 Windows PowerShell 5.1。
#>

$script:SkillMarkerName = '.dsh-plugin-installer-skill.json'
$script:SkillMarkerVersion = 2
$script:SkillUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
$script:SkillNamePattern = '^[a-z0-9]+(?:-[a-z0-9]+)*$'
$script:SkillMaxSkillBytes = 256KB
$script:SkillMaxPackageBytes = 64MB
$script:SkillMaxFiles = 4096
$script:SkillMaxDescription = 500
. (Join-Path $PSScriptRoot 'dsh-prompt-archive.ps1')
$script:SkillSkipDirs = @('node_modules', '.git', '.github', '.idea', '.vscode', '.svn', '.hg', '__pycache__', '__MACOSX', '.venv', 'venv')

# ------------------------------------------------------------------ 基础工具

function Test-SkillReparse($Item) {
    return [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Test-SkillName([string]$Name) {
    if ([string]::IsNullOrEmpty($Name)) { return $false }
    return ($Name -cmatch $script:SkillNamePattern) -and ($Name.Length -le 64) -and
        ($Name -notmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])$')
}

function ConvertTo-SkillSlug([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $slug = ($Text.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if ($slug.Length -gt 64) { $slug = $slug.Substring(0, 64).TrimEnd('-') }
    return $slug
}

function Normalize-SkillDescription([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $flat = ($Text -replace '[\x00-\x1f\x7f]+', ' ') -replace '\s{2,}', ' '
    $flat = $flat.Trim()
    if ($flat.Length -gt $script:SkillMaxDescription) { $flat = $flat.Substring(0, $script:SkillMaxDescription).TrimEnd() }
    return $flat
}

function Get-SkillHash([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Test-SkillDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (!$item.PSIsContainer -or (Test-SkillReparse $item)) { throw "不是普通目录（可能是链接）：$Path" }
}

function Write-SkillLog([string]$Message, [string]$Level = 'info') {
    if (Get-Command Write-InstallLog -ErrorAction SilentlyContinue) { Write-InstallLog $Message $Level }
    else { Write-Host $Message }
}

# ------------------------------------------------------------------ 路径

# DSH_HOME 可能是 ~ 或 ~/xxx，统一展开成绝对路径。
function Resolve-SkillHomePath {
    $homeDir = Get-DshHomePath
    if ($homeDir -ceq '~') { $homeDir = $HOME }
    elseif ($homeDir.StartsWith('~/') -or $homeDir.StartsWith('~\')) { $homeDir = Join-Path $HOME $homeDir.Substring(2) }
    return [IO.Path]::GetFullPath($homeDir)
}

function Get-SkillInstallRoot {
    $path = Join-Path (Resolve-SkillHomePath) 'skills'
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($item -and (!$item.PSIsContainer -or (Test-SkillReparse $item))) {
        throw '技能根目录不是普通目录（可能是链接），未做任何改动。'
    }
    return $path
}

# 让界面/命令行能告诉用户「为什么装在这里」「别人装在哪」。
function Get-SkillRootsInfo {
    $rows = [Collections.Generic.List[object]]::new()
    $cwd = $PWD.ProviderPath
    if ([string]::IsNullOrEmpty($cwd)) { $cwd = [IO.Directory]::GetCurrentDirectory() }
    $projectRoot = $cwd
    $probe = $cwd
    while ($probe) {
        if ([IO.Directory]::Exists((Join-Path $probe '.git'))) { $projectRoot = $probe; break }
        $parent = [IO.Path]::GetDirectoryName($probe)
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $probe) { break }
        $probe = $parent
    }
    $agentsHome = if ($env:DSH_AGENTS_HOME) { $env:DSH_AGENTS_HOME } else { Join-Path $HOME '.agents' }
    $rows.Add([pscustomobject]@{ Rank = 100; Source = 'project-dsh'; Note = '当前项目的 .dsh 技能'; Path = (Join-Path $projectRoot '.dsh\skills') })
    $rows.Add([pscustomobject]@{ Rank = 200; Source = 'project-agents'; Note = '当前项目的 .agents 技能'; Path = (Join-Path $projectRoot '.agents\skills') })
    $rows.Add([pscustomobject]@{ Rank = 400; Source = 'user-dsh'; Note = '本安装器写入这里'; Path = (Join-Path (Resolve-SkillHomePath) 'skills') })
    $rows.Add([pscustomobject]@{ Rank = 500; Source = 'user-agents'; Note = '通用 agents 技能'; Path = (Join-Path $agentsHome 'skills') })
    foreach ($row in $rows) {
        $row | Add-Member -NotePropertyName Exists -NotePropertyValue ([IO.Directory]::Exists($row.Path))
    }
    return $rows
}

function New-SkillBackupDir([string]$Leaf) {
    $base = Join-Path (Resolve-SkillHomePath) 'plugin-installer-backups'
    [void][IO.Directory]::CreateDirectory($base)
    Test-SkillDirectory $base
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $run = Join-Path $base ('{0}-{1}' -f $stamp, $suffix)
    [void][IO.Directory]::CreateDirectory($run)
    $dir = Join-Path $run $Leaf
    [void][IO.Directory]::CreateDirectory($dir)
    return $dir
}

# ------------------------------------------------------------------ YAML 头

# 返回 @{ HasFrontMatter; FrontMatter; Body }
function Split-SkillFrontMatter([string]$Text) {
    $pattern = '\A---[ \t]*\r?\n(?<yaml>.*?)\r?\n---[ \t]*(?:\r?\n|\z)'
    $match = [regex]::Match($Text, $pattern, [Text.RegularExpressions.RegexOptions]::Singleline)
    if (!$match.Success) { return [pscustomobject]@{ HasFrontMatter = $false; FrontMatter = ''; Body = $Text } }
    return [pscustomobject]@{
        HasFrontMatter = $true
        FrontMatter    = $match.Groups['yaml'].Value
        Body           = $Text.Substring($match.Length)
    }
}

# 只支持技能元数据用得到的扁平键值（含 > / | 块标量），不做通用 YAML。
function Read-SkillFrontMatter([string]$Yaml) {
    $map = [ordered]@{}
    $lines = @($Yaml -split "\r?\n")
    $i = 0
    while ($i -lt $lines.Count) {
        $line = $lines[$i]
        $i++
        if ($line -match '^\s*(#.*)?$') { continue }
        $match = [regex]::Match($line, '^(?<key>[A-Za-z0-9_.-]+)[ \t]*:[ \t]*(?<value>.*)$')
        if (!$match.Success) { continue }
        $key = $match.Groups['key'].Value
        $value = $match.Groups['value'].Value.Trim()
        if ($value -match '^[>|][+-]?$') {
            $folded = $value.StartsWith('>')
            $block = [Collections.Generic.List[string]]::new()
            while ($i -lt $lines.Count -and ($lines[$i] -match '^[ \t]' -or $lines[$i] -match '^[ \t]*$')) {
                $block.Add($lines[$i].Trim())
                $i++
            }
            while ($block.Count -gt 0 -and $block[$block.Count - 1] -eq '') { $block.RemoveAt($block.Count - 1) }
            $value = if ($folded) { ($block -join ' ').Trim() } else { $block -join "`n" }
        } elseif ($value.Length -ge 2 -and $value[0] -eq '"' -and $value[$value.Length - 1] -eq '"') {
            $inner = $value.Substring(1, $value.Length - 2)
            $value = $inner.Replace('\\', '\').Replace('\"', '"').Replace('\n', "`n").Replace('\t', "`t")
        } elseif ($value.Length -ge 2 -and $value[0] -eq "'" -and $value[$value.Length - 1] -eq "'") {
            $value = $value.Substring(1, $value.Length - 2).Replace("''", "'")
        } else {
            $value = ($value -replace '[ \t]+#[^\r\n]*$', '').Trim()
        }
        $map[$key] = [string]$value
    }
    return $map
}

# 写回时统一用双引号转义，避免冒号、井号、中文标点把 YAML 弄坏。
# 例外：布尔值和数字保持裸写 —— 加上引号会变成字符串，`disable-model-invocation: "false"`
# 在 YAML 解析后是字符串（真值），会把策略键反过来。
function Format-SkillYamlString([string]$Value) {
    if ($null -eq $Value) { $Value = '' }
    $Value = $Value.Trim()
    if ($Value -match '^(?i:true|false)$' -or $Value -match '^-?\d+(\.\d+)?$') { return $Value }
    if ($Value -match '[\r\n]') {
        $body = @($Value -split "\r?\n" | ForEach-Object { '  ' + $_.Trim() }) -join "`n"
        return ">-`n" + $body
    }
    return '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"'
}

function Get-SkillDefaultDescription([string]$Body) {
    if ([string]::IsNullOrWhiteSpace($Body)) { return '' }
    foreach ($raw in ($Body -split "\r?\n")) {
        $line = $raw.Trim()
        if (!$line) { continue }
        if ($line.StartsWith('#') -or $line.StartsWith('```') -or $line.StartsWith('---')) { continue }
        if ($line -match '^([-*+>]|\d+\.)[ \t]') { continue }
        $text = ($line -replace '\[([^\]]+)\]\([^)]*\)', '$1') -replace '[*_`]+', ''
        $text = $text.Trim()
        if ($text.Length -ge 8) {
            if ($text.Length -gt 200) { $text = $text.Substring(0, 200).TrimEnd() }
            return $text
        }
    }
    return ''
}

# ------------------------------------------------------------------ 读取技能源

function Read-SkillText([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or (Test-SkillReparse $item)) { throw "不是普通文件：$Path" }
    if ($item.Length -gt $script:SkillMaxSkillBytes) { throw 'SKILL.md 超过 256 KiB，请精简后再安装。' }
    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -gt $script:SkillMaxSkillBytes) { throw 'SKILL.md 超过 256 KiB，请精简后再安装。' }
    try { $text = $script:SkillUtf8.GetString($bytes).TrimStart([char]0xfeff) }
    catch { throw 'SKILL.md 不是有效的 UTF-8，请转换后再安装。' }
    if ($text.Contains([char]0)) { throw 'SKILL.md 不是纯文本。' }
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'SKILL.md 是空的。' }
    return $text
}

# 解析一份技能文本；返回 @{ Front; Body; Text }
function Parse-SkillDocument([string]$Text) {
    $split = Split-SkillFrontMatter $Text
    $front = if ($split.HasFrontMatter) { Read-SkillFrontMatter $split.FrontMatter } else { [ordered]@{} }
    return [pscustomobject]@{ Front = $front; Body = $split.Body; Text = $Text; HasFrontMatter = $split.HasFrontMatter }
}

# 打包时以「名字/正文/元数据」为准重新读一遍源文件，避免预览和实际写入不一致。
function Read-SkillLive($Candidate) {
    $source = Get-Item -LiteralPath $Candidate.SkillFile -Force -ErrorAction Stop
    if ($source.PSIsContainer -or (Test-SkillReparse $source)) { throw '源文件已变更，请重新选择。' }
    $text = Read-SkillText $Candidate.SkillFile
    $doc = Parse-SkillDocument $text
    $body = $doc.Body.Trim()
    if ([string]::IsNullOrWhiteSpace($body)) { throw '技能正文为空（去掉 YAML 头以后没有内容）。' }
    return [pscustomobject]@{ Front = $doc.Front; Body = $body; Text = $text }
}

function New-SkillCandidate([string]$SkillFile, [string]$Label, [string]$Kind, [string]$SourceDir, [string]$Stage) {
    $text = Read-SkillText $SkillFile
    $doc = Parse-SkillDocument $text
    $front = $doc.Front
    $name = [string]$front['name']
    if ([string]::IsNullOrWhiteSpace($name)) {
        $leaf = Split-Path -Parent $SkillFile
        $name = Split-Path -Leaf ($(if ($Kind -eq 'flat') { $SkillFile } else { $leaf }))
        $name = [IO.Path]::GetFileNameWithoutExtension($name)
    }
    $description = [string]$front['description']
    if ([string]::IsNullOrWhiteSpace($description)) { $description = Get-SkillDefaultDescription $doc.Body }
    $when = [string]$front['whenToUse']
    [pscustomobject]@{
        Kind        = $Kind
        Label       = $Label
        SkillFile   = $SkillFile
        SourceDir   = $SourceDir
        Stage       = $Stage
        Name        = (ConvertTo-SkillSlug $name)
        Description = (Normalize-SkillDescription $description)
        WhenToUse   = (Normalize-SkillDescription $when)
    }
}

function Add-SkillPackageCandidate([string]$Dir, [string]$Root, $Rows, [string]$Stage) {
    $skillFile = Join-Path $Dir 'SKILL.md'
    if (![IO.File]::Exists($skillFile)) { return }
    $label = if ($Dir -ceq $Root) { 'SKILL.md' } else { $Dir.Substring($Root.TrimEnd('\').Length + 1) + '\SKILL.md' }
    $Rows.Add((New-SkillCandidate -SkillFile $skillFile -Label $label -Kind 'package' -SourceDir $Dir -Stage $Stage))
}

# 目录包 + 扁平 .md 一起找；有 SKILL.md 的目录不再向下钻（其中的 md 属于该技能的参考资料）。
function Add-SkillDirectoryCandidates([string]$Root, $Rows, [string]$Stage) {
    Add-SkillPackageCandidate $Root $Root $Rows $Stage
    if ([IO.File]::Exists((Join-Path $Root 'SKILL.md'))) { return }

    $queue = [Collections.Generic.Queue[object]]::new()
    $queue.Enqueue(@($Root, 0))
    $visited = 0
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        $dir = [string]$current[0]
        $depth = [int]$current[1]
        foreach ($entryPath in [IO.Directory]::EnumerateFileSystemEntries($dir)) {
            if ((++$visited) -gt $script:SkillMaxFiles) { throw '目录超过 4096 个条目，请选择更小的范围。' }
            $entry = Get-Item -LiteralPath $entryPath -Force -ErrorAction Stop
            if (Test-SkillReparse $entry) { continue }
            if ($entry.PSIsContainer) {
                if ($depth -ge 3 -or $entry.Name -in $script:SkillSkipDirs) { continue }
                if ([IO.File]::Exists((Join-Path $entry.FullName 'SKILL.md'))) {
                    Add-SkillPackageCandidate $entry.FullName $Root $Rows $Stage
                    continue
                }
                $queue.Enqueue(@($entry.FullName, ($depth + 1)))
            } elseif ($depth -le 2 -and $entry.Extension -in @('.md', '.markdown') -and $entry.Name -ine 'SKILL.md') {
                $text = Read-SkillText $entry.FullName
                $doc = Parse-SkillDocument $text
                if ($doc.HasFrontMatter -and ![string]::IsNullOrWhiteSpace([string]$doc.Front['name']) -and
                    ![string]::IsNullOrWhiteSpace([string]$doc.Front['description'])) {
                    $label = $entry.FullName.Substring($Root.TrimEnd('\').Length + 1)
                    $Rows.Add((New-SkillCandidate -SkillFile $entry.FullName -Label $label -Kind 'flat' -SourceDir $null -Stage $Stage))
                }
            }
        }
    }
}

# 解压单层 ZIP 到临时目录；路径穿越、绝对路径、重名条目一律跳过或拒绝。
function Expand-SkillArchive($Item) {
    if ($Item.Length -gt $script:SkillMaxPackageBytes) { throw 'ZIP 超过 64 MiB，请精简后再安装。' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stage = Join-Path ([IO.Path]::GetTempPath()) ('DSH-Skill-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($stage)
    $zip = $null
    try {
        $zip = [IO.Compression.ZipFile]::OpenRead($Item.FullName)
        if ($zip.Entries.Count -gt $script:SkillMaxFiles) { throw 'ZIP 超过 4096 个条目，请精简后再安装。' }
        $total = 0L
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            if ([string]::IsNullOrEmpty($name) -or $name.EndsWith('/')) { continue }
            $parts = @($name.Split('/') | Where-Object { $_ -ne '' })
            if ($parts.Count -eq 0 -or $parts.Count -gt 8) { continue }
            if ($parts -contains '..' -or $parts -contains '.') { continue }
            if ($name -match '[:\x00-\x1f]') { continue }
            if ($parts | Where-Object { $_ -in $script:SkillSkipDirs }) { continue }
            if (!$seen.Add($name)) { throw "ZIP 内存在重名条目：$name" }
            $total += $entry.Length
            if ($total -gt $script:SkillMaxPackageBytes) { throw 'ZIP 解压后超过 64 MiB，请精简后再安装。' }
            $dest = Join-Path $stage ($parts -join '\')
            $parent = [IO.Path]::GetDirectoryName($dest)
            [void][IO.Directory]::CreateDirectory($parent)
            [void][IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
        }
    } catch {
        Remove-SkillStaging @($stage)
        throw
    } finally {
        if ($zip) { $zip.Dispose() }
    }
    return $stage
}

function Remove-SkillStaging($Candidates) {
    if ($null -eq $Candidates) { return }
    $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($candidate in @($Candidates)) {
        if ($candidate -is [string]) { [void]$paths.Add($candidate) }
        elseif ($candidate.Stage) { [void]$paths.Add([string]$candidate.Stage) }
    }
    foreach ($path in $paths) {
        if ([string]::IsNullOrEmpty($path)) { continue }
        $full = [IO.Path]::GetFullPath($path).TrimEnd('\')
        $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
        # 只删自己创建的临时目录：位置在系统临时目录下，且目录名以 DSH-Skill- 开头。
        if (!([IO.Path]::GetFileName($full)).StartsWith('DSH-Skill-', [StringComparison]::OrdinalIgnoreCase)) { continue }
        if (!([IO.Path]::GetDirectoryName($full)).TrimEnd('\').Equals($temp, [StringComparison]::OrdinalIgnoreCase)) { continue }
        try { if ([IO.Directory]::Exists($full)) { [IO.Directory]::Delete($full, $true) } } catch { }
    }
}

function Get-SkillCandidates([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (Test-SkillReparse $item) { throw '请选择实际文件或目录，不要选择链接。' }
    $rows = [Collections.Generic.List[object]]::new()
    if ($item.PSIsContainer) {
        Add-SkillDirectoryCandidates $item.FullName $rows $null
    } elseif ($item.Extension -ieq '.zip') {
        $releases = @(Get-WrappedPromptDocuments $item.FullName -IncludeSingleMarkdown)
        if ($releases.Count) {
            $stage = Join-Path ([IO.Path]::GetTempPath()) ('DSH-Skill-' + [guid]::NewGuid().ToString('N'))
            try {
                foreach ($release in $releases) {
                    $folder = Join-Path $stage ([string]$rows.Count)
                    [void][IO.Directory]::CreateDirectory($folder)
                    $file = Join-Path $folder ($release.FileName -replace '[^a-zA-Z0-9_.-]', '-')
                    [IO.File]::WriteAllBytes($file, $release.Data)
                    $candidate = New-SkillCandidate -SkillFile $file -Label $release.Label -Kind 'flat' -Stage $stage
                    $candidate | Add-Member -NotePropertyName ImportKind -NotePropertyValue $release.ImportKind
                    $rows.Add($candidate)
                }
            } catch {
                Remove-SkillStaging @($stage)
                throw
            }
        } else {
            $stage = Expand-SkillArchive $item
            try {
                Add-SkillDirectoryCandidates $stage $rows $stage
                if ($rows.Count -eq 0 -or $rows.Count -gt 60) { Remove-SkillStaging @($stage) }
            } catch {
                Remove-SkillStaging @($stage)
                throw
            }
        }
    } elseif ($item.Extension -in @('.md', '.markdown')) {
        $rows.Add((New-SkillCandidate -SkillFile $item.FullName -Label $item.Name -Kind 'flat' -SourceDir $null -Stage $null))
    } else {
        throw '支持技能文件夹、SKILL.md、Markdown 文件或单层 ZIP。'
    }
    if ($rows.Count -eq 0) { throw '没有找到技能：文件夹或 ZIP 里需要有 SKILL.md（或带 name + description 头的 Markdown）。' }
    if ($rows.Count -gt 60) { throw '发现超过 60 个技能，请选择更小的范围。' }
    return @($rows | Sort-Object -Property @{ Expression = { $_.Label } })
}

# ------------------------------------------------------------------ 安装 / 列举 / 卸载

function Invoke-SkillLocked([scriptblock]$Body) {
    $root = Get-SkillInstallRoot
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $key = [Convert]::ToBase64String($sha.ComputeHash($script:SkillUtf8.GetBytes($root.ToUpperInvariant()))) }
    finally { $sha.Dispose() }
    $mutex = [Threading.Mutex]::new($false, ('DSHSkill-' + $key.Replace('/', '_').Replace('+', '-')))
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { throw '另一个安装器正在操作技能目录，请稍后重试。' }
        return (& $Body)
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Write-SkillUtf8([string]$Path, [string]$Text) {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = $script:SkillUtf8.GetBytes($Text)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function Copy-SkillTree([string]$SourceRoot, [string]$TargetRoot) {
    $files = 0
    $bytes = 0L
    $stack = [Collections.Generic.Stack[string]]::new()
    $stack.Push('')
    while ($stack.Count -gt 0) {
        $rel = $stack.Pop()
        $dir = if ($rel) { Join-Path $SourceRoot $rel } else { $SourceRoot }
        foreach ($entryPath in [IO.Directory]::EnumerateFileSystemEntries($dir)) {
            $entry = Get-Item -LiteralPath $entryPath -Force -ErrorAction Stop
            if (Test-SkillReparse $entry) { continue }
            $childRel = if ($rel) { $rel + '\' + $entry.Name } else { $entry.Name }
            if ($entry.PSIsContainer) {
                if ($entry.Name -in $script:SkillSkipDirs) { continue }
                [void][IO.Directory]::CreateDirectory((Join-Path $TargetRoot $childRel))
                $stack.Push($childRel)
            } else {
                $files++
                if ($files -gt $script:SkillMaxFiles) { throw "技能包含超过 $($script:SkillMaxFiles) 个文件，请精简后再安装。" }
                $bytes += $entry.Length
                if ($bytes -gt $script:SkillMaxPackageBytes) { throw '技能文件合计超过 64 MiB，请精简后再安装。' }
                [IO.File]::Copy($entry.FullName, (Join-Path $TargetRoot $childRel), $true)
            }
        }
    }
    return [pscustomobject]@{ Files = $files; Bytes = $bytes }
}

# DSH v0.2.2-rc.5+ registers one built-in office skill instead of the former
# office-docx / office-pptx / office-xlsx trio. These IDs remain valid for
# user-authored skills; report the built-in-name overlap without changing or
# deleting user data.
$script:DshBuiltInSkillAliases = @{
    'office-docx' = 'office'
    'office-pptx' = 'office'
    'office-xlsx' = 'office'
}

function Get-DshBuiltInSkillNotice([string]$Name) {
    if ($script:DshBuiltInSkillAliases.ContainsKey($Name)) {
        return "DSH 新版已将内置技能 $Name 合并到 office；此用户技能仍会安装，但不再覆盖内置 Office 指导。需要内置指导时请使用 DSH 的 office 技能。"
    }
    return ''
}

function Get-SkillRecord([string]$Name) {
    if (!(Test-SkillName $Name)) { return }
    $dir = Join-Path (Get-SkillInstallRoot) $Name
    $item = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    if (!$item -or !$item.PSIsContainer -or (Test-SkillReparse $item)) { return }
    $skillPath = Join-Path $dir 'SKILL.md'
    $markerPath = Join-Path $dir $script:SkillMarkerName
    $meta = $null
    $marker = Get-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
    if ($marker -and !$marker.PSIsContainer -and !(Test-SkillReparse $marker) -and $marker.Length -le 16KB) {
        try { $meta = [IO.File]::ReadAllText($marker.FullName, $script:SkillUtf8) | ConvertFrom-Json -ErrorAction Stop }
        catch { $meta = $null }
    }
    $managed = $false
    if ($meta -and $meta.version -eq $script:SkillMarkerVersion -and $meta.name -ceq $Name -and
        ([string]$meta.sha256) -match '\A[0-9A-F]{64}\z') { $managed = $true }
    $skill = Get-Item -LiteralPath $skillPath -Force -ErrorAction SilentlyContinue
    $state = '已安装'
    if (!$skill -or $skill.PSIsContainer -or (Test-SkillReparse $skill)) { $state = '缺失 SKILL.md' }
    elseif ($managed) {
        try {
            if ((Get-FileHash -LiteralPath $skillPath).Hash -ne $meta.sha256) { $state = '已修改' }
        } catch { $state = '无法校验' }
    }
    if (!$managed) { $state = '外部（不受管理）' }
    $markerOut = $null
    if ($meta) { $markerOut = $markerPath }
    $description = ''
    $source = ''
    $sourceKind = ''
    $installedAt = ''
    $files = 0
    $bytes = 0L
    if ($meta) {
        if ($meta.description) { $description = [string]$meta.description }
        if ($meta.source) { $source = [string]$meta.source }
        if ($meta.sourceKind) { $sourceKind = [string]$meta.sourceKind }
        if ($meta.installedAt) { $installedAt = [string]$meta.installedAt }
        if ($meta.files) { $files = [int]$meta.files }
        if ($meta.bytes) { $bytes = [long]$meta.bytes }
    }
    [pscustomobject]@{
        Name        = $Name
        Managed     = $managed
        State       = $state
        Dir         = $dir
        Path        = $skillPath
        Marker      = $markerOut
        Description = $description
        Source      = $source
        SourceKind  = $sourceKind
        InstalledAt = $installedAt
        Files       = $files
        Bytes       = $bytes
    }
}

function Get-InstalledSkills {
    $root = Get-SkillInstallRoot
    if (![IO.Directory]::Exists($root)) { return }
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($dir in [IO.Directory]::GetDirectories($root)) {
        $item = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
        if (!$item -or (Test-SkillReparse $item)) { continue }
        if ($item.Name.StartsWith('.')) { continue }
        $hasSkill = [IO.File]::Exists((Join-Path $dir 'SKILL.md'))
        $hasMarker = [IO.File]::Exists((Join-Path $dir $script:SkillMarkerName))
        if (!$hasSkill -and !$hasMarker) { continue }
        $record = Get-SkillRecord $item.Name
        if ($record) {
            $notice = Get-DshBuiltInSkillNotice $record.Name
            if ($notice) { $record | Add-Member -NotePropertyName CompatibilityNotice -NotePropertyValue $notice }
            $rows.Add($record)
        }
    }
    foreach ($file in [IO.Directory]::GetFiles($root, '*.md')) {
        $record = Get-SkillFlatRecord $file
        if ($record) { $rows.Add($record) }
    }
    return @($rows | Sort-Object -Property Name)
}

function Get-SkillFlatRecord([string]$File) {
    $item = Get-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue
    if (!$item -or $item.PSIsContainer -or (Test-SkillReparse $item)) { return }
    $name = ConvertTo-SkillSlug ([IO.Path]::GetFileNameWithoutExtension($item.Name))
    if (!(Test-SkillName $name)) { return }
    [pscustomobject]@{
        Name        = $name
        Managed     = $false
        State       = '外部（单文件技能）'
        Dir         = $null
        Path        = $item.FullName
        Marker      = $null
        Description = ''
        Source      = ''
        SourceKind  = 'flat'
        InstalledAt = ''
        Files       = 1
        Bytes       = $item.Length
    }
}

function Install-Skill($Candidate, [string]$Name, [string]$Description, [string]$WhenToUse, [switch]$Overwrite) {
    if (!$Candidate) { throw '请先选择要安装的技能。' }
    $slug = ConvertTo-SkillSlug $Name
    if (!(Test-SkillName $slug)) {
        throw '技能 ID 须为 1–64 位小写字母、数字和单连字符，且不能用 Windows 保留名（con、nul 等）。'
    }
    $summary = Normalize-SkillDescription $Description
    if ([string]::IsNullOrWhiteSpace($summary)) {
        throw '缺少描述：DSH 的技能列表只显示 ID 和描述，请补一句这个技能做什么。'
    }
    $compatibilityNotice = Get-DshBuiltInSkillNotice $slug
    if ($compatibilityNotice) { Write-SkillLog $compatibilityNotice 'warn' }
    $when = Normalize-SkillDescription $WhenToUse
    $root = Get-SkillInstallRoot
    $candidate = $Candidate
    $target = Join-Path $root $slug

    $result = Invoke-SkillLocked {
        [void][IO.Directory]::CreateDirectory($root)
        Test-SkillDirectory $root

        $existing = Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        if ($existing) {
            if (!$existing.PSIsContainer) { throw "同名文件已存在：$target" }
            $record = Get-SkillRecord $slug
            if (!$record -or !$record.Managed) {
                throw "已有同名技能目录但不是本安装器安装的：$target`n请先手动移走或改名，安装器不会覆盖别人的文件。"
            }
            if (!$Overwrite) { throw "已安装同名技能 $slug。要替换请勾选「覆盖」（会先备份），或先卸载旧版。" }
        }

        $live = Read-SkillLive $candidate

        # 重新拼 YAML 头：name / description / whenToUse 由安装器统一写，其余键原样保留。
        $builder = [Text.StringBuilder]::new()
        [void]$builder.Append("---`n")
        [void]$builder.Append('name: ' + (Format-SkillYamlString $slug) + "`n")
        [void]$builder.Append('description: ' + (Format-SkillYamlString $summary) + "`n")
        if (![string]::IsNullOrWhiteSpace($when)) { [void]$builder.Append('whenToUse: ' + (Format-SkillYamlString $when) + "`n") }
        foreach ($key in $live.Front.Keys) {
            if ($key -in @('name', 'description', 'whenToUse', 'when-to-use')) { continue }
            [void]$builder.Append($key + ': ' + (Format-SkillYamlString ([string]$live.Front[$key])) + "`n")
        }
        [void]$builder.Append("---`n`n")
        [void]$builder.Append($live.Body + "`n")
        $content = $builder.ToString()

        $stage = Join-Path $root ('.dsh-skill-stage-' + [guid]::NewGuid().ToString('N'))
        $copied = $null
        try {
            [void][IO.Directory]::CreateDirectory($stage)
            if ($candidate.Kind -eq 'package' -and $candidate.SourceDir) {
                $copied = Copy-SkillTree $candidate.SourceDir $stage
            } else {
                $copied = [pscustomobject]@{ Files = 0; Bytes = 0 }
            }
            Write-SkillUtf8 (Join-Path $stage 'SKILL.md') $content
            $skillBytes = $script:SkillUtf8.GetBytes($content)
            $meta = [ordered]@{
                version    = $script:SkillMarkerVersion
                name       = $slug
                description = $summary
                source     = [string]$candidate.SkillFile
                sourceKind = [string]$candidate.Kind
                label      = [string]$candidate.Label
                installedAt = (Get-Date).ToString('s')
                installer  = 'dsh-plugin-installer'
                files      = ([int]$copied.Files + 1)
                bytes      = ([long]$copied.Bytes + $skillBytes.Length)
                sha256     = (Get-SkillHash $skillBytes)
            }
            Write-SkillUtf8 (Join-Path $stage $script:SkillMarkerName) ($meta | ConvertTo-Json -Depth 4)

            $backup = $null
            if ($existing) {
                $backupDir = New-SkillBackupDir 'skills'
                $backup = Join-Path $backupDir $slug
                [IO.Directory]::Move($target, $backup)
            }
            try {
                [IO.Directory]::Move($stage, $target)
            } catch {
                if ($backup -and [IO.Directory]::Exists($backup) -and ![IO.Directory]::Exists($target)) {
                    [IO.Directory]::Move($backup, $target)
                }
                throw
            }
            [pscustomobject]@{
                Name   = $slug
                Path   = $target
                Files  = ([int]$copied.Files + 1)
                Bytes  = ([long]$copied.Bytes + $skillBytes.Length)
                Backup = $backup
                Source = [string]$candidate.SkillFile
            }
        } finally {
            if ([IO.Directory]::Exists($stage)) { try { [IO.Directory]::Delete($stage, $true) } catch { } }
        }
    }
    Write-SkillLog ('技能已安装：' + $result.Name + ' -> ' + $result.Path) 'ok'
    return $result
}

function Uninstall-Skill([string]$Name, [switch]$AllowUnmanaged) {
    $slug = ConvertTo-SkillSlug $Name
    if (!(Test-SkillName $slug)) { throw '技能 ID 不合法。' }
    $root = Get-SkillInstallRoot
    if (![IO.Directory]::Exists($root)) { throw '还没有安装任何技能。' }
    $result = Invoke-SkillLocked {
        $record = Get-SkillRecord $slug
        if ($record -and $record.Dir) {
            if (!$record.Managed -and !$AllowUnmanaged) {
                throw '该技能目录不是本安装器安装的，未做任何改动。确认要移走请勾选「连带外部技能」。'
            }
            $trash = New-SkillBackupDir 'skills-trash'
            $dest = Join-Path $trash $slug
            [IO.Directory]::Move($record.Dir, $dest)
            Write-SkillLog ('技能已移入备份：' + $dest) 'ok'
            return $dest
        }
        $flat = Join-Path $root ($slug + '.md')
        $file = Get-Item -LiteralPath $flat -Force -ErrorAction SilentlyContinue
        if ($file -and !$file.PSIsContainer -and !(Test-SkillReparse $file)) {
            if (!$AllowUnmanaged) { throw '该单文件技能不是本安装器安装的，未做任何改动。' }
            $trash = New-SkillBackupDir 'skills-trash'
            $dest = Join-Path $trash ($slug + '.md')
            [IO.File]::Move($flat, $dest)
            Write-SkillLog ('技能已移入备份：' + $dest) 'ok'
            return $dest
        }
        throw "未找到技能 $slug。"
    }
    return $result
}

# 给界面用：把「装/不装得上」的原因一次说清。
function Test-SkillReady($Candidate, [string]$Name, [string]$Description) {
    $problems = [Collections.Generic.List[string]]::new()
    $slug = ConvertTo-SkillSlug $Name
    if (!(Test-SkillName $slug)) { $problems.Add('技能 ID 须为 1–64 位小写字母、数字和单连字符。') }
    if ([string]::IsNullOrWhiteSpace((Normalize-SkillDescription $Description))) { $problems.Add('需要一句描述，DSH 的技能列表靠它让模型判断该不该用。') }
    if ($Candidate -and $Candidate.SkillFile) {
        try { [void](Read-SkillLive $Candidate) } catch { $problems.Add($_.Exception.Message) }
    }
    return [pscustomobject]@{ Ok = ($problems.Count -eq 0); Problems = @($problems); Name = $slug }
}
