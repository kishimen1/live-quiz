<#
  勉強会用リアルタイム回答ツールの中継サーバー（PowerShell版）

  Windows 10/11 に標準で入っている Windows PowerShell 5.1 で動きます。
  インストールや管理者権限は不要です。start_windows.bat から起動してください。

  中継サーバーは出題や集計の判断をしません。講師画面（/host）が送った表示内容を
  参加者に配り、参加者の回答を受け取って講師画面へ渡すだけです。
  回答や表示内容はこのPCのメモリー上にだけ置き、外部のサービスへは送りません。
  通信の仕様は live_quiz_server.py（Python版）と同じです。

  使い方（PowerShell から直接起動する場合）:
    powershell -NoProfile -ExecutionPolicy Bypass -File .\live_quiz_server.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File .\live_quiz_server.ps1 -Port 8080 -NoBrowser
#>
param(
  [int]$Port = 8000,
  [switch]$NoBrowser
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$Version = '1.0'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$WebDir = Join-Path $Root 'web'
$SetsDir = Join-Path $Root 'sets'
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Latin1 = [System.Text.Encoding]::GetEncoding(28591)

$MaxHeaderBytes = 16384
$MaxAnswerBytes = 4096
$MaxStateBytes = 1000000
$MaxEvents = 100000
$MaxEventsPerResponse = 2000
$MaxSetFiles = 50
$MaxSetBytes = 1000000
$OnlineMs = 15000
$RateWindowMs = 10000
$RateLimit = 20
$IdleTimeoutMs = 10000
$Csp = "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

# ---- 中継する内容（メモリー上だけに置く） ----
$Boot = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$script:StateVersion = 0
$script:StateFull = $Utf8.GetBytes('{"v":0,"boot":"' + $Boot + '","state":null}')
$Events = New-Object 'System.Collections.Generic.List[string]'
$script:Seq = 0
$Seen = @{}
$Rate = @{}
$Clock = [System.Diagnostics.Stopwatch]::StartNew()
$script:LastTitle = 0

function Get-LanAddresses {
  $list = New-Object 'System.Collections.Generic.List[string]'
  foreach ($target in @('8.8.8.8', '10.255.255.255')) {
    try {
      $udp = New-Object System.Net.Sockets.Socket([System.Net.Sockets.AddressFamily]::InterNetwork, [System.Net.Sockets.SocketType]::Dgram, [System.Net.Sockets.ProtocolType]::Udp)
      try {
        $udp.Connect([System.Net.IPAddress]::Parse($target), 80)   # UDPのConnectはパケットを送らない
        $ip = $udp.LocalEndPoint.Address.ToString()
        if (-not $list.Contains($ip)) { $list.Add($ip) }
      } finally { $udp.Close() }
    } catch { }
  }
  try {
    foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
      if ($ni.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
      if ($ni.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
      foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
        if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
        $ip = $ua.Address.ToString()
        if (-not $list.Contains($ip)) { $list.Add($ip) }
      }
    }
  } catch { }
  $result = New-Object 'System.Collections.Generic.List[string]'
  foreach ($ip in $list) {
    if ($ip.StartsWith('127.') -or $ip.StartsWith('169.254.') -or $ip.StartsWith('0.')) { continue }
    $result.Add($ip)
  }
  return $result.ToArray()   # 呼び出し側は @(Get-LanAddresses) で受け取る
}

function ConvertTo-JsonString([string]$Text) {
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append('"')
  foreach ($ch in $Text.ToCharArray()) {
    $code = [int]$ch
    if ($code -eq 34) { [void]$sb.Append('\"') }
    elseif ($code -eq 92) { [void]$sb.Append('\\') }
    elseif ($code -lt 32 -or $code -eq 0x2028 -or $code -eq 0x2029) { [void]$sb.Append(('\u{0:x4}' -f $code)) }
    else { [void]$sb.Append($ch) }
  }
  [void]$sb.Append('"')
  return $sb.ToString()
}

function Get-OnlineCount {
  $now = $Clock.ElapsedMilliseconds
  $n = 0
  foreach ($t in $Seen.Values) { if (($now - $t) -lt $OnlineMs) { $n++ } }
  return $n
}

function Set-Seen([string]$ParticipantId) {
  if ($Seen.ContainsKey($ParticipantId) -or $Seen.Count -lt 5000) { $Seen[$ParticipantId] = $Clock.ElapsedMilliseconds }
}

function Test-ParticipantId([string]$Value) {
  return ($null -ne $Value) -and ($Value -cmatch '^[A-Za-z0-9_-]{8,40}$')
}

function Send-Bytes($Conn, [int]$Code, [byte[]]$Body, [string]$ContentType) {
  $reason = switch ($Code) {
    200 { 'OK' } 204 { 'No Content' } 400 { 'Bad Request' } 403 { 'Forbidden' } 404 { 'Not Found' }
    405 { 'Method Not Allowed' } 413 { 'Payload Too Large' } 429 { 'Too Many Requests' }
    500 { 'Internal Server Error' } 503 { 'Service Unavailable' } default { 'OK' }
  }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append("HTTP/1.1 $Code $reason`r`n")
  [void]$sb.Append("Content-Type: $ContentType`r`n")
  [void]$sb.Append("Content-Length: $($Body.Length)`r`n")
  [void]$sb.Append("Cache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nReferrer-Policy: no-referrer`r`nConnection: close`r`n")
  if ($ContentType.StartsWith('text/html')) { [void]$sb.Append("Content-Security-Policy: $Csp`r`n") }
  [void]$sb.Append("`r`n")
  $head = $Latin1.GetBytes($sb.ToString())
  $Conn.Stream.Write($head, 0, $head.Length)
  if ($Conn.Method -ne 'HEAD' -and $Body.Length -gt 0) { $Conn.Stream.Write($Body, 0, $Body.Length) }
  $Conn.Stream.Flush()
}

function Send-Json($Conn, [int]$Code, [string]$Json) {
  Send-Bytes $Conn $Code ($Utf8.GetBytes($Json)) 'application/json; charset=utf-8'
}

function Send-File($Conn, [string]$Name) {
  $path = Join-Path $WebDir $Name
  if (-not (Test-Path -LiteralPath $path)) { Send-Json $Conn 500 '{"error":"file_missing"}'; return }
  Send-Bytes $Conn 200 ([System.IO.File]::ReadAllBytes($path)) 'text/html; charset=utf-8'
}

$ForbiddenHtml = $Utf8.GetBytes(@'
<!DOCTYPE html><html lang="ja"><head><meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><title>講師画面</title></head>
<body style="font-family:sans-serif;max-width:40em;margin:3em auto;padding:0 16px;line-height:1.8">
<h1 style="font-size:1.3em">講師画面は、サーバーを起動したPCでだけ開けます</h1>
<p>サーバーを起動したPCのブラウザーで <code>http://localhost:ポート番号/host</code> を開いてください。</p>
<p>参加する方は、このアドレスの末尾の <code>/host</code> を消して開き直してください。</p>
</body></html>
'@)

function Test-HostRequest($Req) {
  # 講師用の操作は、サーバーを起動したPC自身からの接続だけに許す
  if (-not [System.Net.IPAddress]::IsLoopback($Req.Remote)) { return $false }
  $h = ''
  if ($Req.Headers.ContainsKey('host')) { $h = ([string]$Req.Headers['host']).ToLowerInvariant() }
  if ($h.StartsWith('[')) {
    $end = $h.IndexOf(']', [System.StringComparison]::Ordinal)
    if ($end -lt 0) { return $false }
    $name = $h.Substring(0, $end + 1)
  } else {
    $name = $h.Split(':')[0]
  }
  return ($name -ceq 'localhost' -or $name -ceq '127.0.0.1' -or $name -ceq '[::1]')
}

function Read-Request($Conn) {
  $len = [int]$Conn.Buf.Length
  if ($len -eq 0) { return $null }
  $bytes = $Conn.Buf.GetBuffer()
  $text = $Latin1.GetString($bytes, 0, [Math]::Min($len, $MaxHeaderBytes))
  $headerEnd = $text.IndexOf("`r`n`r`n", [System.StringComparison]::Ordinal)
  if ($headerEnd -lt 0) {
    if ($len -ge $MaxHeaderBytes) { return @{ Error = 400 } }
    return $null
  }
  $lines = $text.Substring(0, $headerEnd) -split "`r`n"
  $first = $lines[0] -split ' '
  if ($first.Count -lt 3) { return @{ Error = 400 } }
  $headers = @{}
  for ($k = 1; $k -lt $lines.Count; $k++) {
    $colon = $lines[$k].IndexOf(':', [System.StringComparison]::Ordinal)
    if ($colon -gt 0) { $headers[$lines[$k].Substring(0, $colon).Trim().ToLowerInvariant()] = $lines[$k].Substring($colon + 1).Trim() }
  }
  $contentLength = 0
  if ($headers.ContainsKey('content-length')) {
    if (-not [int]::TryParse([string]$headers['content-length'], [ref]$contentLength) -or $contentLength -lt 0) { return @{ Error = 400 } }
  }
  if ($contentLength -gt $MaxStateBytes) { return @{ Error = 413 } }
  $bodyStart = $headerEnd + 4
  if ($len -lt ($bodyStart + $contentLength)) { return $null }
  $body = New-Object byte[] $contentLength
  if ($contentLength -gt 0) { [Array]::Copy($bytes, $bodyStart, $body, 0, $contentLength) }
  $target = $first[1]
  $path = $target
  $query = @{}
  $qmark = $target.IndexOf('?', [System.StringComparison]::Ordinal)
  if ($qmark -ge 0) {
    $path = $target.Substring(0, $qmark)
    foreach ($pair in $target.Substring($qmark + 1).Split('&')) {
      if ($pair.Length -eq 0) { continue }
      $eq = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
      try {
        if ($eq -gt 0) { $query[[Uri]::UnescapeDataString($pair.Substring(0, $eq))] = [Uri]::UnescapeDataString($pair.Substring($eq + 1).Replace('+', ' ')) }
        else { $query[[Uri]::UnescapeDataString($pair)] = '' }
      } catch { }
    }
  }
  return @{
    Error = 0; Method = $first[0].ToUpperInvariant(); Path = $path; Query = $query; Headers = $headers; Body = $body
    Remote = $Conn.Client.Client.RemoteEndPoint.Address
  }
}

function Get-QueryValue($Req, [string]$Name) {
  if ($Req.Query.ContainsKey($Name)) { return [string]$Req.Query[$Name] }
  return ''
}

function Invoke-Route($Conn, $Req) {
  $Conn.Method = $Req.Method
  $path = $Req.Path
  if ($Req.Method -eq 'GET' -or $Req.Method -eq 'HEAD') {
    if ($path -eq '/' -or $path -eq '/join' -or $path -eq '/index.html') { Send-File $Conn 'join.html'; return }
    if ($path -eq '/host') {
      if (Test-HostRequest $Req) { Send-File $Conn 'host.html' } else { Send-Bytes $Conn 403 $ForbiddenHtml 'text/html; charset=utf-8' }
      return
    }
    if ($path -eq '/api/state') {
      $participant = Get-QueryValue $Req 'pid'
      if (Test-ParticipantId $participant) { Set-Seen $participant }
      if ((Get-QueryValue $Req 'v') -ceq [string]$script:StateVersion -and (Get-QueryValue $Req 'b') -ceq $Boot) {
        Send-Json $Conn 200 ('{"v":' + $script:StateVersion + ',"boot":"' + $Boot + '","same":1}')
      } else {
        Send-Bytes $Conn 200 $script:StateFull 'application/json; charset=utf-8'
      }
      return
    }
    if ($path -eq '/api/events') {
      if (-not (Test-HostRequest $Req)) { Send-Json $Conn 403 '{"error":"host_only"}'; return }
      $since = 0
      [void][int]::TryParse((Get-QueryValue $Req 'since'), [ref]$since)
      if ($since -lt 0) { $since = 0 }
      $count = [Math]::Max(0, [Math]::Min($MaxEventsPerResponse, $Events.Count - $since))
      $joined = ''
      if ($count -gt 0) { $joined = [string]::Join(',', $Events.GetRange($since, $count).ToArray()) }
      $more = 'false'
      if (($since + $count) -lt $Events.Count) { $more = 'true' }
      Send-Json $Conn 200 ('{"boot":"' + $Boot + '","last":' + $script:Seq + ',"more":' + $more + ',"online":' + (Get-OnlineCount) + ',"events":[' + $joined + ']}')
      return
    }
    if ($path -eq '/api/info') {
      if (-not (Test-HostRequest $Req)) { Send-Json $Conn 403 '{"error":"host_only"}'; return }
      $addrs = @(Get-LanAddresses | ForEach-Object { ConvertTo-JsonString $_ })
      Send-Json $Conn 200 ('{"boot":"' + $Boot + '","port":' + $script:ActualPort + ',"addrs":[' + ([string]::Join(',', $addrs)) + '],"server":"powershell","version":"' + $Version + '"}')
      return
    }
    if ($path -eq '/api/sets') {
      if (-not (Test-HostRequest $Req)) { Send-Json $Conn 403 '{"error":"host_only"}'; return }
      $items = New-Object 'System.Collections.Generic.List[string]'
      if (Test-Path -LiteralPath $SetsDir) {
        $files = @(Get-ChildItem -LiteralPath $SetsDir -Filter '*.json' -File | Sort-Object Name | Select-Object -First $MaxSetFiles)
        foreach ($f in $files) {
          $nameJson = ConvertTo-JsonString $f.Name
          if ($f.Length -gt $MaxSetBytes) { $items.Add('{"file":' + $nameJson + ',"error":"too_large"}'); continue }
          try { $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($f.FullName)) } catch { continue }
          $items.Add('{"file":' + $nameJson + ',"b":"' + $b64 + '"}')
        }
      }
      Send-Json $Conn 200 ('{"sets":[' + ([string]::Join(',', $items.ToArray())) + ']}')
      return
    }
    if ($path -eq '/favicon.ico') { Send-Bytes $Conn 204 (New-Object byte[] 0) 'text/plain'; return }
    Send-Json $Conn 404 '{"error":"not_found"}'
    return
  }
  if ($Req.Method -eq 'POST') {
    if (-not $Req.Headers.ContainsKey('x-lq') -or [string]$Req.Headers['x-lq'] -ne '1') { Send-Json $Conn 403 '{"error":"missing_header"}'; return }
    if ($path -eq '/api/answer') {
      $participant = Get-QueryValue $Req 'pid'
      if (-not (Test-ParticipantId $participant)) { Send-Json $Conn 400 '{"error":"bad_pid"}'; return }
      if ($Req.Body.Length -gt $MaxAnswerBytes) { Send-Json $Conn 413 '{"error":"bad_body"}'; return }
      $now = $Clock.ElapsedMilliseconds
      $window = $null
      if ($Rate.ContainsKey($participant)) { $window = $Rate[$participant] }
      if ($null -eq $window -or ($now - $window[0]) -gt $RateWindowMs) {
        if ($Rate.Count -gt 20000) { $Rate.Clear() }
        $window = @($now, 0)
        $Rate[$participant] = $window
      }
      if ($window[1] -ge $RateLimit) { Send-Json $Conn 429 '{"error":"too_many"}'; return }
      if ($Events.Count -ge $MaxEvents) { Send-Json $Conn 503 '{"error":"full"}'; return }
      $window[1] = $window[1] + 1
      $script:Seq++
      $t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
      $Events.Add('{"s":' + $script:Seq + ',"p":"' + $participant + '","t":' + $t + ',"b":"' + [Convert]::ToBase64String($Req.Body) + '"}')
      Set-Seen $participant
      Send-Json $Conn 200 ('{"ok":1,"seq":' + $script:Seq + '}')
      return
    }
    if ($path -eq '/api/state') {
      if (-not (Test-HostRequest $Req)) { Send-Json $Conn 403 '{"error":"host_only"}'; return }
      try { $text = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($Req.Body).Trim() } catch { Send-Json $Conn 400 '{"error":"bad_json"}'; return }
      if (-not ($text.StartsWith('{') -and $text.EndsWith('}'))) { Send-Json $Conn 400 '{"error":"bad_json"}'; return }
      $script:StateVersion++
      $script:StateFull = $Utf8.GetBytes('{"v":' + $script:StateVersion + ',"boot":"' + $Boot + '","state":' + $text + '}')
      Send-Json $Conn 200 ('{"ok":1,"v":' + $script:StateVersion + '}')
      return
    }
    Send-Json $Conn 404 '{"error":"not_found"}'
    return
  }
  # 他のサイトからの呼び出し（CORS の事前確認など）には応じない
  Send-Json $Conn 405 '{"error":"method_not_allowed"}'
}

function Close-Conn($Conn) {
  try { $Conn.Client.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Send) } catch { }
  try { $Conn.Stream.Close() } catch { }
  try { $Conn.Client.Close() } catch { }
}

# ---- 起動 ----
foreach ($name in @('host.html', 'join.html')) {
  if (-not (Test-Path -LiteralPath (Join-Path $WebDir $name))) {
    Write-Host "web\$name が見つかりません。フォルダーの構成を確かめてください。" -ForegroundColor Red
    exit 1
  }
}

$listener = $null
$script:ActualPort = 0
for ($p = $Port; $p -le ($Port + 10); $p++) {
  try {
    $candidate = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $p)
    try { $candidate.ExclusiveAddressUse = $true } catch { }
    $candidate.Start(128)
    $listener = $candidate
    $script:ActualPort = $p
    break
  } catch { }
}
if ($null -eq $listener) {
  Write-Host "ポート $Port 〜 $($Port + 10) がすべて使用中のため、起動できませんでした。" -ForegroundColor Red
  exit 1
}

$hostUrl = "http://localhost:$($script:ActualPort)/host"
$addrList = @(Get-LanAddresses)
Write-Host ('=' * 62)
Write-Host ' リアルタイム回答ツール（PowerShell版）を起動しました'
Write-Host ('=' * 62)
Write-Host " 講師画面（このPCで開く）: $hostUrl"
if ($addrList.Count -gt 0) {
  foreach ($ip in $addrList) { Write-Host " 参加用アドレス           : http://$($ip):$($script:ActualPort)/" }
} else {
  Write-Host ' 参加用アドレス: ネットワークに接続していないため表示できません' -ForegroundColor Yellow
}
Write-Host ''
Write-Host ' ・初めて起動したときに「Windows セキュリティの重要な警告」が出たら、'
Write-Host '   「プライベート ネットワーク」に印を付けて［アクセスを許可する］を押してください。'
Write-Host ' ・この黒い画面は閉じずに、最小化しておいてください（閉じると終了します）。'
Write-Host ' ・終了するには、この画面で Ctrl+C を押すか、画面を閉じてください。'
Write-Host ('-' * 62)

if (-not $NoBrowser) {
  $opened = $false
  try { Start-Process -FilePath 'msedge.exe' -ArgumentList "--app=$hostUrl" -ErrorAction Stop; $opened = $true } catch { }
  if (-not $opened) { try { Start-Process $hostUrl -ErrorAction Stop; $opened = $true } catch { } }
  if (-not $opened) { Write-Host " ブラウザーで $hostUrl を開いてください。" -ForegroundColor Yellow }
}

$conns = New-Object System.Collections.ArrayList
$chunk = New-Object byte[] 65536
try {
  while ($true) {
    $busy = $false
    while ($listener.Pending()) {
      $tcp = $listener.AcceptTcpClient()
      try { $tcp.NoDelay = $true; $tcp.SendTimeout = 5000 } catch { }
      [void]$conns.Add(@{ Client = $tcp; Stream = $tcp.GetStream(); Buf = (New-Object System.IO.MemoryStream); Start = $Clock.ElapsedMilliseconds; Method = 'GET' })
      $busy = $true
    }
    for ($i = $conns.Count - 1; $i -ge 0; $i--) {
      $c = $conns[$i]
      $done = $false
      try {
        $avail = $c.Client.Available
        if ($avail -gt 0) {
          $n = $c.Stream.Read($chunk, 0, [Math]::Min($chunk.Length, $avail))
          if ($n -gt 0) { $c.Buf.Write($chunk, 0, $n); $busy = $true }
          if ($c.Buf.Length -gt ($MaxStateBytes + $MaxHeaderBytes)) { $done = $true }
        } elseif ($c.Client.Client.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead) -and $c.Client.Available -eq 0) {
          $done = $true   # 相手が接続を閉じた
        }
        if (-not $done) {
          $req = Read-Request $c
          if ($null -ne $req) {
            if ($req.Error -ne 0) {
              if ($req.Error -eq 413) { Send-Json $c 413 '{"error":"too_large"}' } else { Send-Json $c 400 '{"error":"bad_request"}' }
            } else {
              Invoke-Route $c $req
            }
            $done = $true
            $busy = $true
          } elseif (($Clock.ElapsedMilliseconds - $c.Start) -gt $IdleTimeoutMs) {
            $done = $true
          }
        }
      } catch {
        $done = $true
      }
      if ($done) { Close-Conn $c; $conns.RemoveAt($i) }
    }
    if (($Clock.ElapsedMilliseconds - $script:LastTitle) -gt 3000) {
      $script:LastTitle = $Clock.ElapsedMilliseconds
      try { $Host.UI.RawUI.WindowTitle = "リアルタイム回答 - 接続 $(Get-OnlineCount) 人 / 受信 $($script:Seq) 件" } catch { }
    }
    if (-not $busy) { Start-Sleep -Milliseconds 5 }
  }
} finally {
  foreach ($c in $conns) { Close-Conn $c }
  try { $listener.Stop() } catch { }
  Write-Host ''
  Write-Host 'リアルタイム回答ツールを終了しました。'
}
