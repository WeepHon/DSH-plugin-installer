# Read prompt-only releases and GitHub source archives without extracting project files.
function Get-PromptArchiveFiles($Archive) {
    if ($Archive.Entries.Count -gt 4096) { throw 'ZIP 超过 4096 个条目。' }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Archive.Entries) {
        $name = $entry.FullName.Replace('\', '/')
        $parts = $name.Split('/')
        if (!$entry.Name -or $name.EndsWith('/') -or $name -match '[:\x00-\x1f]' -or
            @($parts | Where-Object { !$_ -or $_ -in @('.', '..', '__MACOSX', '.git', '.github', '.DS_Store') -or $_.StartsWith('._') }).Count) { continue }
        if (!$names.Add($name)) { throw "ZIP 内存在重名文件：$name" }
        [pscustomobject]@{ Name = $name; Entry = $entry }
    }
}

function Read-PromptArchiveBytes($Entry, [int]$Limit) {
    if ($Entry.Length -gt $Limit) { throw "ZIP 中的文件超过导入大小限制：$($Entry.FullName)" }
    $memory = [IO.MemoryStream]::new()
    $stream = $Entry.Open()
    try {
        $buffer = New-Object byte[] 8192
        while (($count = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            if ($memory.Length + $count -gt $Limit) { throw "ZIP 中的文件超过导入大小限制：$($Entry.FullName)" }
            $memory.Write($buffer, 0, $count)
        }
        return ,$memory.ToArray()
    } finally {
        $stream.Dispose()
        $memory.Dispose()
    }
}

function Get-ReleasePromptDocument($Files, [string]$Prefix, [string]$ImportKind) {
    if ($Files.Count -ne 1) { return }
    $file = $Files[0]
    $leaf = [IO.Path]::GetFileName($file.Name)
    if ($leaf -notmatch '\.(md|markdown)$' -or $leaf -match '^(README|CHANGELOG|LICENSE|CONTRIBUTING)([-_.]|$)' -or $leaf -ieq 'SKILL.md') { return }
    [pscustomobject]@{
        Label = $Prefix + $file.Name
        FileName = $leaf
        Bytes = $file.Entry.Length
        Data = Read-PromptArchiveBytes $file.Entry 256KB
        ImportKind = $ImportKind
    }
}

function Get-WrappedPromptDocuments([string]$Path, [switch]$IncludeSingleMarkdown) {
    if ((Get-Item -LiteralPath $Path -ErrorAction Stop).Length -gt 64MB) { throw 'ZIP 超过 64 MiB。' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $files = @(Get-PromptArchiveFiles $archive)
        $manifest = @($files | Where-Object Name -match '^(?:gpt-[^/]*/)?codex-instruct\.py$')
        $releaseFiles = @()
        if ($manifest.Count -eq 1) {
            $root = $manifest[0].Name -replace 'codex-instruct\.py$', ''
            $releaseFiles = @($files | Where-Object Name -match ('^' + [regex]::Escape($root) + 'gpt-[^/]+\.zip$'))
            if (!$releaseFiles.Count) { throw '检测到 gpt-instruct 源码，但没有找到发布版 ZIP。请选择单独下载的发布包。' }
            $kind = 'repository'
        } elseif ($files.Count -eq 1 -and $files[0].Name -match '\.zip$') {
            $releaseFiles = $files
            $kind = 'wrapped'
        } elseif ($IncludeSingleMarkdown) {
            Get-ReleasePromptDocument $files '' 'markdown'
        }
        if (!$releaseFiles.Count) { return }
        if ($releaseFiles.Count -gt 16) { throw '发现超过 16 个内层发布包，请单独选择一个发布 ZIP。' }
        $found = $false
        foreach ($release in $releaseFiles) {
            $bytes = Read-PromptArchiveBytes $release.Entry 4MB
            $memory = [IO.MemoryStream]::new($bytes)
            try {
                $inner = [IO.Compression.ZipArchive]::new($memory)
                try {
                    $releaseName = [IO.Path]::GetFileName($release.Name)
                    $doc = Get-ReleasePromptDocument @(Get-PromptArchiveFiles $inner) ($releaseName + ' / ') $kind
                    if ($doc) { $found = $true; $doc }
                } finally { $inner.Dispose() }
            } finally { $memory.Dispose() }
        }
        if (!$found) { throw '内层 ZIP 中没有可直接导入的单份 Markdown。请解压后选择所需的 Markdown 或技能目录。' }
    } finally { $archive.Dispose() }
}
