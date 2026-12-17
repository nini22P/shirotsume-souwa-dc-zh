param(
    [string]$SrcPath = "",
    [string]$OutDir = "",
    [switch]$Cli
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
Set-Location $Root

function Run-Build(
    [string]$RootDir,
    [string]$SrcFile,
    [string]$TargetDir,
    [System.Collections.Concurrent.ConcurrentQueue[string]]$LogQueue
) {
    $ErrorActionPreference = "Stop"
    Set-Location $RootDir
    $env:PATH = "$RootDir\bin\python;$RootDir\bin;$env:PATH"
    try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch {}

    function Log([string]$Msg) {
        if ($LogQueue) { $LogQueue.Enqueue($Msg) } else { Write-Host $Msg }
    }

    function Exec([string]$Step, [scriptblock]$Cmd) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & $Cmd 2>&1 | ForEach-Object { Log "$_" }
        } finally {
            $ErrorActionPreference = $prev
        }
        if ($LASTEXITCODE -ne 0) { throw "$Step 失败 (exit code: $LASTEXITCODE)" }
    }

    function Rebuild-SyspvrMrg([string]$RawDataDir, [string]$MrgName, [string]$DefaultFont, [string]$FaceFont, [int]$Page20x24) {
        $rawMrg  = Join-Path $RawDataDir "$MrgName.MRG"
        $outMrg  = "work\data\$MrgName.MRG"
        $workDir = "work\$MrgName"
        if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir }

        Log "解包 $MrgName.MRG -> $workDir\"
        Exec "syspvr unpack ($MrgName)" { python -X utf8 -m tools.mrg_tool syspvr unpack -i $rawMrg -o $workDir }

        Exec "generate_texture ($MrgName main)" {
            python -X utf8 tools\generate_texture.py -i work\20x24.txt --page-start $Page20x24 `
                --cell-w 20 --cell-h 24 --font $DefaultFont --font-size 44 `
                --scale-x 0.90 --offset-y 9 --shrink-pages 2-32 -o $workDir
        }

        Exec "generate_texture ($MrgName face)" {
            python -X utf8 tools\generate_texture.py -i work\20x24_face.txt --page-start 33 `
                --cell-w 20 --cell-h 24 --font $FaceFont --font-size 44 `
                --scale-x 0.90 --offset-y 9 -o $workDir
        }

        Exec "syspvr pack ($MrgName)" { python -X utf8 -m tools.mrg_tool syspvr pack -i $workDir -o $outMrg }
    }

    if (-not $SrcFile -or -not (Test-Path -LiteralPath $SrcFile -PathType Leaf)) {
        throw "未找到日文原版镜像 (.gdi / .cue): $SrcFile"
    }
    if (-not $TargetDir) {
        throw "未指定输出 GDI 目录"
    }

    $absSrc = (Resolve-Path -LiteralPath $SrcFile).Path
    $srcExt = [System.IO.Path]::GetExtension($absSrc).ToLowerInvariant()
    if ($srcExt -ne ".gdi" -and $srcExt -ne ".cue") {
        throw "不支持的镜像格式 ($srcExt)，请选择 .gdi 或 .cue 文件"
    }

    $absOut = [System.IO.Path]::GetFullPath($TargetDir)
    New-Item -ItemType Directory -Force -Path "work", $absOut | Out-Null

    $srcGdiWork = Join-Path $RootDir "work\src_gdi"
    $rawDataDir = Join-Path $RootDir "work\data_raw"
    $stampFile  = Join-Path $rawDataDir ".source"
    $srcItem    = Get-Item -LiteralPath $absSrc
    $srcStamp   = "$absSrc|$($srcItem.Length)|$($srcItem.LastWriteTimeUtc.Ticks)"

    $needExtract = $true
    if ((Test-Path (Join-Path $rawDataDir "SCR.MRG")) -and (Test-Path $stampFile)) {
        if ((Get-Content -LiteralPath $stampFile -Raw).Trim() -eq $srcStamp) {
            if ($srcExt -eq ".gdi" -or (Test-Path (Join-Path $srcGdiWork "disc.gdi"))) {
                $needExtract = $false
            }
        }
    }

    if ($srcExt -eq ".cue") {
        $gdiFile = Join-Path $srcGdiWork "disc.gdi"
        if ($needExtract) {
            Log "检测到 CUE 镜像，正在转换为 GDI..."
            if (Test-Path $srcGdiWork) { Remove-Item -Recurse -Force $srcGdiWork }
            New-Item -ItemType Directory -Force -Path $srcGdiWork | Out-Null
            Exec "cue2gdi" { cue2gdi.exe -i $absSrc -o $srcGdiWork }
            if (-not (Test-Path $gdiFile)) {
                throw "cue2gdi 转换失败，未生成 $gdiFile"
            }
        } else {
            Log "复用已转换的 GDI: $gdiFile"
        }
    } else {
        $gdiFile = $absSrc
    }

    $srcGdiDir = [System.IO.Path]::GetDirectoryName($gdiFile)

    if ($needExtract) {
        Log "正在解包 GDI -> work\data_raw\"
        if (Test-Path $rawDataDir) { Remove-Item -Recurse -Force $rawDataDir }
        New-Item -ItemType Directory -Force -Path $rawDataDir | Out-Null
        Exec "buildgdi extract" { buildgdi.exe -extract -gdi $gdiFile -output $rawDataDir }
        Set-Content -LiteralPath $stampFile -Value $srcStamp -Encoding UTF8
    } else {
        Log "work\data_raw\ 已存在且源镜像未变化，跳过解包"
    }

    $workDataDir = Join-Path $RootDir "work\data"
    if ($needExtract -or -not (Test-Path $workDataDir)) {
        Log "复制游戏数据 -> work\data\"
        if (Test-Path $workDataDir) { Remove-Item -Recurse -Force $workDataDir }
        New-Item -ItemType Directory -Force -Path $workDataDir | Out-Null
        Get-ChildItem -LiteralPath $rawDataDir -File |
            Where-Object { $_.Extension -match '^\.(acx|afs|bin|drv|hed|mrg|nam|pvr|sfd)$' } |
            ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $workDataDir -Force }
    }

    Log "解包脚本 -> work\SCR\"
    if (Test-Path "work\SCR") { Remove-Item -Recurse -Force "work\SCR" }
    New-Item -ItemType Directory -Force -Path "work\SCR" | Out-Null
    Exec "scr unpack" { python -X utf8 -m tools.mrg_tool scr unpack -i "$rawDataDir\SCR.MRG" -o "work\SCR" }

    if (-not (Test-Path "patch\scr.csv")) {
        Log "提取脚本文本 -> patch\scr.csv"
        Exec "script_tool extract" { python -X utf8 tools\script_tool.py extract -i "work\SCR" -o "patch\scr.csv" }
    }

    Log "生成字符映射与字库布局..."
    Exec "create_mapping" { python -X utf8 tools\create_mapping.py -s patch\scr.csv -b patch\bin.csv -o work\mapping.csv }
    Exec "create_layouts" { python -X utf8 tools\create_layouts.py -m work\mapping.csv -o work }

    Log "修补 1ST_READ.BIN..."
    Exec "patch_tool"     { python -X utf8 tools\patch_tool.py -b "$rawDataDir\1ST_READ.BIN" -c patch\bin.csv -e cp932 -m work\mapping.csv -o work\data\1ST_READ.BIN }
    Exec "patch_1st_read" { python -X utf8 tools\patch_1st_read.py -i work\data\1ST_READ.BIN -o work\data\1ST_READ.BIN --layout-meta work\layout_meta.json }
    Exec "patch_encoding" { python -X utf8 tools\patch_encoding.py -b work\data\1ST_READ.BIN -c work\mapping.csv }

    Log "导入翻译并重新打包脚本..."
    Exec "script_tool import" { python -X utf8 tools\script_tool.py import -i work\SCR -c patch\scr.csv -m work\mapping.csv }
    Exec "scr repack"         { python -X utf8 -m tools.mrg_tool scr repack -i work\SCR -o work\data\SCR.MRG }
    Exec "scradr rebuild"     { python -X utf8 -m tools.mrg_tool scradr rebuild -i "$rawDataDir\SCRADR.MRG" -o work\data\SCRADR.MRG }

    $page20x24 = [int](Get-Content "work\layout_meta.json" -Raw | ConvertFrom-Json).page_20x24

    Rebuild-SyspvrMrg $rawDataDir "SYSPVR"   "patch\fonts\ChillDuanHeiSongBold.otf" "patch\fonts\NotoSansCJKsc-Medium.otf" $page20x24
    Rebuild-SyspvrMrg $rawDataDir "SYSPVR_G" "patch\fonts\NotoSansCJKsc-Medium.otf"  "patch\fonts\NotoSansCJKsc-Medium.otf" $page20x24

    Copy-Item -Force "work\data\SYSPVR.MRG" "work\data\SYSPVR_M.MRG"
    Copy-Item -Force "work\data\SYSPVR.MRG" "work\data\SYSPVR_P.MRG"
    Log "SYSPVR_M.MRG, SYSPVR_P.MRG <- SYSPVR.MRG"

    Log "替换汉化图片..."
    Exec "img replace (FUKI)"  { python -X utf8 -m tools.mrg_tool img replace -i "$rawDataDir\FUKI.MRG"  -d patch\images\fuki  -o work\data\FUKI.MRG }
    Exec "img replace (PCG)"   { python -X utf8 -m tools.mrg_tool img replace -i "$rawDataDir\PCG.MRG"   -d patch\images\pcg   -o work\data\PCG.MRG }
    Exec "img replace (TITLE)" { python -X utf8 -m tools.mrg_tool img replace -i "$rawDataDir\TITLE.MRG" -d patch\images\title -o work\data\TITLE.MRG }

    Log "正在重建 GDI -> $absOut"
    Exec "buildgdi rebuild" { buildgdi.exe -rebuild -gdi $gdiFile -data "work\data" -output $absOut }

    # 方案 B：将第 1、2 轨统一规范为两位补零（track01.bin / track02.raw），与 buildgdi 生成的 track03.bin 保持一致
    $outGdiFile = Join-Path $absOut "disc.gdi"
    if (-not (Test-Path -LiteralPath $outGdiFile)) {
        throw "buildgdi 未生成 $outGdiFile"
    }

    $gdiLines = Get-Content -LiteralPath $outGdiFile
    $newLines = New-Object System.Collections.Generic.List[string]
    foreach ($line in $gdiLines) {
        if ($line -match '^\s*(\d+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(?:"([^"]+)"|(\S+))\s+(\S+)\s*$') {
            $trackNum = [int]$matches[1]
            $origName = if ($matches[5]) { $matches[5] } else { $matches[6] }
            if ($trackNum -lt 3) {
                $ext = [System.IO.Path]::GetExtension($origName).ToLowerInvariant()
                $normName = "track{0:D2}{1}" -f $trackNum, $ext
                $outOrigTrack = Join-Path $absOut $origName
                $srcTrack = Join-Path $srcGdiDir $origName
                $dstTrack = Join-Path $absOut $normName
                if ([System.IO.Path]::GetFullPath($outOrigTrack) -ine [System.IO.Path]::GetFullPath($dstTrack)) {
                    if (Test-Path -LiteralPath $outOrigTrack) {
                        Move-Item -LiteralPath $outOrigTrack -Destination $dstTrack -Force
                    } elseif (Test-Path -LiteralPath $srcTrack) {
                        Copy-Item -LiteralPath $srcTrack -Destination $dstTrack -Force
                    } else {
                        throw "缺少原版轨道文件: $srcTrack"
                    }
                } elseif (-not (Test-Path -LiteralPath $dstTrack)) {
                    if (-not (Test-Path -LiteralPath $srcTrack)) {
                        throw "缺少原版轨道文件: $srcTrack"
                    }
                    Copy-Item -LiteralPath $srcTrack -Destination $dstTrack -Force
                }
                $newLines.Add("$trackNum $($matches[2]) $($matches[3]) $($matches[4]) $normName $($matches[7])")
                continue
            }
        }
        $newLines.Add($line)
    }
    Set-Content -LiteralPath $outGdiFile -Value ($newLines -join "`r`n") -Encoding Ascii

    Log "`n打包完成: $absOut"
}

function Get-DefaultOutDir([string]$SrcFile) {
    $dir = [System.IO.Path]::GetDirectoryName($SrcFile)
    if (-not $dir) { return "" }
    $parent = [System.IO.Path]::GetDirectoryName($dir)
    $folderName = [System.IO.Path]::GetFileName($dir)
    if ($parent -and $folderName) {
        return Join-Path $parent "${folderName}_zh"
    }
    $name = [System.IO.Path]::GetFileNameWithoutExtension($SrcFile)
    if ($name) { return Join-Path $dir "${name}_zh" }
    return ""
}

if ($Cli) {
    if (-not $OutDir -and $SrcPath) {
        $resolved = (Resolve-Path -LiteralPath $SrcPath).Path
        $OutDir = Get-DefaultOutDir $resolved
    }
    Run-Build $Root $SrcPath $OutDir $null
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = "DC 白诘草话 汉化打包工具"
$form.Size = New-Object System.Drawing.Size(640, 470)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 9)

function Add-PathRow([int]$y, [string]$labelText, [string]$defaultVal, [scriptblock]$onBrowse) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $labelText
    $lbl.Location = [System.Drawing.Point]::new(16, $y)
    $lbl.Size = New-Object System.Drawing.Size(597, 20)
    $form.Controls.Add($lbl)

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Text = $defaultVal
    $tb.Location = [System.Drawing.Point]::new(16, $y + 22)
    $tb.Size = New-Object System.Drawing.Size(510, 24)
    $tb.AllowDrop = $true
    $tb.Add_DragEnter({ param($s, $e) if ($e.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = "Copy" } })
    $tb.Add_DragDrop({ param($s, $e) $files = $e.Data.GetData([Windows.Forms.DataFormats]::FileDrop); if ($files.Count -gt 0) { $s.Text = $files[0] } })
    $form.Controls.Add($tb)

    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = "浏览..."
    $btn.Location = [System.Drawing.Point]::new(535, $y + 21)
    $btn.Size = New-Object System.Drawing.Size(78, 26)
    $btn.Add_Click($onBrowse)
    $form.Controls.Add($btn)
    return $tb
}

$script:outEdited = [bool]$OutDir
$script:autoUpdatingOut = $false

$tbSrc = Add-PathRow 14 "DC 日文原版镜像（.gdi 或 .cue）：" $SrcPath {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = "Dreamcast 镜像 (*.gdi;*.cue)|*.gdi;*.cue|GDI (*.gdi)|*.gdi|CUE (*.cue)|*.cue|所有文件 (*.*)|*.*"
    if ($dlg.ShowDialog() -eq "OK") { $tbSrc.Text = $dlg.FileName }
}

$tbOut = Add-PathRow 70 "输出汉化 GDI 目录：" $OutDir {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "选择汉化 GDI 输出目录"
    if ($tbOut.Text.Trim() -and (Test-Path -LiteralPath $tbOut.Text.Trim())) {
        $dlg.SelectedPath = $tbOut.Text.Trim()
    }
    if ($dlg.ShowDialog() -eq "OK") { $tbOut.Text = $dlg.SelectedPath }
}

$tbOut.Add_TextChanged({
    if (-not $script:autoUpdatingOut) {
        $script:outEdited = [bool]$tbOut.Text.Trim()
    }
})

$tbSrc.Add_TextChanged({
    if (-not $script:outEdited -and $tbSrc.Text.Trim()) {
        $defaultOut = Get-DefaultOutDir $tbSrc.Text.Trim()
        if ($defaultOut) {
            $script:autoUpdatingOut = $true
            try { $tbOut.Text = $defaultOut } finally { $script:autoUpdatingOut = $false }
        }
    }
})

$btnRun = New-Object System.Windows.Forms.Button
$btnRun.Text = "开始打包"
$btnRun.Location = New-Object System.Drawing.Point(16, 132)
$btnRun.Size = New-Object System.Drawing.Size(597, 34)
$form.Controls.Add($btnRun)

$tbLog = New-Object System.Windows.Forms.TextBox
$tbLog.Location = New-Object System.Drawing.Point(16, 176)
$tbLog.Size = New-Object System.Drawing.Size(597, 240)
$tbLog.Multiline = $true
$tbLog.ScrollBars = "Vertical"
$tbLog.ReadOnly = $true
$tbLog.Font = New-Object System.Drawing.Font("Consolas", 9)
$form.Controls.Add($tbLog)

$script:queue = $null
$script:ps = $null
$script:async = $null

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 100
$timer.Add_Tick({
    $line = $null
    while ($script:queue -and $script:queue.TryDequeue([ref]$line)) {
        $tbLog.AppendText("$line`r`n")
    }
    if ($script:async -and $script:async.IsCompleted) {
        $timer.Stop()
        $errMsg = $null
        try {
            [void]$script:ps.EndInvoke($script:async)
            if ($script:ps.HadErrors -or $script:ps.Streams.Error.Count -gt 0) {
                $errMsg = ($script:ps.Streams.Error | Select-Object -First 1).ToString()
                if (-not $errMsg) { $errMsg = "打包过程中发生未知错误" }
            }
        } catch {
            $errMsg = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        } finally {
            $script:ps.Dispose()
            $script:ps = $null
            $script:async = $null
            $btnRun.Enabled = $true
            $btnRun.Text = "开始打包"
        }
        if ($errMsg) {
            $tbLog.AppendText("[ERROR] $errMsg`r`n")
            [System.Windows.Forms.MessageBox]::Show($errMsg, "打包失败", "OK", "Error") | Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show("汉化 GDI 已生成：`n$($tbOut.Text)", "打包完成", "OK", "Information") | Out-Null
        }
    }
})

$btnRun.Add_Click({
    $srcVal = $tbSrc.Text.Trim()
    $outVal = $tbOut.Text.Trim()
    if (-not $srcVal -or -not (Test-Path -LiteralPath $srcVal -PathType Leaf)) {
        [System.Windows.Forms.MessageBox]::Show("请选择有效的 DC 日文原版镜像文件（.gdi 或 .cue）。", "提示", "OK", "Warning") | Out-Null
        return
    }
    if (-not $outVal) {
        [System.Windows.Forms.MessageBox]::Show("请指定输出 GDI 目录。", "提示", "OK", "Warning") | Out-Null
        return
    }

    $tbLog.Clear()
    $btnRun.Enabled = $false
    $btnRun.Text = "打包中，请稍候..."

    $script:queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    $script:ps = [PowerShell]::Create()
    $fnDef = (Get-Command Run-Build).Definition
    [void]$script:ps.AddScript("function Run-Build { $fnDef }")
    [void]$script:ps.AddStatement().AddCommand("Run-Build").AddArgument($Root).AddArgument($srcVal).AddArgument($outVal).AddArgument($script:queue)
    $script:async = $script:ps.BeginInvoke()
    $timer.Start()
})

$form.Add_FormClosing({
    $timer.Stop()
    if ($script:ps) { try { $script:ps.Stop(); $script:ps.Dispose() } catch {} }
})

[void]$form.ShowDialog()
