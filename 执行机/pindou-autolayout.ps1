<#
东东智能拼豆：按当日各款数量自动排板，排好的拼板放进各机台软件的拼板库。

只做到「生成拼板」为止：不打印、不下豆、不碰待拼池（production_pool.json）、不改图纸。
人工在各机台界面「拼板任务」里选板、点「执行拼板」。

用法（Windows PowerShell 5，文件需存成带 BOM 的 UTF-8）：
  powershell -NoProfile -ExecutionPolicy Bypass -File pindou-autolayout.ps1 -Config config.json -Orders orders.json [-DryRun] [-Force]
  -DryRun  照常排板、出清单，但不放进机台拼板库（看效果用）
  -Force   同一天已经排过（有 done.json）也再排一次

排法：
  1. 每个款单独排：一块板放不下的就出「满板」，剩下的零头进第 2 步
     （零头已占到满板 solo_min_fill 以上的，直接单独成板）。
  2. 各款零头合在一起排（相近配色优先同板），直到全部排完。
  3. 所有板按豆数轮流分给豆数最少的机台。

退出码：0 全部排完｜2 配置或输入不对｜3 排完了但有款找不到图纸 / 一个名字对应多张图｜4 排板失败（已排好的未放入机台）
#>
param(
  [Parameter(Mandatory = $true)][string]$Config,
  [Parameter(Mandatory = $true)][string]$Orders,
  [switch]$DryRun,
  [switch]$Force
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$Utf8NoBom = New-Object Text.UTF8Encoding($false)
$Utf8Bom = New-Object Text.UTF8Encoding($true)
$script:LogFile = $null

function Say([string]$m) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m
  [Console]::WriteLine($line)
  if ($script:LogFile) { [IO.File]::AppendAllText($script:LogFile, $line + "`r`n", $Utf8NoBom) }
}
function Fail([int]$code, [string]$m) { Say "错误：$m"; exit $code }
function Read-Json([string]$p) { Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json }
function Get-Prop($o, [string]$name, $default) {
  if ($null -ne $o -and ($o.PSObject.Properties.Name -contains $name) -and $null -ne $o.$name) { return $o.$name }
  return $default
}
function Safe-Label([string]$s) { ($s -replace '[\\/:*?"<>|\s]+', '_').Trim('_') }

# ---------- 配置 ----------
if (-not (Test-Path -LiteralPath $Config)) { Fail 2 "找不到配置文件：$Config" }
if (-not (Test-Path -LiteralPath $Orders)) { Fail 2 "找不到订单清单：$Orders" }
try { $cfg = Read-Json $Config } catch { Fail 2 "配置文件不是有效 JSON：$_" }
try { $ord = Read-Json $Orders } catch { Fail 2 "订单清单不是有效 JSON：$_" }

$machines = @(Get-Prop $cfg 'machines' @())
if ($machines.Count -lt 1) { Fail 2 'config.json 里 machines 为空' }
$seenDir = @{}
$mi = 0
foreach ($m in $machines) {
  $mi++; $m | Add-Member -Force NoteProperty idx $mi
  if (-not $m.name -or -not $m.dir) { Fail 2 'machines 每一项都要有 name 和 dir' }
  if (-not (Test-Path -LiteralPath (Join-Path $m.dir 'packer_program3_ui.exe'))) { Fail 2 "机台「$($m.name)」目录里没有 packer_program3_ui.exe：$($m.dir)" }
  $key = (Resolve-Path -LiteralPath $m.dir).Path.ToLower()
  if ($seenDir.ContainsKey($key)) { Fail 2 "两个机台指向同一个软件目录：$($m.dir)" }
  $seenDir[$key] = 1
  $dc = $null
  try { $dc = Read-Json (Join-Path $m.dir 'user_data\config.json') } catch {}
  $m | Add-Member -Force NoteProperty device_id ([string](Get-Prop $dc 'device_id' ''))
  $m | Add-Member -Force NoteProperty points 0
  $m | Add-Member -Force NoteProperty boards 0
}
$ids = @($machines | ForEach-Object { $_.device_id } | Where-Object { $_ })
if (($ids | Select-Object -Unique).Count -lt $ids.Count) { Say "提醒：有机台设备编号相同（$($ids -join '、')），脚本按目录区分不受影响，但界面上不好认，建议在各软件「设置」里改成不同编号" }

$pk = Get-Prop $cfg 'packer' $null
$PackOpt = @{
  board_size      = [int](Get-Prop $pk 'board_size' 104)
  gap             = [int](Get-Prop $pk 'gap' 3)
  mirror_x        = [int](Get-Prop $pk 'mirror_x' 1)
  allow_rotate    = [int](Get-Prop $pk 'allow_rotate' 1)
  color_adjacent  = [int](Get-Prop $pk 'color_adjacent' 1)
  pack_strategy   = [string](Get-Prop $pk 'pack_strategy' 'bestfit')
  color_sort_mode = [string](Get-Prop $pk 'color_sort_mode' 'first_most_then_code')
  route_opt       = [string](Get-Prop $pk 'route_opt' 'nearest_2opt')
}
$maxTiles = [int](Get-Prop $cfg 'max_tiles_per_run' 400)
$soloMinFill = [double](Get-Prop $cfg 'solo_min_fill' 0.8)
$timeoutSec = [int](Get-Prop $cfg 'packer_timeout_sec' 900)
$appDir = $machines[0].dir
$packer = Join-Path $appDir 'packer_program3_ui.exe'
$colorTxt = Join-Path $appDir 'data\221色颜色代码.txt'

# ---------- 订单 ----------
$date = [string](Get-Prop $ord 'date' (Get-Date -Format 'yyyy-MM-dd'))
if ($date -notmatch '^\d{4}-\d{2}-\d{2}$') { Fail 2 "订单清单 date 要写成 YYYY-MM-DD：$date" }
$mmdd = $date.Substring(5, 2) + $date.Substring(8, 2)
$want = [ordered]@{}
foreach ($it in @(Get-Prop $ord 'items' @())) {
  $sku = ([string](Get-Prop $it 'sku' '')).Trim()
  $q = 0
  if (-not $sku -or -not [int]::TryParse([string](Get-Prop $it 'qty' ''), [ref]$q) -or $q -lt 1) { Fail 2 "订单清单有一行不对（sku 不能空、qty 要是正整数）：$($it | ConvertTo-Json -Compress)" }
  if ($want.Contains($sku)) { $want[$sku] += $q } else { $want[$sku] = $q }
}
if ($want.Count -eq 0) { Fail 2 '订单清单 items 为空' }

# ---------- 工作目录与防重复 ----------
$workRoot = [string](Get-Prop $cfg 'work_dir' (Join-Path $PSScriptRoot 'work'))
$dayDir = Join-Path $workRoot $date
$doneFile = Join-Path $dayDir 'done.json'
if ((Test-Path -LiteralPath $doneFile) -and -not $DryRun -and -not $Force) { Fail 2 "$date 已经排过并放进机台（$doneFile）。确实要再排一次加 -Force" }
$work = Join-Path $dayDir ((Get-Date -Format 'HHmmss') + $(if ($DryRun) { '_试排' } else { '' }))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$script:LogFile = Join-Path $work '运行日志.txt'
Say "开始：日期 $date｜$($want.Count) 个款、共 $(($want.Values | Measure-Object -Sum).Sum) 份｜机台 $($machines.Count) 台｜$(if ($DryRun) {'试排，不放入机台'} else {'排完放入机台'})"

# ---------- 图库索引（扫所有机台的 user_data\pd，按 PD-xxx.json 读，不认文件夹名）----------
$byCode = @{}
foreach ($m in $machines) {
  $pdRoot = Join-Path $m.dir 'user_data\pd'
  if (-not (Test-Path -LiteralPath $pdRoot)) { continue }
  foreach ($d in Get-ChildItem -LiteralPath $pdRoot -Directory) {
    $code0 = ($d.Name -split '__')[0]
    $jp = Join-Path $d.FullName "$code0.json"
    if (-not (Test-Path -LiteralPath $jp)) { continue }
    try { $meta = Read-Json $jp } catch { Say "跳过读不了的图纸：$jp"; continue }
    $code = [string](Get-Prop $meta 'pd_code' $code0)
    if ($byCode.ContainsKey($code)) { continue }
    $csv = Join-Path $d.FullName ([string](Get-Prop $meta 'grid_file' "$code.csv"))
    if (-not (Test-Path -LiteralPath $csv)) { Say "跳过缺 csv 的图纸：$($d.FullName)"; continue }
    $byCode[$code] = [pscustomobject]@{
      code = $code; name = ([string](Get-Prop $meta 'display_name' '')).Trim(); meta = $meta; csv = $csv
      png = Join-Path $d.FullName ([string](Get-Prop $meta 'preview_file' "$code.png"))
    }
  }
}
$byName = @{}
foreach ($e in $byCode.Values) { if ($e.name) { if (-not $byName.ContainsKey($e.name)) { $byName[$e.name] = @() }; $byName[$e.name] += $e } }
Say "图库：$($byCode.Count) 张图纸"

# ---------- 款号 → 图纸 ----------
$demand = New-Object System.Collections.ArrayList   # 每项：code, qty, sku
$skuOf = @{}
$problems = New-Object System.Collections.ArrayList
foreach ($sku in $want.Keys) {
  $hit = $null
  if ($byCode.ContainsKey($sku)) { $hit = $byCode[$sku] }
  elseif ($byName.ContainsKey($sku)) {
    $cands = @($byName[$sku])
    if ($cands.Count -eq 1) { $hit = $cands[0] }
    else { [void]$problems.Add("款「$sku」对应多张图纸：$(($cands | ForEach-Object { $_.code }) -join '、')，没排（请在软件「编辑信息」里把多余的改名或删掉）") }
  } else { [void]$problems.Add("款「$sku」在图库里找不到（显示名或图纸编号都对不上），$($want[$sku]) 份没排（请先在软件里导入，并把显示名改成款号）") }
  if ($hit) {
    $old = $demand | Where-Object { $_.code -eq $hit.code }
    if ($old) { $old.qty += $want[$sku]; $skuOf[$hit.code] = $skuOf[$hit.code] + '/' + $sku }
    else { [void]$demand.Add([pscustomobject]@{ code = $hit.code; qty = $want[$sku]; sku = $sku }); $skuOf[$hit.code] = $sku }
  }
}
foreach ($pm in $problems) { Say "提醒：$pm" }

# ---------- 调一次排板程序 ----------
$script:runNo = 0
$script:usedCodes = @{}
function Invoke-Pack($tiles) {
  $script:runNo++
  $base = Join-Path $work ('run_{0:d3}' -f $script:runNo)
  $pool = Join-Path $base 'pool'
  New-Item -ItemType Directory -Force -Path $pool | Out-Null
  $list = New-Object System.Collections.Generic.List[string]
  foreach ($t in $tiles) {
    $e = $byCode[$t.code]
    for ($i = 1; $i -le $t.count; $i++) {
      $n = '{0}_{1:d3}' -f $t.code, $i
      $dstCsv = Join-Path $pool "$n.csv"; $dstPng = Join-Path $pool "$n.png"
      Copy-Item -LiteralPath $e.csv -Destination $dstCsv
      if (Test-Path -LiteralPath $e.png) { Copy-Item -LiteralPath $e.png -Destination $dstPng }
      $o = $e.meta | Select-Object *
      $o | Add-Member -Force NoteProperty pd_code $t.code
      $o | Add-Member -Force NoteProperty src_grid_csv $dstCsv
      $o | Add-Member -Force NoteProperty src_pixel_png $dstPng
      $o | Add-Member -Force NoteProperty tile_instance_no $i
      $jp = Join-Path $pool "$n.json"
      [IO.File]::WriteAllText($jp, ($o | ConvertTo-Json -Depth 8), $Utf8NoBom)
      $list.Add($jp)
    }
  }
  $sel = Join-Path $pool '_selected_tiles_for_pack.txt'
  [IO.File]::WriteAllText($sel, ($list -join "`n"), $Utf8NoBom)
  $a = @('--pool_dir', $pool, '--selected_tiles_file', $sel, '--out_pack_root', (Join-Path $base 'pack_out'), '--pk_root', (Join-Path $base 'pk'),
    '--board_size', $PackOpt.board_size, '--gap', $PackOpt.gap, '--mirror_x', $PackOpt.mirror_x, '--allow_rotate', $PackOpt.allow_rotate,
    '--color_adjacent', $PackOpt.color_adjacent, '--pack_strategy', $PackOpt.pack_strategy, '--pack_area_mode', 'full104',
    '--color_sort_mode', $PackOpt.color_sort_mode, '--route_opt', $PackOpt.route_opt, '--color_221_txt', $colorTxt)
  $argStr = ($a | ForEach-Object { $s = [string]$_; if ($s -match '\s') { '"' + $s + '"' } else { $s } }) -join ' '
  $out = Join-Path $base 'packer_out.txt'; $err = Join-Path $base 'packer_err.txt'
  $env:PYTHONIOENCODING = 'utf-8'; $env:PYTHONUTF8 = '1'
  $t0 = Get-Date
  $proc = Start-Process -FilePath $packer -ArgumentList $argStr -WorkingDirectory $appDir -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
  $null = $proc.Handle
  if (-not $proc.WaitForExit($timeoutSec * 1000)) { try { $proc.Kill() } catch {}; throw "排板程序超过 $timeoutSec 秒没结束，已终止（$base）" }
  $rl = Get-Content -LiteralPath $out -Encoding UTF8 | Where-Object { $_ -like 'RESULT_JSON=*' } | Select-Object -Last 1
  if (-not $rl) { throw "排板程序没有输出结果（退出码 $($proc.ExitCode)），看 $base 里的 packer_out.txt / packer_err.txt" }
  $r = $rl.Substring(12) | ConvertFrom-Json
  if (-not $r.ok -or [int]$r.placed_count -lt 1) { throw "排板程序一张都没放进去（$base）。可能图纸比整板还大" }
  if ($script:usedCodes.ContainsKey($r.pk_code)) { throw "排板程序给出了重复的拼板码 $($r.pk_code)" }
  $script:usedCodes[$r.pk_code] = 1
  $pj = Read-Json $r.json
  $placed = @{}
  foreach ($pl in @(Get-Prop $pj 'placements' @())) { $c = [string]$pl.pd_code; $placed[$c] = 1 + [int]$placed[$c] }
  if ($placed.Count -eq 0) { foreach ($s in @(Get-Prop $pj 'source_pd_list' @())) { $placed[[string]$s.pd_code] = [int]$s.quantity } }
  $secs = [int]((Get-Date) - $t0).TotalSeconds
  Start-Sleep -Milliseconds 1100   # 拼板码按秒取，两次之间至少隔一秒
  return [pscustomobject]@{ pk_dir = [string]$r.pk_dir; pk_code = [string]$r.pk_code; json = [string]$r.json; placed = $placed
    placed_count = [int]$r.placed_count; skipped_count = [int]$r.skipped_count; points = [int]$r.point_count; colors = [int]$r.color_count; secs = $secs }
}
function Contents-Text($placed) { ($placed.Keys | Sort-Object | ForEach-Object { '{0}×{1}' -f $skuOf[$_], $placed[$_] }) -join '、' }

$boards = New-Object System.Collections.ArrayList
function Add-Board($r, [string]$label, [string]$kind) {
  $ct = Contents-Text $r.placed
  [void]$boards.Add([pscustomobject]@{ pk_dir = $r.pk_dir; pk_code = $r.pk_code; label = $label; kind = $kind; points = $r.points
      colors = $r.colors; placed = $r.placed; contents = $ct; machine = $null })
  Say "  出板 $label（$($r.pk_code)）：$ct｜$($r.points) 豆、$($r.colors) 色｜$($r.secs) 秒"
}

try {
  # ---------- 第 1 步：每个款单独排 ----------
  $remainders = New-Object System.Collections.ArrayList
  foreach ($d in $demand) {
    $label0 = Safe-Label $d.sku
    $rem = $d.qty; $cap = 0; $k = 0
    Say "款 $($d.sku)（$($d.code)）共 $rem 份"
    while ($rem -gt 0) {
      $n = if ($cap -gt 0) { [Math]::Min($rem, $cap) } else { [Math]::Min($rem, $maxTiles) }
      $r = Invoke-Pack @([pscustomobject]@{ code = $d.code; count = $n })
      $got = [int]$r.placed[$d.code]
      $full = ($r.skipped_count -gt 0) -or ($cap -gt 0 -and $got -ge $cap) -or ($n -lt $rem)
      if ($full) {
        if ($got -gt $cap) { $cap = $got }
        $k++; Add-Board $r ('{0}_{1}_满板{2}' -f $mmdd, $label0, $k) '单款满板'; $rem -= $got
      } elseif ($cap -gt 0 -and $got -ge [Math]::Ceiling($cap * $soloMinFill)) {
        $k++; Add-Board $r ('{0}_{1}_单款{2}' -f $mmdd, $label0, $k) '单款未满'; $rem -= $got
      } else {
        Say "  零头 $rem 份留到合板"
        [void]$remainders.Add([pscustomobject]@{ code = $d.code; count = $rem }); $rem = 0
      }
    }
  }

  # ---------- 第 2 步：各款零头合板 ----------
  $k = 0
  while (@($remainders | Where-Object { $_.count -gt 0 }).Count -gt 0) {
    $left = $maxTiles; $tiles = @()
    foreach ($x in ($remainders | Where-Object { $_.count -gt 0 } | Sort-Object count -Descending)) {
      if ($left -le 0) { break }
      $c = [Math]::Min($x.count, $left); $tiles += [pscustomobject]@{ code = $x.code; count = $c }; $left -= $c
    }
    Say "合板：$((($tiles | ForEach-Object { '{0}×{1}' -f $skuOf[$_.code], $_.count }) -join '、'))"
    $r = Invoke-Pack $tiles
    foreach ($x in $remainders) { $x.count -= [int]$r.placed[$x.code] }
    $k++; Add-Board $r ('{0}_拼合{1}' -f $mmdd, $k) '多款拼合'
  }

  # ---------- 自检：每款排进去的份数 = 订单份数 ----------
  foreach ($d in $demand) {
    $sum = 0; foreach ($b in $boards) { $sum += [int]$b.placed[$d.code] }
    if ($sum -ne $d.qty) { throw "自检不通过：款 $($d.sku) 订单 $($d.qty) 份，排进拼板 $sum 份" }
  }

  # ---------- 分给机台：每块板给当前豆数最少的机台 ----------
  foreach ($b in $boards) {
    $m = $machines | Sort-Object points, boards, idx | Select-Object -First 1
    $b.machine = $m; $m.points += $b.points; $m.boards += 1
  }
} catch {
  Say "错误：$_"
  Say "已排好的板都没放进机台；排板中间文件在 $work"
  exit 4
}

# ---------- 放进各机台拼板库 ----------
if (-not $DryRun) {
  foreach ($b in $boards) {
    $pkRoot = Join-Path $b.machine.dir 'user_data\pk'
    New-Item -ItemType Directory -Force -Path $pkRoot | Out-Null
    if (@(Get-ChildItem -LiteralPath $pkRoot -Directory -Filter "$($b.pk_code)*").Count -gt 0) { Say "错误：$($b.machine.name) 拼板库里已有 $($b.pk_code)，停止放入"; exit 4 }
    $dst = Join-Path $pkRoot ('{0}__{1}' -f $b.pk_code, $b.label)
    Copy-Item -LiteralPath $b.pk_dir -Destination $dst -Recurse
    $jp = Join-Path $dst "$($b.pk_code).json"
    $txt = [IO.File]::ReadAllText($jp, [Text.Encoding]::UTF8)
    $txt = ([regex]'"display_name":\s*"[^"]*"').Replace($txt, ('"display_name": "' + $b.label + '"'), 1)
    [IO.File]::WriteAllText($jp, $txt, $Utf8NoBom)
  }
}

# ---------- 当日清单 ----------
$rows = foreach ($b in $boards) {
  [pscustomobject]@{ 机台 = $b.machine.name; 设备编号 = $b.machine.device_id; 拼板名 = $b.label; 拼板码 = $b.pk_code; 类型 = $b.kind
    豆数 = $b.points; 颜色数 = $b.colors; 内容 = $b.contents; 已放入 = $(if ($DryRun) { '否（试排）' } else { '是' }) }
}
$csvPath = Join-Path $work '当日排板清单.csv'
$csvText = ($rows | Sort-Object 机台, 拼板名 | ConvertTo-Csv -NoTypeInformation) -join "`r`n"
[IO.File]::WriteAllText($csvPath, $csvText, $Utf8Bom)
Say "共 $($boards.Count) 块板："
foreach ($m in $machines) { Say ("  {0}（{1}）：{2} 块、{3} 豆" -f $m.name, $m.device_id, $m.boards, $m.points) }
Say "当日清单：$csvPath"

if (-not $DryRun) {
  $done = [pscustomobject]@{ date = $date; finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); work = $work
    boards = @($boards | ForEach-Object { [pscustomobject]@{ machine = $_.machine.name; pk_code = $_.pk_code; label = $_.label; contents = $_.contents } }) }
  [IO.File]::WriteAllText($doneFile, ($done | ConvertTo-Json -Depth 5), $Utf8NoBom)
}
if ($problems.Count -gt 0) { Say "有 $($problems.Count) 个款没排，见上面「提醒」"; exit 3 }
exit 0
