param(
  [string]$ProjectDir = "C:\POSApp",

  [string]$NodeVer = "v18.18.0",
  [string]$GitVer  = "2.45.2",

  [switch]$SkipGit,
  [switch]$SkipNode,
  [switch]$SkipComposer,
  [switch]$SkipNodeModules,
  [switch]$Force,

  [string]$StatusFile = "$env:TEMP\pos_installer_status.jsonl"
)

# ================= core config =================
$ProjectZipUrl = "https://github.com/Jir0-o/pos_installer/releases/download/1.1/import-sql.zip"
$XamppZipUrl   = "https://github.com/Jir0-o/file_upload/releases/download/zip1.2/xampp-portable-windows-x64-8.2.0-0-VS16.zip"
$CancelFlag    = [IO.Path]::ChangeExtension($StatusFile, ".cancel")
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ================ helpers ======================
function Is-Admin {
  $id=[Security.Principal.WindowsIdentity]::GetCurrent()
  $pr=New-Object Security.Principal.WindowsPrincipal($id)
  return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# single sink for HTA
function Send-Status {
  param([string]$Stage,[int]$Pct,[string]$Text,[string]$Level="info",[bool]$Done=$false)
  try{
    $obj=[ordered]@{stage=$Stage;pct=$Pct;text=$Text;level=$Level;done=$Done}
    ($obj | ConvertTo-Json -Compress) + "`r`n" | Out-File -FilePath $StatusFile -Encoding utf8 -Append
  }catch{}
}
function Check-Cancel {
  if (Test-Path $CancelFlag) {
    Send-Status "final" 100 "Cancelled by user" "warn" $true
    exit 2
  }
}
function Guard {
  param([string]$Stage,[scriptblock]$Body)
  try { & $Body } catch {
    Send-Status $Stage 100 ("Error: " + $_.Exception.Message) "err" $false
    throw
  }
}

function Log([string]$m){ $t=(Get-Date).ToString("HH:mm:ss"); Write-Host "[$t] $m" }

function Refresh-Path { $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User') }
function Add-ToPathIfMissing([string]$p){
  $m = [Environment]::GetEnvironmentVariable('Path','Machine')
  if (-not ($m -split ';' | Where-Object { $_.Trim().ToLower() -eq $p.Trim().ToLower() })) {
    [Environment]::SetEnvironmentVariable('Path', ($m.TrimEnd(';') + ';' + $p), 'Machine')
    Log "PATH added: $p"
  }
  Refresh-Path
}

function Show-Progress($Activity,$Percent){ Send-Status ($script:CurrentStage) ([int]$Percent) $Activity "info" $false; Check-Cancel }

function Run-Stream([string]$file,[string[]]$cliArgs,[string]$wd=$null,[string]$progressActivity=$null){
  $percentRx = [regex]'\b(\d{1,3})%\b'
  Log ("Run: {0} {1}" -f $file, ($cliArgs -join ' '))
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $file
  $psi.Arguments = ($cliArgs -join ' ')
  if ($wd) { $psi.WorkingDirectory = $wd }
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError  = $true
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo = $psi
  [void]$p.Start()
  while (-not $p.HasExited -or -not $p.StandardOutput.EndOfStream -or -not $p.StandardError.EndOfStream){
    if (-not $p.StandardOutput.EndOfStream){
      $line=$p.StandardOutput.ReadLine(); if($line){
        if ($progressActivity -and $percentRx.IsMatch($line)) {
          $n=[int]$percentRx.Match($line).Groups[1].Value
          Show-Progress $progressActivity $n
        }
      }
    }
    if (-not $p.StandardError.EndOfStream){
      $eline=$p.StandardError.ReadLine(); if($eline){
        if ($progressActivity -and $percentRx.IsMatch($eline)) {
          $n=[int]$percentRx.Match($eline).Groups[1].Value
          Show-Progress $progressActivity $n
        }
      }
    }
    Start-Sleep -Milliseconds 80
    Check-Cancel
  }
  if ($p.ExitCode -ne 0) { throw "Exit $($p.ExitCode): $file" }
}

function Run-MSI([string]$msiPath,[string[]]$extraArgs){
  $log = Join-Path $env:TEMP ("msi_" + [IO.Path]::GetFileNameWithoutExtension($msiPath) + ".log")
  if (Test-Path $log) { Remove-Item $log -Force -ErrorAction SilentlyContinue }
  $args = @("/i","`"$msiPath`"","/qn","/norestart","/l*v","`"$log`"") + $extraArgs
  Log ("Run: msiexec.exe {0}" -f ($args -join ' '))
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = "msiexec.exe"; $psi.Arguments = ($args -join ' ')
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $p = [System.Diagnostics.Process]::Start($psi)
  $lastSize=0L
  while (-not $p.HasExited) {
    Start-Sleep -Milliseconds 500
    if (Test-Path $log) {
      try {
        $fi = Get-Item $log
        if ($fi.Length -ne $lastSize) {
          $lastSize = $fi.Length
          $pct = [int][math]::Min(99, [math]::Max(1, [math]::Floor($fi.Length/50000)))
          Show-Progress "Installing $(Split-Path $msiPath -Leaf)" $pct
        }
      } catch {}
    }
    Check-Cancel
  }
  if ($p.ExitCode -ne 0) { throw "MSI failed ($($p.ExitCode))" }
}

function Download-File([string]$url,[string]$dest){
  if (Test-Path $dest) { Remove-Item $dest -Force -ErrorAction SilentlyContinue }
  $req=[System.Net.HttpWebRequest]::Create($url); $req.UserAgent="pos-installer"
  $resp=$req.GetResponse()
  try{
    $total=$resp.ContentLength; $inS=$resp.GetResponseStream()
    $outS=[System.IO.File]::Create($dest)
    $buf = New-Object byte[](1MB); $readTotal=0L; $last=-1
    while(($read=$inS.Read($buf,0,$buf.Length)) -gt 0){
      $outS.Write($buf,0,$read); $readTotal+=$read
      if($total -gt 0){
        $pct=[int][math]::Floor(($readTotal*100.0)/$total)
        if($pct -ne $last){ Show-Progress ("Downloading "+(Split-Path $dest -Leaf)) $pct; $last=$pct }
      }
      Check-Cancel
    }
  } finally { if($outS){$outS.Dispose()}; if($inS){$inS.Dispose()}; if($resp){$resp.Close()} }
}

function Get-PhpExe {
  param([string]$XamppZipUrlParam,[string]$PreferredRoot = "C:\xampp")
  try { $c = Get-Command php -ErrorAction SilentlyContinue; if ($c -and $c.Path) { return $c.Path } } catch {}
  $cands = @(
    (Join-Path $PreferredRoot "php\php.exe"),
    "C:\Program Files\PHP\php.exe","C:\Program Files (x86)\PHP\php.exe"
  ) | Where-Object { Test-Path $_ }
  if ($cands.Count -gt 0) { return $cands[0] }
  foreach ($root in @($PreferredRoot,"C:\xampp","C:\")) {
    if (Test-Path $root) {
      $hit = Get-ChildItem -LiteralPath $root -Filter php.exe -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($hit) { return $hit.FullName }
    }
  }
  # bootstrap portable xampp
  $temp = Join-Path $env:TEMP "pos_oneclick_setup"
  New-Item -ItemType Directory -Force -Path $temp | Out-Null
  if (-not (Test-Path $PreferredRoot)) { New-Item -ItemType Directory -Force -Path $PreferredRoot | Out-Null }
  $xz = Join-Path $temp "xampp-portable.zip"
  $script:CurrentStage="xampp"; Send-Status "xampp" 0 "Fetching XAMPP…" "info" $false
  Download-File $XamppZipUrlParam $xz
  try{
    Send-Status "xampp" 10 "Extracting XAMPP…" "info" $false
    Expand-Archive -Path $xz -DestinationPath $PreferredRoot -Force
  } catch {
    $seven=Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($seven) {
      Run-Stream $seven.Path @("x","-y","-o$PreferredRoot","$xz") $null "Extracting XAMPP"
    } else { throw }
  }
  Send-Status "xampp" 100 "XAMPP ready" "ok" $false
  $try = @( (Join-Path $PreferredRoot "php\php.exe") ) + (Get-ChildItem -LiteralPath $PreferredRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName "php\php.exe" })
  foreach ($p in $try) { if (Test-Path $p) { return $p } }
  $hit2 = Get-ChildItem -LiteralPath $PreferredRoot -Filter php.exe -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($hit2) { return $hit2.FullName }
  throw "PHP still not found after bootstrapping"
}

# ================ elevation ================
if (-not (Is-Admin)) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName  = "powershell.exe"
  $psi.Verb      = "runas"
  $escaped = $MyInvocation.MyCommand.Definition.Replace('"','`"')
  $argList = @()
  foreach ($kv in $PSBoundParameters.GetEnumerator()) {
    $k = $kv.Key; $v = $kv.Value
    if ($v -is [switch]) { if ($v.IsPresent) { $argList += "-$k" } }
    else { $safe = ($v.ToString()).Replace('"','`"'); $argList += "-$k"; $argList += "`"$safe`"" }
  }
  $psi.Arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$escaped`" " + ($argList -join ' ')
  [void][System.Diagnostics.Process]::Start($psi)
  exit 0
}

# ================ run ======================
$Host.UI.RawUI.WindowTitle = "Universal POS Installer"
New-Item -ItemType Directory -Force -Path (Split-Path $StatusFile -Parent) | Out-Null
Remove-Item $StatusFile -Force -ErrorAction SilentlyContinue
Remove-Item $CancelFlag -Force -ErrorAction SilentlyContinue

$script:CurrentStage="bootstrap"; Send-Status "bootstrap" 5 "Initializing…" "info" $false
$temp = Join-Path $env:TEMP "pos_oneclick_setup"
New-Item -ItemType Directory -Force -Path $temp | Out-Null

# Git
if (-not $SkipGit) {
  $script:CurrentStage="git"; Send-Status "git" 0 "Checking Git…" "info" $false
  $ok=$false; try{ git --version | Out-Null; $ok=$true }catch{}
  if ($ok){ Send-Status "git" 100 "Git already present" "ok" $false }
  else {
    $gitUrl="https://github.com/git-for-windows/git/releases/download/v$GitVer.windows.1/Git-$GitVer-64-bit.exe"
    $gitExe = Join-Path $temp "git-$GitVer.exe"
    Download-File $gitUrl $gitExe
    Send-Status "git" 30 "Installing Git…" "info" $false
    Guard "git" { Run-Stream $gitExe @("/VERYSILENT","/NORESTART") $null "Installing Git" }
    Refresh-Path; git --version | Out-Null
    Send-Status "git" 100 "Git installed" "ok" $false
  }
}else{ Send-Status "git" 100 "Skipped" "warn" $false }

Check-Cancel

# Node
if (-not $SkipNode) {
  $script:CurrentStage="node"; Send-Status "node" 0 "Checking Node/npm…" "info" $false
  $ok=$false; try{ node --version | Out-Null; npm --version | Out-Null; $ok=$true }catch{}
  if ($ok){ Send-Status "node" 100 "Node/npm already present" "ok" $false }
  else {
    $msi = Join-Path $temp "node-$NodeVer-x64.msi"
    $url = "https://nodejs.org/dist/$NodeVer/node-$NodeVer-x64.msi"
    Download-File $url $msi
    Send-Status "node" 30 "Installing Node…" "info" $false
    Guard "node" { Run-MSI $msi @() }
    Remove-Item $msi -Force
    Refresh-Path; node --version | Out-Null; npm --version | Out-Null
    Send-Status "node" 100 "Node/npm installed" "ok" $false
  }
}else{ Send-Status "node" 100 "Skipped" "warn" $false }

Check-Cancel

# Ensure Portable XAMPP presence
$script:CurrentStage="xampp"
$xRoot="C:\xampp"
if (-not (Test-Path $xRoot)) {
  New-Item -ItemType Directory -Force -Path $xRoot | Out-Null
  $xz=Join-Path $temp "xampp-portable.zip"
  Send-Status "xampp" 0 "Fetching XAMPP…" "info" $false
  Download-File $XamppZipUrl $xz
  Send-Status "xampp" 20 "Extracting XAMPP…" "info" $false
  try{
    Expand-Archive -Path $xz -DestinationPath $xRoot -Force
  } catch {
    $seven=Get-Command 7z.exe -ErrorAction SilentlyContinue
    if($seven){ Run-Stream $seven.Path @("x","-y","-o$xRoot","$xz") $null "Extracting XAMPP" } else { throw }
  }
  Send-Status "xampp" 100 "XAMPP ready" "ok" $false
} else { Send-Status "xampp" 100 "XAMPP already present" "ok" $false }
Add-ToPathIfMissing (Join-Path $xRoot "php")
Add-ToPathIfMissing (Join-Path $xRoot "mysql\bin")

Check-Cancel

# Project fetch & deploy
$script:CurrentStage="project"
$zip = Join-Path $temp "project.zip"
Send-Status "project" 0 "Fetching project…" "info" $false
Download-File $ProjectZipUrl $zip
$extract = Join-Path $temp "extract"
if (Test-Path $extract) { Remove-Item $extract -Recurse -Force }
Send-Status "project" 20 "Extracting…" "info" $false
try{
  Expand-Archive -Path $zip -DestinationPath $extract -Force
} catch {
  $seven=Get-Command 7z.exe -ErrorAction SilentlyContinue
  if($seven){ Run-Stream $seven.Path @("x","-y","-o$extract","$zip") $null "Extracting project" } else { throw }
}
$entries = Get-ChildItem -LiteralPath $extract
$src = if ($entries.Count -eq 1 -and $entries[0].PSIsContainer) { $entries[0].FullName } else { $extract }

if (Test-Path $ProjectDir) {
  if ($Force) {
    $bk = "$ProjectDir.bak.$((Get-Date).ToString('yyyyMMddHHmmss'))"
    Send-Status "project" 60 "Backup to $bk" "info" $false
    Copy-Item $ProjectDir $bk -Recurse
    Remove-Item $ProjectDir -Recurse -Force
  } else {
    Send-Status "project" 100 "Target exists. Aborted (no Force)." "err" $false
    throw "Target exists"
  }
}
New-Item -ItemType Directory -Force -Path $ProjectDir | Out-Null
Send-Status "project" 85 "Copying files…" "info" $false
Copy-Item (Join-Path $src "*") $ProjectDir -Recurse -Force
Send-Status "project" 100 "Project deployed" "ok" $false

Check-Cancel

# Composer
$script:CurrentStage="composer"
$phpExe = Get-PhpExe -XamppZipUrlParam $XamppZipUrl -PreferredRoot $xRoot
Send-Status "composer" 5 "Using PHP: $phpExe" "info" $false

if (-not $SkipComposer) {
  $composerPhar = Join-Path $ProjectDir "composer.phar"
  if (-not (Test-Path $composerPhar)) {
    Send-Status "composer" 10 "Downloading composer.phar" "info" $false
    Push-Location $ProjectDir
    & $phpExe -r "copy('https://getcomposer.org/installer','composer-setup.php');" 2>$null
    & $phpExe composer-setup.php --install-dir=$ProjectDir --filename=composer.phar
    Remove-Item composer-setup.php -Force -ErrorAction SilentlyContinue
    Pop-Location
  }
  if (Test-Path (Join-Path $ProjectDir "composer.json")) {
    Send-Status "composer" 20 "composer install…" "info" $false
    Run-Stream $phpExe @("`"$($ProjectDir)\composer.phar`"","install","--no-interaction","--prefer-dist","--working-dir","`"$ProjectDir`"") $null "Composer Install"
    Send-Status "composer" 100 "Composer done" "ok" $false
  } else {
    Send-Status "composer" 100 "composer.json not found, skipping" "warn" $false
  }
} else { Send-Status "composer" 100 "Skipped" "warn" $false }

Check-Cancel

# Node modules
$script:CurrentStage="npm"
if (-not $SkipNodeModules) {
  if (Test-Path (Join-Path $ProjectDir "package.json")) {
    if (Test-Path (Join-Path $ProjectDir "package-lock.json")) {
      Send-Status "npm" 5 "Running npm ci…" "info" $false
      Run-Stream "cmd.exe" @("/c","npm","ci") $ProjectDir "Installing Node Modules"
    } else {
      Send-Status "npm" 5 "Running npm install…" "info" $false
      Run-Stream "cmd.exe" @("/c","npm","install") $ProjectDir "Installing Node Modules"
    }
    Send-Status "npm" 100 "npm done" "ok" $false
  } else {
    Send-Status "npm" 100 "package.json not found, skipping" "warn" $false
  }
} else { Send-Status "npm" 100 "Skipped" "warn" $false }

# Finalize
$script:CurrentStage="final"
Send-Status "final" 100 "DONE. Project at $ProjectDir" "ok" $true
exit 0
