# config generator
# 逻辑与电脑端 muse-config-lib.ps1 的 New-MusePhoneYaml 一致：
#   多源兜底 -> 按 node-scores.json 的实测排名排美国节点 -> 国内直连规则
# output: uno.yaml
#
# 关键设计（2026-12-31 改版）：
#   1) 不再写 proxy-groups：规则里的 PROXY 交给 Shadowrocket 内置策略（=首页当前选中的节点），
#      这样在首页订阅下直接点节点就生效，不用再点进代理分组
#   2) 顺序 = node-scores.json 的 order（本机实测排名）；源里出现的新节点排在这些已知节点之后，
#      不会顶到第一位

param(
    [string]$OutFile = (Join-Path $PSScriptRoot 'uno.yaml')
)

$ErrorActionPreference = 'Stop'

$Sources = @(
    'https://sunmiao4458.github.io/free-proxy-airport/clash.yaml',
    'https://nodes.zhuhai.uk/clash_config.yaml',
    'https://raw.githubusercontent.com/zhuhaiuk/free-nodes/HEAD/clash_config.yaml'
)

function Get-NodeRank {
    $p = Join-Path $PSScriptRoot 'node-scores.json'
    if (-not (Test-Path -LiteralPath $p)) { return [pscustomobject]@{ rank = @(); detail = $null } }
    try {
        $j = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        $det = $null
        if ($j.PSObject.Properties.Name -contains 'detail') { $det = $j.detail }
        return [pscustomobject]@{ rank = @($j.order); detail = $det }
    } catch { return [pscustomobject]@{ rank = @(); detail = $null } }
}

function Get-Text([string]$Url) {
    # 用 WebClient 显式按 UTF-8 取字节再解码：Invoke-WebRequest 在 PS 5.1 下会把 UTF-8 当拉丁字符集读，导致中文节点名乱码
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (X11; Linux x86_64)')
    $wc.Encoding = [System.Text.Encoding]::UTF8
    return $wc.DownloadString($Url)
}

function Get-NodeKey([string]$name) {
    # "🇺🇸 美国 | USA 6" -> "USA 6"
    $parts = $name -split '\|'
    return $parts[$parts.Count - 1].Trim()
}


# ---- v9 backup group (Asia supplement, silent-skip isolated) ----
$BakCountries = @(
    @{ code='HK'; label='HKG'; cn='香港'; flag='🇭🇰' },
    @{ code='TW'; label='TWN'; cn='台湾'; flag='🇹🇼' },
    @{ code='KR'; label='KOR'; cn='韩国'; flag='🇰🇷' },
    @{ code='JP'; label='JPN'; cn='日本'; flag='🇯🇵' },
    @{ code='SG'; label='SGP'; cn='新加坡'; flag='🇸🇬' }
)
$BakUrl = 'https://raw.githubusercontent.com/looomix/Node-Configs/main/configs/clash/light.yaml'
$BakTextCache = Join-Path ([System.IO.Path]::GetTempPath()) 'frieren-backup-light.yaml'
function Get-TextTimed([string]$Url,[int]$TimeoutSec=8) {
    $r = Invoke-WebRequest -Uri $Url -TimeoutSec $TimeoutSec -UseBasicParsing -Headers @{'User-Agent'='Mozilla/5.0'}
    return [System.Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
}
function Get-Scalar([string]$text,[string]$key) {
    $pat = '(?m)(?:^|[{,\s])' + [regex]::Escape($key) + ':\s*("[^"]*"|''[^'']*''|[^,}\r\n]+)'
    if ($text -match $pat) { return $Matches[1].Trim().Trim('"').Trim("'") }
    return ''
}
function ConvertTo-BackupBlock([string]$entry,[string]$newName) {
    $type = Get-Scalar $entry 'type'; $server = Get-Scalar $entry 'server'; $port = Get-Scalar $entry 'port'
    if (-not $type -or -not $server -or -not $port) { return $null }
    if (@('ss','vmess','vless','trojan','hysteria2','hysteria','tuic') -notcontains $type.ToLower()) { return $null }
    $net=(Get-Scalar $entry 'network').ToLower(); if (@('ws','xhttp','grpc') -contains $net) { return $null }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('- name: ' + $newName); $lines.Add('  type: ' + $type)
    $lines.Add('  server: ' + $server); $lines.Add('  port: ' + $port)
    foreach ($k in @('uuid','password','cipher','alterId','network','tls','sni','servername','skip-cert-verify','flow','client-fingerprint','udp','up','down','obfs','obfs-password','congestion-controller','udp-relay-mode','disable-sni','reduce-rtt')) {
        $v = Get-Scalar $entry $k
        if ($v -ne '') { $lines.Add('  ' + $k + ': ' + $v) }
    }
    $wsPath = Get-Scalar $entry 'path'; $wsHost = Get-Scalar $entry 'Host'
    if ((Get-Scalar $entry 'network') -eq 'ws' -and ($wsPath -or $wsHost)) {
        $lines.Add('  ws-opts:')
        if ($wsPath) { $lines.Add('    path: ' + $wsPath) }
        if ($wsHost) { $lines.Add('    headers:'); $lines.Add('      Host: ' + $wsHost) }
    }
    $pub = Get-Scalar $entry 'public-key'; $sid = Get-Scalar $entry 'short-id'
    if ($pub) { $lines.Add('  reality-opts:'); $lines.Add('    public-key: ' + $pub); if ($sid) { $lines.Add('    short-id: ' + $sid) } }
    $rank=3; if ($pub) { $rank=0 } elseif ($type -match 'hysteria|tuic') { $rank=1 } elseif (@('trojan','ss') -contains $type.ToLower()) { $rank=2 }
    return [pscustomobject]@{ name=$newName; type=$type; key=($server+':'+$port+':'+$type); lines=$lines.ToArray(); rank=$rank; idx=0 }
}
function Get-BackupNodes {
    # v14: phone cov = sea-selected live nodes from node-scores.json bakNodes (no source fetch in cloud)
    $rank = @(); $detail = $null; $sel = @()
    try {
        $j = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'node-scores.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.PSObject.Properties.Name -contains 'orderBak') { $rank = @($j.orderBak) }
        if ($j.PSObject.Properties.Name -contains 'detailBak') { $detail = $j.detailBak }
        if ($j.PSObject.Properties.Name -contains 'bakNodes') { $sel = @($j.bakNodes) }
    } catch { }
    $names = New-Object System.Collections.Generic.List[string]
    $blocks = New-Object System.Collections.Generic.List[object]
    foreach ($c in $BakCountries) {
        $nodes = @($sel | Where-Object { [string]$_.country -eq $c.code } | Select-Object -First 5)
        $rows = @()
        for ($i = 0; $i -lt $nodes.Count; $i++) {
            $lab = Get-NodeKey ([string]$nodes[$i].name); $sc = 0.0
            if ($detail -and ($detail.PSObject.Properties.Name -contains $lab)) { try { $sc = [double]$detail.$lab.score } catch { } }
            $ri = [array]::IndexOf($rank, $lab); if ($ri -lt 0) { $ri = 1000 + $i }
            $rows += [pscustomobject]@{ node = $nodes[$i]; score = $sc; ri = $ri; idx = $i }
        }
        foreach ($r in ($rows | Sort-Object @{Expression={-1*$_.score}},ri,idx)) {
            $names.Add([string]$r.node.name); $blocks.Add(@($r.node.lines))
        }
    }
    return [pscustomobject]@{ names = $names.ToArray(); blocks = $blocks.ToArray() }
}

function Build-Yaml([string]$text, $rankInfo) {
    $rank = @($rankInfo.rank); $detail = $rankInfo.detail
    $lines = $text -split "`r?`n"

    $proxiesIdx = -1
    $cutIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($proxiesIdx -lt 0 -and $lines[$i] -match '^proxies:') { $proxiesIdx = $i; continue }
        if ($proxiesIdx -ge 0 -and $cutIdx -lt 0 -and $lines[$i] -match '^(proxy-groups|rules):') { $cutIdx = $i; break }
    }
    if ($proxiesIdx -lt 0 -or $cutIdx -lt 0) { throw '源格式不匹配：缺少 proxies 或 proxy-groups/rules 段' }

    # 按条目切分节点定义（每条以 "- " 开头），只留美国节点：文件更小、导入更快
    $usPat = '美国|United\s*States|🇺🇸|\bUS\b|USA'
    $rawLines = @($lines[($proxiesIdx + 1)..($cutIdx - 1)] | Where-Object { $_ -match '\S' })

    $entries = New-Object System.Collections.Generic.List[object]
    $cur = $null
    foreach ($l in $rawLines) {
        if ($l -match '^-\s') {
            if ($cur) { $entries.Add($cur) }
            $cur = New-Object System.Collections.Generic.List[string]
            $cur.Add($l)
        } elseif ($null -ne $cur) { $cur.Add($l) }
    }
    if ($cur) { $entries.Add($cur) }

    $names = New-Object System.Collections.Generic.List[string]
    $kept = New-Object System.Collections.Generic.List[object]
    foreach ($e in $entries) {
        if ($e[0] -match 'name:\s*(.+)$') {
            $nm = $Matches[1].Trim()
            if ($nm -match $usPat) { $names.Add($nm); $kept.Add($e) }
        }
    }
    $names = @($names | Select-Object -Unique)
    if ($names.Count -lt 3) { throw "美国节点只有 $($names.Count) 个，判定为不合格源" }
    $us = @($names)

    # ---- 排序：先按 node-scores.json 的实测排名，未收录的新节点排在已知节点之后 ----
    $ordered = New-Object System.Collections.Generic.List[string]
    foreach ($label in $rank) {
        foreach ($n in $us) {
            if ((Get-NodeKey $n) -eq $label -and -not $ordered.Contains($n)) { $ordered.Add($n) }
        }
    }
    foreach ($n in $us) { if (-not $ordered.Contains($n)) { $ordered.Add($n) } }
    # v26: drop measured-dead (score=0) US nodes when >=3 alive remain; unknown new nodes kept after alive
    if ($detail) {
        $alive = @(); $unknown = @(); $dead = @()
        foreach ($n in $ordered) {
            $lab = Get-NodeKey $n
            if ($detail.PSObject.Properties.Name -contains $lab) {
                $sc = 0.0; try { $sc = [double]$detail.$lab.score } catch { }
                if ($sc -gt 0) { $alive += $n } else { $dead += $n }
            } else { $unknown += $n }
        }
        if ($alive.Count -ge 3) { $ordered = New-Object System.Collections.Generic.List[string]; foreach ($n in @($alive + $unknown)) { $ordered.Add($n) } }
    }
    $us = @($ordered)

    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('mixed-port: 7890')
    $out.Add('allow-lan: false')
    $out.Add('mode: rule')
    $out.Add('log-level: warning')
    $out.Add('ipv6: false')
    $out.Add('proxies:')
    # 节点定义按排名输出：手机 App 里看到的列表顺序 = 实测优先级
    $byName = @{}
    foreach ($e in $kept) {
        if ($e[0] -match 'name:\s*(.+)$') { $byName[$Matches[1].Trim()] = $e }
    }
    foreach ($n in $us) {
        if ($byName.ContainsKey($n)) { foreach ($l in $byName[$n]) { $out.Add($l) } }
    }

    # v9: backup group appended; failure silent, US part always complete (US>=3 checked above)
    $bakNames = @()
    try {
        $bak = Get-BackupNodes
        $mainKeys = @{}
        foreach ($e in $kept) { foreach ($ln in $e) {
            if ($ln -match '^\s*server:\s*(\S+)') { $script:tmpSrv = $Matches[1].Trim('"').Trim("'") }
            if ($ln -match '^\s*port:\s*(\d+)' -and $script:tmpSrv) { $mainKeys[$script:tmpSrv + ':' + $Matches[1]] = $true; $script:tmpSrv = $null }
        } }
        for ($bi=0; $bi -lt $bak.names.Count; $bi++) {
            $blk=@($bak.blocks[$bi]); $srv=''; $prt=''
            foreach ($ln in $blk) {
                if ($ln -match '^\s*server:\s*(\S+)') { $srv=$Matches[1] }
                if ($ln -match '^\s*port:\s*(\d+)') { $prt=$Matches[1] }
            }
            if ($srv -and $mainKeys.ContainsKey($srv + ':' + $prt)) { continue }
            foreach ($ln in $blk) { $out.Add($ln) }
            $bakNames += $bak.names[$bi]
        }
    } catch { $bakNames = @() }
    # v11: 手机主组 uno（美国节点）+ cov；规则指向 uno
    $out.Add('proxy-groups:')
    $out.Add('- name: uno')
    $out.Add('  type: select')
    $out.Add('  proxies:')
    foreach ($n in $us) { $out.Add('  - "' + $n.Replace('"','\"') + '"') }
    if ($bakNames.Count -gt 0) {
        $out.Add('- name: "cov"')
        $out.Add('  type: select')
        $out.Add('  proxies:')
        foreach ($n in $bakNames) { $out.Add('  - "' + $n.Replace('"','\"') + '"') }
    }
    $out.Add('rules:')
    foreach ($r in @(
            '- DOMAIN-SUFFIX,muse.ai,uno',
            '- DOMAIN-SUFFIX,meta.ai,uno',
            '- DOMAIN-SUFFIX,openai.com,uno',
            '- DOMAIN-SUFFIX,chatgpt.com,uno',
            '- DOMAIN-SUFFIX,claude.ai,uno',
            '- DOMAIN-SUFFIX,anthropic.com,uno',
            '- GEOIP,CN,DIRECT',
            '- MATCH,uno'
        )) { $out.Add($r) }

    return ($out -join "`n")
}

$rank = Get-NodeRank
$lastError = $null
foreach ($src in $Sources) {
    try {
        $text = Get-Text $src
        $body = Build-Yaml $text $rank
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')
        $note = "# profile-title: uno`n# 生成时间(UTC)：$stamp`n"
        $full = $note + $body
        [System.IO.File]::WriteAllText($OutFile, $full, (New-Object System.Text.UTF8Encoding($false)))
        # v7 transition: keep legacy name until workflow references uno.yaml only
        $wf = Join-Path $PSScriptRoot '.github/workflows/refresh.yml'
        $wfText = if (Test-Path -LiteralPath $wf) { [System.IO.File]::ReadAllText($wf, [System.Text.Encoding]::UTF8) } else { '' }
        if ($wfText -match 'muse-phone\.yaml') {
            [System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'muse-phone.yaml'), $full, (New-Object System.Text.UTF8Encoding($false)))
        }
        $usCount = ([regex]::Matches($full, 'USA')).Count
        Write-Host "OK: $src -> $OutFile ($($full.Length) chars, USA 引用 $usCount 处)"
        exit 0
    } catch {
        $lastError = $_.Exception.Message
        Write-Host "源失败 $src : $lastError"
    }
}
throw "所有源都不可用：$lastError"
