$ErrorActionPreference = 'Stop'

# 把 DSH 插件安装器打成一个单文件 exe：
#   嵌入全部脚本/资源 → 用户双击即用，机器上只要有 Windows PowerShell 5.1（Win7+ 自带）。
# 用法：powershell -ExecutionPolicy Bypass -File build\build-exe.ps1

$build = $PSScriptRoot
$root = Split-Path $build -Parent
$stage = Join-Path $build 'stage'
$outDir = Join-Path $root 'dist'
$exeName = 'DSH插件安装器.exe'
$exePath = Join-Path $outDir $exeName

# 需要嵌入的东西：源文件 -> 暂存文件名（暂存名必须 ASCII，避免 csc 参数编码问题）
$map = [ordered]@{
    'DSH-Plugin-Installer.ps1'   = 'main.ps1'
    'cli-mode.ps1'               = 'cli.ps1'
    'core\dsh-plugin-core.ps1'   = 'core-plugin.ps1'
    'core\dsh-manage-core.ps1'   = 'core-manage.ps1'
    'core\dsh-prompt-core.ps1'   = 'core-prompt.ps1'
    'core\dsh-skill-core.ps1'    = 'core-skill.ps1'
    'core\dsh-prompt-archive.ps1' = 'core-prompt-archive.ps1'
    'core\dsh-unlock-core.ps1'   = 'core-unlock.ps1'
    'core\dsh-unlock-dir.ps1'    = 'core-unlock-dir.ps1'
    'core\dsh-fallback-core.ps1' = 'core-fallback.ps1'
    'core\unlock-targets.json'   = 'targets.json'
    'tools\dsh-asar.cjs'         = 'asar.cjs'
    '使用说明.md'                = 'readme.md'
    '界面预览.png'               = 'preview.png'
    'plugins\把插件放这里.txt'   = 'plugins-note.txt'
    'build\app.ico'              = 'app.ico'
    '开始安装.bat'               = 'start.bat'
    '命令行模式.bat'             = 'cmd.bat'
}

if (Test-Path -LiteralPath $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Path $stage -Force | Out-Null
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

$resArgs = @()
foreach ($src in $map.Keys) {
    $s = Join-Path $root $src
    if (-not (Test-Path -LiteralPath $s)) { throw "缺少文件：$s" }
    $dst = Join-Path $stage $map[$src]
    Copy-Item -LiteralPath $s -Destination $dst -Force
    $resArgs += ('/resource:' + $dst + ',' + $map[$src])
}

# 构建号：版本 + 时间戳（用来判断是否需要重新解压）
$version = '1.3.3'
$buildId = $version + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
$srcCs = [System.IO.File]::ReadAllText((Join-Path $build 'Program.cs'), [System.Text.Encoding]::UTF8)
$genCs = $srcCs.Replace('__BUILD_ID__', $buildId)
$genPath = Join-Path $build 'Program.gen.cs'
[System.IO.File]::WriteAllText($genPath, $genCs, (New-Object System.Text.UTF8Encoding($true)))

$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = 'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { throw '找不到 .NET Framework 的 csc.exe' }

$ico = Join-Path $build 'app.ico'
$cscArgs = @(
    '/nologo',
    '/target:winexe',
    '/platform:anycpu',
    '/optimize+',
    '/warn:2',
    ('/out:' + $exePath),
    ('/win32icon:' + $ico),
    '/r:System.dll',
    '/r:System.Windows.Forms.dll',
    '/r:System.Drawing.dll',
    $genPath
) + $resArgs

Write-Host ('编译中… 构建号 ' + $buildId)
# 用文件接住编译器输出，而不是管道捕获：某些受限环境（沙盒、被重定向的标准流）里
# 管道捕获会直接失败，而重定向到文件在任何宿主下都可靠。
# 成功与否看产物是否新生成，不看 ExitCode：个别宿主下 -PassThru 拿不到退出码。
$outLog = Join-Path $stage 'csc.out.log'
$errLog = Join-Path $stage 'csc.err.log'
$argLine = ($cscArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
if (Test-Path -LiteralPath $exePath) { Remove-Item -LiteralPath $exePath -Force }
$startedAt = (Get-Date).AddSeconds(-2)
Start-Process -FilePath $csc -ArgumentList $argLine -NoNewWindow -Wait `
    -RedirectStandardOutput $outLog -RedirectStandardError $errLog | Out-Null
$out = @()
if (Test-Path -LiteralPath $outLog) { $out += @(Get-Content -LiteralPath $outLog -ErrorAction SilentlyContinue) }
if (Test-Path -LiteralPath $errLog) { $out += @(Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue) }
$built = (Test-Path -LiteralPath $exePath) -and ((Get-Item -LiteralPath $exePath).LastWriteTime -ge $startedAt)
if (-not $built) {
    $out | ForEach-Object { Write-Host $_ }
    throw '编译失败：没有生成 exe，编译器输出见上面（或 build\stage 里的日志）。'
}
$out | Where-Object { $_ -match 'warning|error' } | ForEach-Object { Write-Host $_ }

$size = [math]::Round((Get-Item $exePath).Length / 1KB, 1)
Write-Host ('完成：' + $exePath + '  ' + $size + ' KB')

Remove-Item $stage -Recurse -Force
Remove-Item $genPath -Force
