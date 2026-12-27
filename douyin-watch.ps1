<#
.SYNOPSIS
    抖音视频下载器 —— 给 Agent 用的「看抖音」前置步骤。
.DESCRIPTION
    1. 解析 v.douyin.com 短链 -> aweme_id
    2. 用本机 Edge 无头渲染分享页（Douyin 现在必须跑 JS 才给播放地址）
    3. 从 DOM 里抓 <video><source src="..."> 真实地址
    4. 下载 mp4 并用 ffprobe 校验

    下载完把 mp4 路径交给 video_see 就能逐帧"看"了；加 -Transcribe 还能把声音转成带时间戳的文字。

.PARAMETER Url
    抖音分享链接或分享文案（含 v.douyin.com / douyin.com/video/<id>）。
.PARAMETER OutDir
    保存目录，默认 %USERPROFILE%\Downloads\douyin。
.PARAMETER Transcribe
    额外跑本地 faster-whisper 转写，输出 transcript 与 segments。
.PARAMETER KeepProfile
    保留临时 Edge 用户目录（调试用）。
.EXAMPLE
    .\douyin-watch.ps1 -Url "https://v.douyin.com/P9TO8DaxoW8/"
.EXAMPLE
    .\douyin-watch.ps1 -Url "https://v.douyin.com/P9TO8DaxoW8/" -Transcribe
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Url,
    [string]$OutDir = (Join-Path $env:USERPROFILE 'Downloads\douyin'),
    [switch]$Transcribe,
    [switch]$KeepProfile
)

$ErrorActionPreference = 'Stop'
$UaIOS = 'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1'

function Find-Edge {
    $candidates = @(
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe"
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    throw '找不到 Microsoft Edge（无头渲染分享页需要它）'
}

function Find-Ffprobe {
    $candidates = @(
        (Join-Path $env:DSH_HOME 'tools\ffmpeg\bin\ffprobe.exe'),
        'ffprobe'
    )
    foreach ($c in $candidates) {
        if ($c -eq 'ffprobe') { if (Get-Command ffprobe -ErrorAction SilentlyContinue) { return 'ffprobe' } }
        elseif (Test-Path $c) { return $c }
    }
    return $null
}

function Find-Ffmpeg {
    $candidates = @(
        (Join-Path $env:DSH_HOME 'tools\ffmpeg\bin\ffmpeg.exe'),
        'ffmpeg'
    )
    foreach ($c in $candidates) {
        if ($c -eq 'ffmpeg') { if (Get-Command ffmpeg -ErrorAction SilentlyContinue) { return 'ffmpeg' } }
        elseif (Test-Path $c) { return $c }
    }
    return $null
}

function Resolve-AwemeId {
    param([string]$Link)

    $m = [regex]::Match($Link, '/(?:video|share/video)/(\d{6,})')
    if ($m.Success) { return $m.Groups[1].Value }
    $m = [regex]::Match($Link, 'modal_id=(\d{6,})')
    if ($m.Success) { return $m.Groups[1].Value }

    $req = [System.Net.HttpWebRequest]::Create($Link)
    $req.AllowAutoRedirect = $false
    $req.UserAgent = $UaIOS
    $req.Method = 'GET'
    $req.Timeout = 20000
    try {
        $resp = $req.GetResponse()
        $loc = $resp.Headers['Location']
        $resp.Close()
    } catch {
        $ex = $_.Exception.InnerException
        if ($ex -is [System.Net.WebException] -and $ex.Response) {
            $loc = $ex.Response.Headers['Location']
            $ex.Response.Close()
        } else { throw }
    }
    if (-not $loc) { throw "短链没有返回跳转地址：$Link" }
    $m = [regex]::Match($loc, '/(?:video|share/video)/(\d{6,})')
    if (-not $m.Success) { throw "无法从跳转地址里取出 aweme_id：$loc" }
    return $m.Groups[1].Value
}

function Get-ShareDom {
    param([string]$AwemeId)

    $edge = Find-Edge
    $profile = Join-Path $env:TEMP ("dsh-douyin-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $domFile = Join-Path $env:TEMP ("dsh-douyin-" + $AwemeId + ".html")
    $errFile = Join-Path $env:TEMP ("dsh-douyin-" + $AwemeId + ".err.txt")
    $share = "https://www.iesdouyin.com/share/video/$AwemeId/"

    try {
        $edgeArgs = @(
            '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
            '--disable-background-networking', '--virtual-time-budget=20000',
            "--user-data-dir=$profile", '--dump-dom', $share
        )
        $errFile = Join-Path $env:TEMP ("dsh-douyin-" + $AwemeId + ".err.txt")
        $proc = Start-Process -FilePath $edge -ArgumentList $edgeArgs -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput $domFile -RedirectStandardError $errFile
        if (-not (Test-Path $domFile) -or (Get-Item $domFile).Length -lt 1000) {
            $err = if (Test-Path $errFile) { Get-Content $errFile -Raw } else { '' }
            throw ("Edge 无头渲染没有输出（exit={0}）：{1}" -f $proc.ExitCode, $err)
        }
        $dom = [IO.File]::ReadAllText($domFile, [Text.Encoding]::UTF8)
    } finally {
        if (-not $KeepProfile) {
            Remove-Item $profile -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item $domFile, $errFile -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $dom) { throw '分享页渲染结果为空（Edge 无头渲染失败）' }
    return $dom
}

function Get-VideoSources {
    param([string]$Dom)
    $urls = @()
    foreach ($m in [regex]::Matches($Dom, '<source[^>]*src="([^"]+)"')) {
        $urls += ($m.Groups[1].Value -replace '&amp;', '&')
    }
    foreach ($m in [regex]::Matches($Dom, '"(https?:\\?/\\?/[^"]*?(?:douyinvod|aweme/v1/play)[^"]*?)"')) {
        $u = $m.Groups[1].Value -replace '\\u002F', '/' -replace '\/', '/' -replace '&amp;', '&'
        if ($u -match '^https?://') { $urls += $u }
    }
    return ($urls | Select-Object -Unique)
}

function Get-Caption {
    param([string]$Dom)
    $m = [regex]::Match($Dom, '<meta[^>]+name="description"[^>]+content="([^"]*)"')
    if (-not $m.Success) { $m = [regex]::Match($Dom, '<meta[^>]+property="og:description"[^>]+content="([^"]*)"') }
    if ($m.Success) {
        return [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value)
    }
    return ''
}

# ---------------- main ----------------
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Write-Host ">>> 解析链接：$Url"
$id = Resolve-AwemeId -Link $Url
Write-Host "    aweme_id = $id"

Write-Host '>>> 无头 Edge 渲染分享页…'
$dom = Get-ShareDom -AwemeId $id
$caption = Get-Caption -Dom $dom
if ($caption) { Write-Host ("    标题/文案：" + $caption.Substring(0, [Math]::Min(90, $caption.Length))) }

$sources = Get-VideoSources -Dom $dom
if (-not $sources -or $sources.Count -eq 0) { throw '页面里没找到视频地址（可能视频已删除/私密，或 Douyin 又改版）' }
Write-Host "    找到 $($sources.Count) 个候选地址"

$outFile = Join-Path $OutDir ("douyin_$id.mp4")
$ok = $false
foreach ($src in $sources) {
    try {
        Invoke-WebRequest -Uri $src -UserAgent $UaIOS -Headers @{ Referer = 'https://www.iesdouyin.com/' } `
            -OutFile $outFile -TimeoutSec 180 -UseBasicParsing
        if ((Get-Item $outFile).Length -gt 50000) { $ok = $true; break }
    } catch { Write-Host "    该地址失败，换下一个：$($_.Exception.Message)" }
}
if (-not $ok) { throw '所有候选地址都下载失败' }

$probe = Find-Ffprobe
$info = [ordered]@{ ok = $true; aweme_id = $id; caption = $caption; file = $outFile; size_mb = [math]::Round((Get-Item $outFile).Length / 1MB, 2) }
if ($probe) {
    $v = & $probe -v error -select_streams v:0 -show_entries 'stream=width,height,codec_name' -show_entries 'format=duration' -of json $outFile 2>$null | ConvertFrom-Json
    if ($v.streams) {
        $info.width = $v.streams[0].width
        $info.height = $v.streams[0].height
        $info.vcodec = $v.streams[0].codec_name
        $info.duration_s = [math]::Round([double]$v.format.duration, 1)
    }
}

if ($Transcribe) {
    $ffmpeg = Find-Ffmpeg
    if (-not $ffmpeg) { throw '转写需要 ffmpeg（找不到）' }
    $python = if (Get-Command python -ErrorAction SilentlyContinue) { 'python' } else { throw '转写需要 Python + faster-whisper' }
    $wav = Join-Path $env:TEMP ("dsh-dy-" + $id + ".wav")
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $ffmpeg -y -loglevel error -i $outFile -vn -ac 1 -ar 16000 -c:a pcm_s16le $wav 2>&1 | Out-Null
    $ErrorActionPreference = $prevEap
    if (-not (Test-Path $wav)) { throw '抽音频失败' }

    $env:PYTHONIOENCODING = 'utf-8'
    if (-not $env:WHISPER_MODEL) {
        $localModel = Join-Path $PSScriptRoot 'models\faster-whisper-small'
        if (Test-Path (Join-Path $localModel 'model.bin')) { $env:WHISPER_MODEL = $localModel }
    }
    $pyOut = & $python (Join-Path $PSScriptRoot 'transcribe.py') $wav 2>&1
    Remove-Item $wav -Force -ErrorAction SilentlyContinue
    try {
        $tr = ($pyOut -join "`n") | ConvertFrom-Json
        $info.transcript = $tr.text
        $info.segments = $tr.segments
    } catch {
        $info.transcript_error = ($pyOut -join ' ').Substring(0, [Math]::Min(300, ($pyOut -join ' ').Length))
    }
}

$info | ConvertTo-Json -Depth 5
