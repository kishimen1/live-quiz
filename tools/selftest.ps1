<#
  中継サーバーの自己テスト（Windows PowerShell 5.1 で動く版）

  先に start_windows.bat でサーバーを起動してから、別の画面で tools\selftest_windows.bat を
  ダブルクリックして実行します。参加者が接続する前に実行してください
  （テスト用の表示内容を一時的に送り、終了時に元へ戻します）。

    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\selftest.ps1 -Port 8000
#>
param([int]$Port = 8000)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$Base = "http://localhost:$Port"
$script:Results = New-Object 'System.Collections.Generic.List[bool]'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Check([string]$Name, [bool]$Ok, [string]$Detail) {
  $script:Results.Add($Ok)
  $line = $(if ($Ok) { '[OK] ' } else { '[NG] ' }) + $Name
  if ($Detail) { $line += '：' + $Detail }
  if ($Ok) { Write-Host $line } else { Write-Host $line -ForegroundColor Red }
}

function Get-Prop($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $null }
  $p = $Obj.PSObject.Properties[$Name]
  if ($null -eq $p) { return $null }
  return $p.Value
}

function Invoke-Http([string]$Method, [string]$Path, $Body, [hashtable]$Headers, [string]$HostHeader) {
  $req = [System.Net.HttpWebRequest]::Create($Base + $Path)
  $req.Method = $Method
  $req.Timeout = 5000
  $req.KeepAlive = $false
  if ($HostHeader) { $req.Host = $HostHeader }
  if ($Headers) {
    foreach ($k in $Headers.Keys) {
      if ($k -eq 'Content-Type') { $req.ContentType = $Headers[$k] } else { $req.Headers[$k] = $Headers[$k] }
    }
  }
  if ($null -ne $Body) {
    $bytes = $Utf8.GetBytes([string]$Body)
    $req.ContentLength = $bytes.Length
    $s = $req.GetRequestStream()
    $s.Write($bytes, 0, $bytes.Length)
    $s.Close()
  }
  $resp = $null
  try {
    $resp = $req.GetResponse()
  } catch {
    $ex = $_.Exception
    while ($null -ne $ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
    if ($null -ne $ex -and $null -ne $ex.Response) { $resp = $ex.Response } else { throw }
  }
  $code = [int]$resp.StatusCode
  $csp = [string]$resp.Headers['Content-Security-Policy']
  $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), $Utf8)
  $text = $reader.ReadToEnd()
  $reader.Close()
  $resp.Close()
  return @{ Code = $code; Text = $text; Csp = $csp }
}

$J = @{ 'X-LQ' = '1'; 'Content-Type' = 'application/json' }
Write-Host "調べるサーバー：$Base"
try {
  $r = Invoke-Http 'GET' '/' $null $null $null
  Write-Check '参加者画面（/）' ($r.Code -eq 200 -and $r.Text.Contains('リアルタイム回答')) "HTTP $($r.Code)"
  Write-Check '参加者画面のセキュリティ用ヘッダー' ($r.Csp.Contains("default-src 'self'")) ''
  $r = Invoke-Http 'GET' '/host' $null $null $null
  Write-Check '講師画面（/host、このPCから）' ($r.Code -eq 200 -and $r.Text.Contains('QR-BEGIN')) "HTTP $($r.Code)"
  $r = Invoke-Http 'GET' '/api/info' $null $null $null
  $info = $null
  if ($r.Code -eq 200) { $info = $r.Text | ConvertFrom-Json }
  $server = [string](Get-Prop $info 'server')
  $addrs = @(Get-Prop $info 'addrs')
  Write-Check 'サーバー情報（/api/info）' ($server -eq 'powershell' -or $server -eq 'python') ("$server $(Get-Prop $info 'version')・ポート $(Get-Prop $info 'port')・アドレス " + ($(if ($addrs.Count -gt 0 -and $null -ne $addrs[0]) { $addrs -join ', ' } else { 'なし' })))
  $r = Invoke-Http 'GET' '/api/sets' $null $null $null
  $titles = New-Object 'System.Collections.Generic.List[string]'
  if ($r.Code -eq 200) {
    foreach ($s in @(Get-Prop ($r.Text | ConvertFrom-Json) 'sets')) {
      try { $titles.Add([string](Get-Prop ($Utf8.GetString([Convert]::FromBase64String((Get-Prop $s 'b'))) | ConvertFrom-Json) 'title')) }
      catch { $titles.Add("$(Get-Prop $s 'file')（読み込めない）") }
    }
  }
  Write-Check '問題セット（/api/sets）' ($titles.Count -gt 0) ($titles -join '、')

  # 表示内容の受け渡し（終わったら元に戻す）
  $r = Invoke-Http 'GET' '/api/state?pid=selftest0000&v=-1' $null $null $null
  $marker = '"state":'
  $origRaw = $r.Text.Substring($r.Text.IndexOf($marker, [System.StringComparison]::Ordinal) + $marker.Length)
  $origRaw = $origRaw.Substring(0, $origRaw.Length - 1)
  $r = Invoke-Http 'POST' '/api/state' '{"app":"selftest"}' @{ 'Content-Type' = 'application/json' } $null
  Write-Check '合図のヘッダーがない送信を断る' ($r.Code -eq 403) "HTTP $($r.Code)"
  $nonce = [Guid]::NewGuid().ToString('N').Substring(0, 8)
  $r = Invoke-Http 'POST' '/api/state' ('{"app":"selftest","text":"日本語の確認","n":"' + $nonce + '"}') $J $null
  Write-Check '表示内容を受け取る（講師画面→サーバー）' ($r.Code -eq 200) "HTTP $($r.Code)"
  $r = Invoke-Http 'GET' '/api/state?pid=selftest0000&v=-1' $null $null $null
  $st = $r.Text | ConvertFrom-Json
  $state = Get-Prop $st 'state'
  Write-Check '表示内容を配る（サーバー→参加者）' ((Get-Prop $state 'text') -eq '日本語の確認' -and (Get-Prop $state 'n') -eq $nonce) ''
  $r = Invoke-Http 'GET' ("/api/state?pid=selftest0000&v=$(Get-Prop $st 'v')&b=$(Get-Prop $st 'boot')") $null $null $null
  Write-Check '変化がないときは短い応答を返す' ((Get-Prop ($r.Text | ConvertFrom-Json) 'same') -eq 1) ''

  # 回答の受け渡し
  $r = Invoke-Http 'GET' '/api/events?since=0' $null $null $null
  $start = Get-Prop ($r.Text | ConvertFrom-Json) 'last'
  $pidValue = 'selftest' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
  $answer = '{"sid":"selftest","qid":"Q1","c":"A","f":3,"x":"記入の確認 <b>&"}'
  $r = Invoke-Http 'POST' '/api/answer?pid=bad!' $answer $J $null
  Write-Check '形式の違う端末IDを断る' ($r.Code -eq 400) "HTTP $($r.Code)"
  $r = Invoke-Http 'POST' "/api/answer?pid=$pidValue" $answer $J $null
  Write-Check '回答を受け取る（参加者→サーバー）' ($r.Code -eq 200) "HTTP $($r.Code)"
  $r = Invoke-Http 'GET' "/api/events?since=$start" $null $null $null
  $ev = $r.Text | ConvertFrom-Json
  $decoded = $null
  foreach ($e in @(Get-Prop $ev 'events')) {
    if ((Get-Prop $e 'p') -eq $pidValue) { $decoded = $Utf8.GetString([Convert]::FromBase64String((Get-Prop $e 'b'))) | ConvertFrom-Json }
  }
  Write-Check '回答を渡す（サーバー→講師画面）' ((Get-Prop $decoded 'qid') -eq 'Q1' -and (Get-Prop $decoded 'x') -eq '記入の確認 <b>&') ''
  Write-Check '接続人数を数える' ((Get-Prop $ev 'online') -ge 1) "$(Get-Prop $ev 'online')人"
  $r = Invoke-Http 'GET' '/api/events?since=0' $null $null 'example.com'
  Write-Check '別の名前で来た講師用の問い合わせを断る' ($r.Code -eq 403) "HTTP $($r.Code)"
  $r = Invoke-Http 'POST' "/api/answer?pid=$pidValue" ('x' * 5000) $J $null
  Write-Check '大きすぎる回答を断る' ($r.Code -eq 413) "HTTP $($r.Code)"
  $flood = 'flood' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
  $limited = 0
  for ($i = 0; $i -lt 25; $i++) { if ((Invoke-Http 'POST' "/api/answer?pid=$flood" '{}' $J $null).Code -eq 429) { $limited++ } }
  Write-Check '短時間の連続送信を制限する' ($limited -gt 0) "25回中 $limited 回を制限"
  $r = Invoke-Http 'OPTIONS' '/api/answer' $null $null $null
  Write-Check '他サイトからの事前確認（OPTIONS）に応じない' ($r.Code -eq 405) "HTTP $($r.Code)"
  $r = Invoke-Http 'GET' '/nothing' $null $null $null
  Write-Check '存在しない場所は404' ($r.Code -eq 404) "HTTP $($r.Code)"

  if ($origRaw -ne 'null') { [void](Invoke-Http 'POST' '/api/state' $origRaw $J $null) }
} catch {
  Write-Check 'サーバーに接続する' $false $_.Exception.Message
}

$ok = 0
foreach ($x in $script:Results) { if ($x) { $ok++ } }
Write-Host ''
if ($ok -eq $script:Results.Count) {
  Write-Host "$ok/$($script:Results.Count) 項目が合格" -ForegroundColor Green
} else {
  Write-Host "$ok/$($script:Results.Count) 項目が合格（不合格あり）" -ForegroundColor Red
  exit 1
}
