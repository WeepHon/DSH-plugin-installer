param([switch]$SkipExe, [string]$RuntimeExe, [string]$RuntimeInstructionsModule)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'core\dsh-plugin-core.ps1')
. (Join-Path $root 'core\dsh-prompt-core.ps1')
. (Join-Path $root 'core\dsh-skill-core.ps1')

function Assert-Test($Condition, [string]$Label) {
    if (!$Condition) { throw "断言失败：$Label" }
}
function Assert-Rejected([scriptblock]$Code, [string]$Label) {
    try { & $Code | Out-Null } catch { return }
    throw "意外接受：$Label"
}
function Invoke-ExeTest([string]$Arguments, [string]$Expected, [int]$ExpectedExit = 0) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $root 'dist\DSH插件安装器.exe'
    $psi.Arguments = "$Arguments --quiet"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($psi)
    try {
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (!$proc.WaitForExit(45000)) { $proc.Kill(); throw "EXE 测试超时：$Arguments" }
        $output = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
        Assert-Test ($proc.ExitCode -eq $ExpectedExit -and $output -match $Expected) "$Arguments (exit=$($proc.ExitCode))`n$output"
    } finally { $proc.Dispose() }
}

function Invoke-RuntimeTest([string]$Phase) {
    if (!$RuntimeExe -or !$RuntimeInstructionsModule) { return }
    $previousNodeMode = $env:ELECTRON_RUN_AS_NODE
    $previousAgentsHome = $env:DSH_AGENTS_HOME
    try {
        $env:ELECTRON_RUN_AS_NODE = '1'
        $env:DSH_AGENTS_HOME = Join-Path $testRoot 'empty agents home'
        $cwd = Join-Path $testRoot 'empty project'
        [void][IO.Directory]::CreateDirectory($cwd)
        $runtimeArgs = @((Join-Path $PSScriptRoot 'test-runtime-instructions.mjs'), $RuntimeInstructionsModule, $cwd, $Phase) | ForEach-Object { '"' + $_ + '"' }
        $runtime = Start-Process -FilePath $RuntimeExe -ArgumentList $runtimeArgs -NoNewWindow -Wait -PassThru
        Assert-Test ($runtime.ExitCode -eq 0) "installed DSH global instructions: $Phase"
    } finally {
        $env:ELECTRON_RUN_AS_NODE = $previousNodeMode
        $env:DSH_AGENTS_HOME = $previousAgentsHome
    }
}

$originalHome = $env:DSH_HOME
$originalInstallerHome = $env:DSH_INSTALLER_HOME
$testRoot = Join-Path $root ('dist\.installer-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
try {
    $env:DSH_HOME = Join-Path $testRoot 'test home'
    $env:DSH_INSTALLER_HOME = Join-Path $testRoot 'run space'
    [void][IO.Directory]::CreateDirectory($env:DSH_HOME)
    $agents = Join-Path $env:DSH_HOME 'AGENTS.md'
    $existing = "existing global rules`r`n继续保留`r`n"
    [IO.File]::WriteAllText($agents, $existing, [Text.UTF8Encoding]::new($true))
    $existingHash = (Get-FileHash -LiteralPath $agents).Hash
    $profiles = Join-Path $env:DSH_HOME 'profiles\desktop'
    [void][IO.Directory]::CreateDirectory($profiles)
    $profileJson = Join-Path $profiles 'package.json'
    [IO.File]::WriteAllText($profileJson, '{}')
    $pluginFixture = Join-Path $testRoot 'config-fixture'
    [void][IO.Directory]::CreateDirectory($pluginFixture)
    [IO.File]::WriteAllText((Join-Path $pluginFixture 'package.json'), '{"name":"config-fixture","dsh":{"bundle":{"patch":"cordis.patch.yml"}}}')
    $bundlePatch = Join-Path $pluginFixture 'cordis.patch.yml'
    [IO.File]::WriteAllLines($bundlePatch, @(
        '- insert:'
        '    - id: fixture-feature'
        '      config:'
        '        enabled: false'
        "        models: ['*']"
        "        mode: 'false'"
        '        maxRetries: 2'
        '        matrix: [[1, 2], [3]]'
        '        rules:'
        '          - name: alpha'
        '            active: true'
        '            "a:b": "quoted \"hello\" # text" # comment'
        '    - id: fixture-empty'
    ))
    $info = Read-PluginInfo -Dir $pluginFixture
    Assert-Test (@($info.InsertIds).Count -eq 2) 'discover both feature IDs from the bundle'
    $profilePatch = Join-Path $profiles 'cordis.patch.yml'
    [void](Add-ProfilePatchEntry $info 'desktop')
    $entries = ConvertFrom-SimpleYaml ([IO.File]::ReadAllLines($profilePatch))
    $config = $entries[0]['config']
    Assert-Test ($config['enabled'] -eq $true -and $config['models'] -is [array] -and $config['models'].Count -eq 1 -and $config['models'][0] -ceq '*') 'enabled preserves wildcard array'
    Assert-Test ($config['mode'] -is [string] -and $config['maxRetries'] -is [long] -and $config['maxRetries'] -eq 2) 'preserve scalar types'
    Assert-Test ($config['rules'][0]['active'] -eq $true -and $config['rules'][0]['a:b'] -ceq 'quoted "hello" # text') 'preserve nested list of maps and quoted keys'
    Assert-Test ($config['matrix'][1] -is [array] -and $config['matrix'][1].Count -eq 1 -and $config['matrix'][1][0] -eq 3) 'preserve nested arrays'
    Assert-Test ($entries[1]['config'].Count -eq 1 -and $entries[1]['config']['enabled']) 'feature without config falls back to enabled'
    $profileText = [IO.File]::ReadAllText($profilePatch).Replace("- id: fixture-feature", "- id: 'fixture-feature' # user edit").Replace("'mode': 'false'", "'mode': 'custom'")
    [IO.File]::WriteAllText($profilePatch, $profileText + "`r`n- id: manual-feature`r`n  config:`r`n    enabled: false`r`n")
    $hash = (Get-FileHash -LiteralPath $profilePatch).Hash
    [void](Add-ProfilePatchEntry $info 'desktop')
    Assert-Test ((Get-FileHash -LiteralPath $profilePatch).Hash -eq $hash) 'repeat install preserves quoted user-edited override'
    Remove-ProfilePatchEntry 'config-fixture' 'desktop'
    $entries = ConvertFrom-SimpleYaml ([IO.File]::ReadAllLines($profilePatch))
    Assert-Test ($entries.Count -eq 1 -and $entries[0]['id'] -eq 'manual-feature' -and !$entries[0]['config']['enabled']) 'uninstall preserves adjacent unmanaged override'
    [IO.File]::WriteAllLines($bundlePatch, @('insert:', '  - id: fixture-unsupported', '    config:', '      message: |', '        多行配置'))
    $info = Read-PluginInfo -Dir $pluginFixture
    Assert-Test ($info.InsertIds -eq 'fixture-unsupported') 'discover entry ID when YAML config is unsupported'
    [void](Add-ProfilePatchEntry $info 'desktop')
    $entries = ConvertFrom-SimpleYaml ([IO.File]::ReadAllLines($profilePatch))
    Assert-Test ($entries[1]['id'] -eq 'fixture-unsupported' -and $entries[1]['config'].Count -eq 1 -and $entries[1]['config']['enabled']) 'unsupported config falls back to enabled for the entry ID'
    Remove-ProfilePatchEntry 'config-fixture' 'desktop'
    $source = Join-Path $testRoot 'source folder'
    [void][IO.Directory]::CreateDirectory($source)
    $md = Join-Path $source 'My Prompt.md'
    [IO.File]::WriteAllText($md, "# 中文提示：Bob's guide`n正文。")
    $draft = Read-PromptCandidate (Get-PromptCandidates $md)
    Assert-Test ($draft.Name -ceq 'my-prompt' -and $draft.Text.Contains('正文。')) 'UTF-8 preview and slug'
    Assert-Rejected { Install-PromptGlobal $draft 'con' } 'invalid or reserved ID'
    Assert-Rejected { Install-PromptGlobal ([pscustomobject]@{ Text = ('中' * 23000) }) 'oversize' } 'global UTF-8 budget'
    Assert-Rejected { Install-PromptGlobal ([pscustomobject]@{ Text = '<!-- dsh-plugin-installer:prompt:fake:begin -->' }) 'reserved' } 'reserved marker'
    Assert-Test ((Get-FileHash -LiteralPath $agents).Hash -eq $existingHash) 'rejected installs do not write'
    $dest = Install-PromptGlobal $draft $draft.Name
    Assert-Test ($dest -ceq $agents -and ([IO.File]::ReadAllText($agents)).Contains($draft.Text)) 'global prompt installed'
    Assert-Test (@(Get-InstalledPromptGlobals).Count -eq 1 -and !(Test-Path (Join-Path $env:DSH_HOME 'skills'))) 'managed list, no skills created'
    $firstBackups = @(Get-ChildItem (Join-Path $env:DSH_HOME 'plugin-installer-backups') -Recurse -Filter AGENTS.md)
    Assert-Test ($firstBackups.Count -eq 1 -and (Get-FileHash $firstBackups[0].FullName).Hash -eq $existingHash) 'original byte-exact backup'
    Invoke-RuntimeTest 'installed'
    Assert-Rejected { Install-PromptGlobal $draft $draft.Name } 'duplicate ID'
    $other = [pscustomobject]@{ Text = 'independent prompt' }
    [void](Install-PromptGlobal $other 'other')
    Uninstall-PromptGlobal 'my-prompt'
    Assert-Test ((Get-InstalledPromptGlobals).Name -ceq 'other' -and !([IO.File]::ReadAllText($agents)).Contains($draft.Text)) 'uninstall leaves other block'
    Invoke-RuntimeTest 'uninstalled'
    Assert-Rejected { Uninstall-PromptGlobal 'missing' } 'unmanaged ID'
    Uninstall-PromptGlobal 'other'
    Assert-Test ((Get-FileHash -LiteralPath $agents).Hash -eq $existingHash) 'after uninstall original BOM and CRLF restored byte-for-byte'
    Assert-Test (@(Get-ChildItem (Join-Path $env:DSH_HOME 'plugin-installer-backups') -Recurse -Filter AGENTS.md).Count -eq 4) 'backup of each previous version'

    $originalTestHome = $env:DSH_HOME
    try {
        $env:DSH_HOME = Join-Path $testRoot 'fresh home'
        $newFile = Install-PromptGlobal $other 'fresh'
        [IO.File]::AppendAllText($newFile, "manual rules`r`n")
        Uninstall-PromptGlobal 'fresh'
        Assert-Test ([IO.File]::ReadAllText($newFile) -ceq "manual rules`r`n") 'retain manual text after managed block'
        [IO.File]::AppendAllText($newFile, '<!-- dsh-plugin-installer:prompt:broken:begin -->')
        $brokenHash = (Get-FileHash $newFile).Hash
        Assert-Rejected { Install-PromptGlobal $other 'unsafe' } 'malformed markers prevent mutation'
        Assert-Test ((Get-FileHash $newFile).Hash -eq $brokenHash) 'malformed file preserved'
        [IO.File]::WriteAllBytes($newFile, [byte[]]@(255,255,255))
        Assert-Rejected { Install-PromptGlobal $other 'unsafe' } 'invalid UTF-8 existing file'
    } finally { $env:DSH_HOME = $originalTestHome }

    $legacyDir = Join-Path (Get-PromptSkillsRoot) 'old-prompt'
    [void][IO.Directory]::CreateDirectory($legacyDir)
    $legacy = Join-Path $legacyDir 'SKILL.md'
    [IO.File]::WriteAllText($legacy, 'legacy')
    $marker = @{ version = 1; name = 'old-prompt'; source = 'legacy.md'; sha256 = (Get-FileHash $legacy).Hash }
    [IO.File]::WriteAllText((Join-Path $legacyDir $script:PromptMarker), ($marker | ConvertTo-Json))
    [IO.File]::AppendAllText($legacy, ' modified')
    Assert-Rejected { Uninstall-PromptSkill 'old-prompt' } 'modified legacy skill preserved'
    [IO.File]::WriteAllText($legacy, 'legacy')
    $notes = Join-Path $legacyDir 'notes.txt'
    [IO.File]::WriteAllText($notes, 'keep me')
    Uninstall-PromptSkill 'old-prompt'
    Assert-Test ((Test-Path $notes) -and !(Test-Path $legacy)) 'only managed files removed in legacy cleanup'

    $skillPath = Join-Path $source 'SKILL.md'
    $original = "---`nname: test-import`ndescription: 'Imported skill'`nuser-invocable: false`n---`n`nexisting body`n"
    [IO.File]::WriteAllText($skillPath, $original)
    $candidates = @(Get-PromptCandidates $source)
    Assert-Test ($candidates.Count -eq 2 -and $candidates[0].Label -eq 'SKILL.md') 'directory candidates'
    $draft = Read-PromptCandidate $candidates[0]
    Assert-Test ($draft.Name -ceq 'test-import' -and $draft.Text -ceq "existing body`n") 'SKILL.md preview strips metadata for global import'
    Assert-Test ((Install-PromptGlobal $draft $draft.Name) -ceq $agents) 'SKILL.md body goes to global instructions'
    $globalSkillText = [IO.File]::ReadAllText($agents)
    Assert-Test ($globalSkillText.Contains('existing body') -and !$globalSkillText.Contains('user-invocable')) 'global content excludes skill metadata'
    Uninstall-PromptGlobal $draft.Name

    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $zipPath = Join-Path $testRoot 'import.zip'
    $zip = [IO.Compression.ZipFile]::Open($zipPath, 'Create')
    try {
        foreach ($entry in @('top/SKILL.md','top/README.md','../escape.md','top/nested.zip')) {
            $stream = $zip.CreateEntry($entry).Open()
            $writer = New-Object IO.StreamWriter($stream, $script:PromptUtf8)
            try { $writer.Write($original) } finally { $writer.Dispose() }
        }
    } finally { $zip.Dispose() }
    $candidates = @(Get-PromptCandidates $zipPath)
    Assert-Test ($candidates.Count -eq 2 -and $candidates[0].Label -eq 'top/SKILL.md') 'ZIP traversal ignored, nested ZIP not extracted'
    $draft = Read-PromptCandidate $candidates[0]
    Assert-Test ($draft.Text -ceq "existing body`n") 'ZIP preview'
    $releasePath = Join-Path $testRoot 'gpt-demo.zip'
    $release = [IO.Compression.ZipFile]::Open($releasePath, 'Create')
    try {
        $writer = [IO.StreamWriter]::new($release.CreateEntry('gpt-demo.md').Open())
        try { $writer.Write('A sample instruction for the archive importer.') } finally { $writer.Dispose() }
    } finally { $release.Dispose() }
    $sourceZipPath = Join-Path $testRoot 'source-bundle.zip'
    $sourceZip = [IO.Compression.ZipFile]::Open($sourceZipPath, 'Create')
    try {
        foreach ($entryName in @('gpt-instruct-demo/README.md','gpt-instruct-demo/codex-instruct.py','__MACOSX/._release.zip')) {
            $sourceZip.CreateEntry($entryName).Open().Dispose()
        }
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($sourceZip, $releasePath, 'gpt-instruct-demo/gpt-demo.zip')
    } finally { $sourceZip.Dispose() }
    $releasePrompts = @(Get-PromptCandidates $sourceZipPath)
    Assert-Test ($releasePrompts.Count -eq 1 -and $releasePrompts[0].ImportKind -eq 'repository') 'source archive lists only release prompts'
    $releasePreview = Read-PromptCandidate $releasePrompts[0]
    Assert-Test ($releasePreview.Name -eq 'gpt-demo' -and $releasePreview.Text -eq 'A sample instruction for the archive importer.') 'nested Markdown preview'
    $releaseSkills = @(Get-SkillCandidates $sourceZipPath)
    try {
        Assert-Test ($releaseSkills.Count -eq 1 -and $releaseSkills[0].Kind -eq 'flat' -and $releaseSkills[0].Name -eq 'gpt-demo') 'nested Markdown becomes a skill candidate'
    } finally { Remove-SkillStaging $releaseSkills }
    $bad = Join-Path $source 'bad.txt'
    [IO.File]::WriteAllBytes($bad, [byte[]]@(255,255,255))
    Assert-Rejected { Read-PromptCandidate (Get-PromptCandidates $bad) } 'invalid UTF-8'
    [IO.File]::WriteAllBytes($bad, [byte[]]::new(256KB + 1))
    Assert-Rejected { Read-PromptCandidate (Get-PromptCandidates $bad) } 'oversize'
    Assert-Test (((Get-FileHash -LiteralPath $agents).Hash -eq $existingHash) -and ([IO.File]::ReadAllText($profileJson) -eq '{}')) 'original instructions and profile unchanged'

    # ---------------- 技能安装 ----------------
    $skillSrc = Join-Path $testRoot 'skill source'
    [void][IO.Directory]::CreateDirectory((Join-Path $skillSrc 'references'))
    $skillMd = "---`nname: Demo Skill`ndescription: 'A demo skill for tests'`nlicense: MIT`nuser-invocable: true`n---`n`n# 演示技能`n`n按步骤做这三件事。`n"
    [IO.File]::WriteAllText((Join-Path $skillSrc 'SKILL.md'), $skillMd)
    [IO.File]::WriteAllText((Join-Path $skillSrc 'references\notes.md'), "# notes`n")
    $found = @(Get-SkillCandidates $skillSrc)
    Assert-Test ($found.Count -eq 1 -and $found[0].Kind -eq 'package' -and $found[0].Name -ceq 'demo-skill') 'skill package candidate'
    Assert-Rejected { Install-Skill -Candidate $found[0] -Name 'demo-skill' -Description '' } 'skill requires description'
    Assert-Rejected { Install-Skill -Candidate $found[0] -Name 'CON' -Description '保留名' } 'reserved skill name rejected'
    $r = Install-Skill -Candidate $found[0] -Name 'demo-skill' -Description '演示用技能' -WhenToUse '当需要演示时'
    $installedMd = [IO.File]::ReadAllText((Join-Path $r.Path 'SKILL.md'), $script:SkillUtf8)
    Assert-Test ($installedMd.Contains('name: "demo-skill"') -and $installedMd.Contains('description: "演示用技能"') -and
        $installedMd.Contains('whenToUse: "当需要演示时"')) 'skill header normalized'
    Assert-Test ($installedMd.Contains('license: "MIT"') -and $installedMd.Contains('user-invocable: true')) 'extra frontmatter preserved, booleans stay bare'
    Assert-Test ($installedMd.Contains('按步骤做这三件事。') -and (Test-Path (Join-Path $r.Path 'references\notes.md'))) 'skill body and resources copied'
    Assert-Test (Test-Path (Join-Path $r.Path $script:SkillMarkerName)) 'skill marker written'
    $listed = @(Get-InstalledSkills | Where-Object { $_.Name -ceq 'demo-skill' })
    Assert-Test ($listed.Count -eq 1 -and $listed[0].Managed -and $listed[0].State -ceq '已安装') 'installed skill listed as managed'
    Assert-Test ([string]::IsNullOrEmpty($listed[0].CompatibilityNotice)) 'ordinary skill has no DSH built-in migration notice'
    Assert-Test ((Get-DshBuiltInSkillNotice 'office-docx').Contains('合并到 office')) 'retired Office skill alias gets compatibility guidance'
    Assert-Test ((Get-DshBuiltInSkillNotice 'office-pptx').Contains('合并到 office') -and (Get-DshBuiltInSkillNotice 'office-xlsx').Contains('合并到 office')) 'all retired Office aliases are recognized'
    Assert-Test (Test-SkillName 'office-docx') 'user may still install a custom skill with retired built-in name'
    $officeAliasCandidate = $found[0]
    $officeAliasInstall = Install-Skill -Candidate $officeAliasCandidate -Name 'office-docx' -Description '用户自定义 Office 指导'
    Assert-Test ($officeAliasInstall.Name -ceq 'office-docx' -and (Test-Path (Join-Path $officeAliasInstall.Path 'SKILL.md'))) 'retired Office alias installs as user skill without renaming'
    $officeAliasListed = @(Get-InstalledSkills | Where-Object { $_.Name -ceq 'office-docx' })
    Assert-Test ($officeAliasListed.Count -eq 1 -and $officeAliasListed[0].CompatibilityNotice.Contains('合并到 office')) 'installed retired alias exposes compatibility notice in skill list'
    [void](Uninstall-Skill 'office-docx')
    Assert-Rejected { Install-Skill -Candidate $found[0] -Name 'demo-skill' -Description '再来一次' } 'duplicate skill without overwrite'
    Assert-Test (([IO.File]::ReadAllText((Join-Path $r.Path 'SKILL.md'), $script:SkillUtf8)).Contains('演示用技能')) 'rejected overwrite left content alone'
    $r2 = Install-Skill -Candidate $found[0] -Name 'demo-skill' -Description '第二版' -Overwrite
    Assert-Test ($r2.Backup -and (Test-Path (Join-Path $r2.Backup 'SKILL.md'))) 'overwrite backs up previous version'
    Assert-Test (([IO.File]::ReadAllText((Join-Path $r2.Path 'SKILL.md'), $script:SkillUtf8)).Contains('第二版')) 'overwrite replaced content'

    $foreign = Join-Path (Get-SkillInstallRoot) 'foreign-skill'
    [void][IO.Directory]::CreateDirectory($foreign)
    [IO.File]::WriteAllText((Join-Path $foreign 'SKILL.md'), "---`nname: foreign-skill`ndescription: x`n---`n`nbody`n")
    Assert-Rejected { Uninstall-Skill 'foreign-skill' } 'external skill not removed without permission'
    Assert-Rejected { Install-Skill -Candidate $found[0] -Name 'foreign-skill' -Description 'x' -Overwrite } 'refuse to overwrite unmanaged directory'
    Assert-Test (Test-Path (Join-Path $foreign 'SKILL.md')) 'external skill untouched'
    $movedForeign = Uninstall-Skill 'foreign-skill' -AllowUnmanaged
    Assert-Test ((-not (Test-Path $foreign)) -and (Test-Path (Join-Path $movedForeign 'SKILL.md'))) 'external skill moved to backup'

    $flatFile = Join-Path $testRoot 'plain skill.md'
    [IO.File]::WriteAllText($flatFile, "---`nname: flat-one`ndescription: 'Flat skill'`n---`n`n扁平技能正文。`n")
    $flat = @(Get-SkillCandidates $flatFile)[0]
    Assert-Test ($flat.Kind -eq 'flat' -and $flat.Name -ceq 'flat-one') 'flat markdown candidate'
    $r3 = Install-Skill -Candidate $flat -Name 'flat-one' -Description '扁平技能'
    Assert-Test ((Test-Path (Join-Path $r3.Path 'SKILL.md')) -and (([IO.File]::ReadAllText((Join-Path $r3.Path 'SKILL.md'), $script:SkillUtf8)).Contains('扁平技能正文。'))) 'flat markdown installed as package'
    [void](Uninstall-Skill 'flat-one')

    $zip2 = Join-Path $testRoot 'skills.zip'
    $z = [IO.Compression.ZipFile]::Open($zip2, 'Create')
    try {
        foreach ($entryName in @('pack/SKILL.md', 'pack/scripts/run.ps1', 'pack/references/notes.md', '../escape.md')) {
            $s = $z.CreateEntry($entryName).Open()
            $w = New-Object IO.StreamWriter($s, $script:SkillUtf8)
            try { $w.Write($skillMd) } finally { $w.Dispose() }
        }
    } finally { $z.Dispose() }
    $zipCands = @(Get-SkillCandidates $zip2)
    Assert-Test ($zipCands.Count -eq 1 -and $zipCands[0].Name -ceq 'demo-skill' -and $zipCands[0].Stage) 'zip skill candidate staged'
    $r4 = Install-Skill -Candidate $zipCands[0] -Name 'zip-skill' -Description 'ZIP 技能'
    Assert-Test ((Test-Path (Join-Path $r4.Path 'scripts\run.ps1')) -and (-not (Test-Path (Join-Path $testRoot 'escape.md')))) 'zip skill installed without traversal'
    $stagePath = $zipCands[0].Stage
    Remove-SkillStaging $zipCands
    Assert-Test (-not (Test-Path $stagePath)) 'zip staging removed'
    [void](Uninstall-Skill 'zip-skill')

    $trash = Uninstall-Skill 'demo-skill'
    Assert-Test ((-not (Test-Path (Join-Path (Get-SkillInstallRoot) 'demo-skill'))) -and (Test-Path (Join-Path $trash 'SKILL.md'))) 'skill uninstall moves to backup'
    Assert-Rejected { Uninstall-Skill 'demo-skill' } 'uninstall missing skill'

    # 只解析仓库自己的脚本：dist 是构建产物和测试沙箱，里面的文件不属于源码
    Get-ChildItem -LiteralPath $root -Recurse -Filter '*.ps1' |
        Where-Object { $_.FullName -notmatch '\\dist\\|\\logs\\|\\stage\\' } | ForEach-Object {
            $parseErrors = $null
            [void][Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$parseErrors)
            Assert-Test (!$parseErrors) "parse $($_.FullName): $parseErrors"
        }
    if (!$SkipExe) {
        Invoke-ExeTest '-SelfTest' '\[prompt-xaml-ok\]'
        Invoke-ExeTest '-SelfTest' '\[skill-xaml-ok\]'
        Invoke-ExeTest 'skill-list' 'skills|\u6A21'
        Invoke-ExeTest 'list-plugins' '\[.*\]|0|plugin|\u63D2\u4EF6'
        Invoke-ExeTest '-Action list-plugins' '\[.*\]|0|plugin|\u63D2\u4EF6'
        foreach ($action in @('purge','toggle-on','toggle-off')) { Invoke-ExeTest $action 'PluginName' 1 }
        Invoke-ExeTest 'skill-install' 'SkillPath' 1
        [void](Add-ProfilePatchEntry $info 'desktop')
        Invoke-ExeTest 'uninstall -PluginName config-fixture -Profiles desktop' 'config-fixture'
        $entries = ConvertFrom-SimpleYaml ([IO.File]::ReadAllLines($profilePatch))
        Assert-Test ($entries.Count -eq 1 -and $entries[0]['id'] -eq 'manual-feature') 'EXE uninstall removes only installer-managed config'
        $logs = @(Get-ChildItem -LiteralPath $env:DSH_INSTALLER_HOME -Recurse -Filter 'cli-list-plugins-*.log')
        Assert-Test ($logs.Count -ge 1) 'EXE invoked CLI workflow'
    }
    Write-Host 'Installer tests passed.'
} finally {
    $env:DSH_HOME = $originalHome
    $env:DSH_INSTALLER_HOME = $originalInstallerHome
    if ($testRoot -eq [IO.Path]::GetFullPath($testRoot) -and (Split-Path $testRoot -Leaf) -match '^\.installer-test-[0-9a-f]{32}$' -and (Split-Path $testRoot -Parent) -eq (Join-Path $root 'dist')) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
