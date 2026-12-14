# Prompt packages are plain text, never scripts or npm packages.
. (Join-Path $PSScriptRoot 'dsh-prompt-archive.ps1')
$script:PromptMaxBytes = 256KB
$script:PromptMarker = '.dsh-plugin-installer-prompt.json'
$script:PromptUtf8 = New-Object System.Text.UTF8Encoding($false, $true)

function Test-PromptReparse($Item) {
    return [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Get-PromptSkillsRoot {
    $path = Join-Path (Get-DshHomePath) 'skills'
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($item -and (!$item.PSIsContainer -or (Test-PromptReparse $item))) {
        throw '技能根目录不是普通目录（可能是链接），未做任何改动。'
    }
    return $path
}

function Test-PromptSlug([string]$Slug) {
    return $Slug -cmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$' -and $Slug.Length -le 64 -and
        $Slug -notmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])$'
}

function Get-PromptCandidates([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (Test-PromptReparse $item) { throw '请选择实际文件或目录，不要选择链接。' }
    $rows = [Collections.Generic.List[object]]::new()
    $extensions = @('.md', '.markdown', '.txt', '.text', '.prompt')
    $skipDirs = @('node_modules', '.git', '.github', '__MACOSX')
    if ($item.PSIsContainer) {
        $q = [Collections.Generic.Queue[object]]::new()
        $q.Enqueue(@($item.FullName, 0))
        $visited = 0
        while ($q.Count -gt 0) {
            $dir = $q.Dequeue()
            foreach ($pathName in [IO.Directory]::EnumerateFileSystemEntries($dir[0])) {
                if ((++$visited) -gt 4096) { throw '目录超过 4096 个条目。请选择更小的子目录或单个文件。' }
                $child = Get-Item -LiteralPath $pathName -Force -ErrorAction Stop
                if (Test-PromptReparse $child) { continue }
                if ($child.PSIsContainer) {
                    if ($dir[1] -lt 6 -and $child.Name -notin $skipDirs) { $q.Enqueue(@($child.FullName, ($dir[1] + 1))) }
                } elseif ($child.Extension -in $extensions) {
                    $rows.Add([pscustomobject]@{ Label = $child.FullName.Substring($item.FullName.TrimEnd('\').Length + 1); Path = $child.FullName; Entry = $null; Bytes = $child.Length })
                }
            }
        }
    } elseif ($item.Extension -eq '.zip') {
        $releases = @(Get-WrappedPromptDocuments $item.FullName)
        if ($releases.Count) { return $releases }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($item.FullName)
        try {
            if ($zip.Entries.Count -gt 4096) { throw 'ZIP 超过 4096 个条目。请先选出所需文本。' }
            $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($entry in $zip.Entries) {
                $label = $entry.FullName.Replace('\','/')
                $parts = $label.Split('/')
                if ($parts.Count -gt 7 -or !$entry.Name -or $parts -contains '..' -or $parts -contains '.' -or
                    @($parts | Where-Object { !$_ -or $_ -in $skipDirs }).Count -gt 0 -or $label -match '[:\x00-\x1f]') { continue }
                if ([IO.Path]::GetExtension($parts[-1]) -notin $extensions) { continue }
                if (!$names.Add($label)) { throw "ZIP 内存在重名文档：$label" }
                $rows.Add([pscustomobject]@{ Label = $label; Path = $item.FullName; Entry = $entry.FullName; Bytes = $entry.Length })
            }
        } finally { $zip.Dispose() }
    } elseif ($item.Extension -in $extensions) {
        $rows.Add([pscustomobject]@{ Label = $item.Name; Path = $item.FullName; Entry = $null; Bytes = $item.Length })
    } else { throw '支持 Markdown、纯文本、文件夹或 ZIP。' }
    if (!$rows.Count) { throw '未找到提示词文本。请单独选择发布版 ZIP，或解压后选择要导入的 Markdown。' }
    if ($rows.Count -gt 80) { throw '发现超过 80 份文档，请选择更小的范围。' }
    $rows | Sort-Object @{ Expression = {
        $stem = [IO.Path]::GetFileNameWithoutExtension($_.Label.Replace('/','\'))
        if ($stem -eq 'skill') { 0 } elseif ($stem -match '^(readme|changelog|license|contributing|example|test)([-_.]|$)') { 2 } else { 1 }
    } }, Label
}

function Read-PromptCandidate($Candidate) {
    if ($Candidate.Bytes -gt $script:PromptMaxBytes) { throw '文档超过 256 KiB，请缩短后再导入。' }
    $zip = $null; $stream = $null
    $memory = [IO.MemoryStream]::new()
    try {
        if ($Candidate.PSObject.Properties['Data']) {
            $memory.Write($Candidate.Data, 0, $Candidate.Data.Length)
        } else {
            $item = Get-Item -LiteralPath $Candidate.Path -Force -ErrorAction Stop
            if ($item.PSIsContainer -or (Test-PromptReparse $item)) { throw '源文件已变更，请重新选择。' }
            if ($Candidate.Entry) {
                if ($item.Length -gt 64MB) { throw 'ZIP 已变更，请重新选择。' }
                $zip = [IO.Compression.ZipFile]::OpenRead($item.FullName)
                if ($zip.Entries.Count -gt 4096) { throw 'ZIP 已变更，请重新选择。' }
                $matches = @($zip.Entries | Where-Object { $_.FullName -ceq $Candidate.Entry })
                if ($matches.Count -ne 1 -or $matches[0].Length -ne $Candidate.Bytes) { throw 'ZIP 已变更，请重新选择。' }
                $stream = $matches[0].Open()
            } else { $stream = [IO.File]::OpenRead($item.FullName) }
            $buffer = New-Object byte[] 8192
            while (($n = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                if (($memory.Length + $n) -gt $script:PromptMaxBytes) { throw '文档超过 256 KiB，请缩短后再导入。' }
                $memory.Write($buffer, 0, $n)
            }
        }
        try { $text = $script:PromptUtf8.GetString($memory.ToArray()).TrimStart([char]0xfeff) }
        catch { throw '文档不是有效的 UTF-8，请转换为 UTF-8 后再导入。' }
        if ([string]::IsNullOrWhiteSpace($text) -or $text.Contains([char]0)) { throw '文档为空或不是纯文本。' }
        $name = [IO.Path]::GetFileNameWithoutExtension($Candidate.Label.Replace('/','\'))
        if ([IO.Path]::GetFileName($Candidate.Label.Replace('/','\')) -ieq 'SKILL.md') {
            $header = [regex]::Match($text, '\A---[ \t]*\r?\n(?<yaml>.*?)\r?\n---[ \t]*(?:\r?\n|\z)', 'Singleline')
            if ($header.Success) {
                $nm = [regex]::Match($header.Groups['yaml'].Value, '(?m)^name:[ \t]*(?:"([a-z0-9-]+)"|''([a-z0-9-]+)''|([a-z0-9-]+))[ \t]*(?:#[^\r\n]*)?\r?$')
                if ($nm.Success) { $name = $nm.Groups[1].Value + $nm.Groups[2].Value + $nm.Groups[3].Value }
                $text = $text.Substring($header.Length).TrimStart([char]13, [char]10)
            }
        }
        if ([string]::IsNullOrWhiteSpace($text)) { throw '文档没有可以导入的正文。' }
        $name = ($name.ToLowerInvariant() -replace '[^a-z0-9]+','-').Trim('-')
        if ($name.Length -gt 64) { $name = $name.Substring(0,64).TrimEnd('-') }
        if (!(Test-PromptSlug $name)) { $name = 'prompt-' + [guid]::NewGuid().ToString('N').Substring(0,8) }
        [pscustomobject]@{ Name = $name; Text = $text; Label = $Candidate.Label }
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($zip) { $zip.Dispose() }
        $memory.Dispose()
    }
}

$script:PromptGlobalLimit = 64KB
$script:PromptMarkerPrefix = '<!-- dsh-plugin-installer:prompt:'

function Get-PromptGlobalPath {
    $homeDir = Get-DshHomePath
    if ($homeDir -ceq '~') { $homeDir = $HOME }
    elseif ($homeDir.StartsWith('~/') -or $homeDir.StartsWith('~\')) { $homeDir = Join-Path $HOME $homeDir.Substring(2) }
    return (Join-Path ([IO.Path]::GetFullPath($homeDir)) 'AGENTS.md')
}

function Test-PromptDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (!$item.PSIsContainer -or (Test-PromptReparse $item)) { throw "不是普通目录（可能是链接）：$Path" }
}

function Read-PromptGlobalFile([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or (Test-PromptReparse $item)) { throw 'AGENTS.md 不是普通文件（可能是链接），未做任何改动。' }
    if ($item.Length -gt 1MB) { throw 'AGENTS.md 超过 1 MiB，请先手动整理后再操作。' }
    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -gt 1MB) { throw 'AGENTS.md 超过 1 MiB，请先手动整理后再操作。' }
    try { $source = $script:PromptUtf8.GetString($bytes) } catch { throw 'AGENTS.md 不是有效的 UTF-8，未做任何改动。' }
    if ($source.Contains([char]0)) { throw 'AGENTS.md 不是纯文本，未做任何改动。' }
    return $source
}

function Get-PromptGlobalBlocks([string]$Text) {
    $open = $null
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $pattern = '(?m)^[ \t]*<!-- dsh-plugin-installer:prompt:[^\r\n]*\r?$'
    foreach ($line in [regex]::Matches($Text, $pattern)) {
        $marker = [regex]::Match($line.Value, '\A<!-- dsh-plugin-installer:prompt:([a-z0-9-]+):(begin|end) -->\r?\z')
        $name = $marker.Groups[1].Value
        if (!$marker.Success -or !(Test-PromptSlug $name)) { throw 'AGENTS.md 有损坏的提示词包标记，未做任何改动。' }
        if ($marker.Groups[2].Value -ceq 'begin') {
            if ($open -or !$seen.Add($name)) { throw 'AGENTS.md 有嵌套或重名的提示词包标记，未做任何改动。' }
            $open = $line
            $openName = $name
        } else {
            if (!$open -or $name -cne $openName) { throw 'AGENTS.md 有不配对的提示词包标记，未做任何改动。' }
            $start = $open.Index
            # An appended block owns its preceding blank separator and its final LF.
            if ($start -ge 2 -and $Text.Substring($start - 2, 2) -ceq "`n`n") { $start -= 2 }
            $end = $line.Index + $line.Length
            if ($end -lt $Text.Length -and $Text[$end] -eq "`n") { $end++ }
            [pscustomobject]@{ Name = $name; Start = $start; End = $end }
            $open = $null
        }
    }
    if ($open) { throw 'AGENTS.md 有未闭合的提示词包标记，未做任何改动。' }
}

function Get-InstalledPromptGlobals {
    $path = Get-PromptGlobalPath
    if (!(Test-Path -LiteralPath $path -ErrorAction Stop)) { return }
    Test-PromptDirectory (Split-Path -Parent $path)
    $text = (Read-PromptGlobalFile $path).TrimStart([char]0xfeff)
    foreach ($block in @(Get-PromptGlobalBlocks $text)) {
        [pscustomobject]@{ Name = $block.Name; State = '已安装'; Path = $path }
    }
}

function Save-PromptGlobalFile([string]$Path, [string]$Old, [string]$New, [bool]$Exists) {
    $homeDir = Split-Path -Parent $Path
    $id = [guid]::NewGuid().ToString('N')
    $stage = Join-Path $homeDir ('.prompt-import-' + $id + '.tmp')
    try {
        $stream = [IO.File]::Open($stage, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $bytes = $script:PromptUtf8.GetBytes($New)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        if ($Exists) {
            $base = Join-Path $homeDir 'plugin-installer-backups'
            [void][IO.Directory]::CreateDirectory($base)
            Test-PromptDirectory $base
            $run = Join-Path $base ('{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $id)
            $backupDir = Join-Path $run 'prompts'
            [void][IO.Directory]::CreateDirectory($backupDir)
            $backup = Join-Path $backupDir 'AGENTS.md'
            if ((Read-PromptGlobalFile $Path) -cne $Old) { throw 'AGENTS.md 在操作期间发生变化，请刷新后重试。' }
            [IO.File]::Replace($stage, $Path, $backup)
        } else {
            [IO.File]::Move($stage, $Path)
        }
    } finally {
        [IO.File]::Delete($stage)
    }
}

function Update-PromptGlobalFile([string]$Name, [string]$Body, [switch]$Remove) {
    if (!(Test-PromptSlug $Name)) { throw '提示词包 ID 须为 1–64 位小写字母、数字和单连字符，不能用 Windows 保留名。' }
    if (!$Remove -and ([string]::IsNullOrWhiteSpace($Body) -or $Body.Contains([char]0) -or
        $Body.IndexOf($script:PromptMarkerPrefix, [StringComparison]::OrdinalIgnoreCase) -ge 0)) { throw '正文为空、不是纯文本或包含保留的安装器标记。' }
    $path = Get-PromptGlobalPath
    $homeDir = Split-Path -Parent $path
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $key = [Convert]::ToBase64String($sha.ComputeHash($script:PromptUtf8.GetBytes($path.ToUpperInvariant()))) } finally { $sha.Dispose() }
    $mutex = [Threading.Mutex]::new($false, ('DSHPrompt-' + $key.Replace('/','_')))
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(3000) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { throw '另一个安装器正在操作提示词包，请稍后重试。' }
        if (!$Remove) { [void][IO.Directory]::CreateDirectory($homeDir) }
        Test-PromptDirectory $homeDir
        $exists = Test-Path -LiteralPath $path -ErrorAction Stop
        $source = if ($exists) { Read-PromptGlobalFile $path } else { '' }
        $bom = if ($source.StartsWith([string][char]0xfeff, [StringComparison]::Ordinal)) { [string][char]0xfeff } else { '' }
        $text = $source.Substring($bom.Length)
        $record = @(Get-PromptGlobalBlocks $text | Where-Object Name -CEQ $Name)
        if ($Remove) {
            if (!$record.Count) { throw '未找到由安装器管理的全局提示词包。' }
            $next = $text.Remove($record[0].Start, $record[0].End - $record[0].Start)
        } else {
            if ($record.Count) { throw '已有同 ID 的提示词包。若要替换，请先卸载旧包。' }
            $prefix = if ($text.Length) { "`n`n" } else { '' }
            $tag = $script:PromptMarkerPrefix + $Name
            $next = $text + $prefix + "${tag}:begin -->`n" + $Body + "`n${tag}:end -->`n"
            if ($script:PromptUtf8.GetByteCount($bom + $next) -gt $script:PromptGlobalLimit) {
                throw '安装后 AGENTS.md 将超过 64 KiB，可能无法被 DSH 默认全局指令预算完整加载。请缩短提示词或整理已有内容。'
            }
        }
        Save-PromptGlobalFile $path $source ($bom + $next) $exists
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    return $path
}

function Install-PromptGlobal($Preview, [string]$Name) {
    return (Update-PromptGlobalFile $Name $Preview.Text)
}

function Uninstall-PromptGlobal([string]$Name) {
    [void](Update-PromptGlobalFile $Name -Remove)
}

# Version 1.2.0 prompt skills are supported only for cleanup.

function Get-PromptSkillRecord([string]$Name) {
    if (!(Test-PromptSlug $Name)) { return }
    $dir = Join-Path (Get-PromptSkillsRoot) $Name
    $item = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    if (!$item -or !$item.PSIsContainer -or (Test-PromptReparse $item)) { return }
    $marker = Get-Item -LiteralPath (Join-Path $dir $script:PromptMarker) -Force -ErrorAction SilentlyContinue
    if (!$marker -or $marker.PSIsContainer -or (Test-PromptReparse $marker) -or $marker.Length -gt 16KB) { return }
    try { $meta = [IO.File]::ReadAllText($marker.FullName, $script:PromptUtf8) | ConvertFrom-Json -ErrorAction Stop } catch { return }
    if ($meta.version -ne 1 -or $meta.name -cne $Name -or $meta.sha256 -notmatch '\A[0-9A-F]{64}\z') { return }
    $path = Join-Path $dir 'SKILL.md'
    $skill = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    $state = if (!$skill) { '缺失' } elseif ($skill.PSIsContainer -or (Test-PromptReparse $skill) -or
        $skill.Length -gt ($script:PromptMaxBytes + 2KB) -or (Get-FileHash -LiteralPath $path).Hash -ne $meta.sha256) { '已修改' } else { '已安装' }
    [pscustomobject]@{ Name = $Name; State = $state; Path = $path; Dir = $dir; Marker = $marker.FullName; Source = $meta.source }
}

function Get-InstalledPromptSkills {
    $base = Get-PromptSkillsRoot
    if (![IO.Directory]::Exists($base)) { return }
    Get-ChildItem -LiteralPath $base -Directory -Force | ForEach-Object { Get-PromptSkillRecord $_.Name } | Sort-Object Name
}

function Uninstall-PromptSkill([string]$Name) {
    $record = Get-PromptSkillRecord $Name
    if (!$record) { throw '未找到由本安装器管理的技能。' }
    if ($record.State -eq '已修改') { throw "技能已修改，未删除任何内容。请先手动备份并移走该文件：$($record.Path)" }
    if ($record.State -eq '已安装') { [IO.File]::Delete($record.Path) }
    [IO.File]::Delete($record.Marker)
    if (@([IO.Directory]::EnumerateFileSystemEntries($record.Dir)).Count -eq 0) {
        [IO.Directory]::Delete($record.Dir, $false)
    }
}
