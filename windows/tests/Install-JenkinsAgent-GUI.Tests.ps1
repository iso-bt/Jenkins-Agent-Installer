# Install-JenkinsAgent-GUI.ps1 icindeki saf fonksiyonlarin ve arka plan is calistiricisinin testleri.
# Pester gerektirmez:  powershell.exe -NoProfile -File windows\tests\Install-JenkinsAgent-GUI.Tests.ps1
# Form acilmaz (-LoadOnly). Hata varsa cikis kodu 1 olur.

$ErrorActionPreference = 'Stop'
$consoleScript = Join-Path $PSScriptRoot '..\Install-JenkinsAgent.ps1'
$guiScript = Join-Path $PSScriptRoot '..\Install-JenkinsAgent-GUI.ps1'

$script:Failed = 0

function Assert-True([string] $Name, [scriptblock] $Test) {
    try {
        if (& $Test) { Write-Host "PASS  $Name" } else { Write-Host "FAIL  $Name" -ForegroundColor Red; $script:Failed++ }
    } catch {
        Write-Host "FAIL  $Name : $($_.Exception.Message)" -ForegroundColor Red
        $script:Failed++
    }
}

$wrapperArgs = @{ AgentName = 'build-01'; JenkinsUrl = 'https://jenkins.example.com/'; JavaExe = "C:\jdk's\bin\java.exe"; InstallDir = 'C:\jenkins-agent'; WorkDir = 'C:\jenkins' }
$modes = @('Windows', 'Pinned', 'Insecure')

# Satir sonlari iki dosyada ayni olmali (.gitattributes: *.ps1 eol=crlf); wrapper sablonu dosyanin satir sonunu tasir.
# Konsol scriptinin wrapper'i, GUI fonksiyonlari yuklenmeden once ayri bir kapsamda uretilir.
$consoleWrappers = & {
    . $consoleScript
    $out = @{}
    foreach ($mode in $modes) { $out[$mode] = New-WrapperScript @wrapperArgs -TrustMode $mode }
    $out
}

. $guiScript -LoadOnly

# Wrapper konsol scriptiyle birebir ayni (iki script birbirinin kurulumunu gunceller)
foreach ($mode in $modes) {
    Assert-True "wrapper ayni ($mode)" { (New-WrapperScript @wrapperArgs -TrustMode $mode) -ceq $consoleWrappers[$mode] }
}

# Arka plan is calistiricisi
Assert-True 'motor fonksiyonlari tanimli' { @($EngineFunctions | Where-Object { -not (Get-Command $_ -CommandType Function -ErrorAction SilentlyContinue) }).Count -eq 0 }
Assert-True 'motor degiskenleri tanimli'  { @($EngineVariables | Where-Object { -not (Get-Variable $_ -ErrorAction SilentlyContinue) }).Count -eq 0 }

function Wait-GuiJob($Job) {
    $deadline = (Get-Date).AddSeconds(60)
    while (-not $Job.Handle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
    return (Complete-GuiJob $Job)
}

$job = Wait-GuiJob (New-GuiJob 'Get-TaskName' @{ Name = 'build-01' })
Assert-True 'runspace sonucu doner' { $job.Ok -and $job.Value -eq 'JenkinsAgent-build-01' }

$job = Wait-GuiJob (New-GuiJob 'New-WrapperScript' ($wrapperArgs + @{ TrustMode = 'Pinned' }))
Assert-True 'runspace wrapper ayni' { $job.Ok -and ($job.Value -ceq $consoleWrappers['Pinned']) }

$line = $null
while ($GuiSync.Queue.TryDequeue([ref] $line)) { }
$job = Wait-GuiJob (New-GuiJob 'Get-NormalizedJenkinsUrl' @{ Url = 'jenkins.example.com' })
$logged = @()
while ($GuiSync.Queue.TryDequeue([ref] $line)) { $logged += $line }
Assert-True 'runspace hatasi Ok=false' { (-not $job.Ok) -and $job.Error -match 'Gecersiz Jenkins URL' }
Assert-True 'runspace hatasi loga yazilir' { ($logged -join "`n") -match 'HATA.*Gecersiz Jenkins URL' }

# WebSocket yaniti
$cap = "HTTP/1.1 101 Switching Protocols`r`nUpgrade: websocket`r`nX-Remoting-Capability: abc`r`n`r`n"
Assert-True 'ws 101 ok'              { (Get-WebSocketCheckResult $cap).Level -eq 'Ok' }
Assert-True 'ws 101 basliksiz proxy' { (Get-WebSocketCheckResult "HTTP/1.1 101 Switching Protocols`r`n`r`n").Level -eq 'Proxy' }
Assert-True 'ws 403 fail'            { (Get-WebSocketCheckResult "HTTP/1.1 403 Forbidden`r`n`r`n").Level -eq 'Fail' }
Assert-True 'ws 401 fail'            { (Get-WebSocketCheckResult "HTTP/1.1 401 Unauthorized`r`n`r`n").Level -eq 'Fail' }
Assert-True 'ws 403 + yerel agent warn' { (Get-WebSocketCheckResult "HTTP/1.1 403 Forbidden`r`n`r`n" @(1234)).Level -eq 'Warn' }
Assert-True 'ws 403 yerel PID mesajda'  { (Get-WebSocketCheckResult "HTTP/1.1 403 Forbidden`r`n`r`n" @(1234)).Message -match '1234' }
Assert-True 'ws already connected warn' {
    (Get-WebSocketCheckResult "HTTP/1.1 403 Forbidden`r`nContent-Type: text/html`r`nContent-Length: 60`r`n`r`n<html>build-01 is already connected to this controller</html>").Level -eq 'Warn'
}
Assert-True 'ws 404 proxy'           { (Get-WebSocketCheckResult "HTTP/1.1 404 Not Found`r`n`r`n").Level -eq 'Proxy' }
Assert-True 'ws 400 proxy'           { (Get-WebSocketCheckResult "HTTP/1.1 400 Bad Request`r`n`r`n").Level -eq 'Proxy' }
Assert-True 'ws 502 proxy'           { (Get-WebSocketCheckResult "HTTP/1.1 502 Bad Gateway`r`n`r`n").Level -eq 'Proxy' }
Assert-True 'ws 200 html proxy'      { (Get-WebSocketCheckResult "HTTP/1.1 200 OK`r`nContent-Type: text/html`r`n`r`n").Level -eq 'Proxy' }
Assert-True 'ws bos yanit proxy'     { (Get-WebSocketCheckResult '').Level -eq 'Proxy' }
Assert-True 'ws 500 fail'            { (Get-WebSocketCheckResult "HTTP/1.1 500 Server Error`r`n`r`n").Level -eq 'Fail' }

# Sertifika karari
$cert = [byte[]] @(1, 2, 3)
Assert-True 'http ok, Windows'        { $d = Get-TrustDecision @{ Https = $false } 'Pinned'; $d.Level -eq 'Ok' -and $d.Mode -eq 'Windows' }
Assert-True 'guvenilir ok, Windows'   { $d = Get-TrustDecision @{ Https = $true; Trusted = $true } 'Insecure'; $d.Level -eq 'Ok' -and $d.Mode -eq 'Windows' }
Assert-True 'kontrol yok warn'        { $d = Get-TrustDecision @{ Https = $true; Trusted = $false; PolicyErrors = 'RemoteCertificateNameMismatch' } 'Insecure'; $d.Level -eq 'Warn' -and $d.Mode -eq 'Insecure' }
Assert-True 'ad uyusmazligi fail'     { (Get-TrustDecision @{ Https = $true; Trusted = $false; PolicyErrors = 'RemoteCertificateNameMismatch'; Certificate = $cert } 'Windows').Level -eq 'Fail' }
Assert-True 'sertifika yok fail'      { (Get-TrustDecision @{ Https = $true; Trusted = $false; PolicyErrors = 'RemoteCertificateChainErrors' } 'Windows').Level -eq 'Fail' }
Assert-True 'zincir hatasi fail'      { (Get-TrustDecision @{ Https = $true; Trusted = $false; PolicyErrors = 'RemoteCertificateChainErrors'; ChainProblems = 'NotTimeValid'; Certificate = $cert } 'Windows').Level -eq 'Fail' }
Assert-True 'zaten sabit ok, Pinned'  { $d = Get-TrustDecision @{ Https = $true; Trusted = $false; PolicyErrors = 'RemoteCertificateChainErrors'; ChainProblems = 'NoError'; Certificate = $cert; AlreadyPinned = $true } 'Windows'; $d.Level -eq 'Ok' -and $d.Mode -eq 'Pinned' }
Assert-True 'sabitleme sorulur'       { $d = Get-TrustDecision @{ Https = $true; Trusted = $false; PolicyErrors = 'RemoteCertificateChainErrors'; ChainProblems = 'NoError'; Certificate = $cert } 'Windows'; $d.Level -eq 'Ask' -and $d.Mode -eq 'Pinned' }
Assert-True 'proxy notu mesajda'      { (Get-TrustDecision @{ Https = $true; Trusted = $false; PolicyErrors = 'RemoteCertificateChainErrors'; ChainProblems = 'NoError'; Certificate = $cert; Proxy = 'http://proxy:8080/' } 'Windows').Message -match 'proxy:8080' }

# Sertifika bilgisi (kendinden imzali, bellekte uretilir)
Initialize-GuiHelper
$rsa = [Security.Cryptography.RSA]::Create(2048)
$request = New-Object Security.Cryptography.X509Certificates.CertificateRequest('CN=jenkins.test', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
$selfSigned = $request.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-1), [DateTimeOffset]::Now.AddDays(30))
$info = Get-CertificateInfo $selfSigned.RawData
Assert-True 'sertifika SHA-256'       { $info.Sha256 -cmatch '^[0-9A-F]{64}$' }
Assert-True 'sertifika SHA-1'         { $info.Sha1 -eq $selfSigned.Thumbprint }
Assert-True 'kendinden imzali'        { $info.SelfIssued }
Assert-True 'bilgi metni'             { $text = Format-CertificateInfo $info; $text -match 'CN=jenkins.test' -and $text -match $info.Sha256 -and $text -notmatch 'Kok sertifika alinamadi' }
Assert-True 'kok degilse uyari'       { $copy = $info.Clone(); $copy.SelfIssued = $false; (Format-CertificateInfo $copy) -match 'Kok sertifika alinamadi' }

# Hesap
Assert-True 'DOMAIN\ad ayrilir'       { $p = Split-AccountName 'CORP\svc.jenkins'; $p.Domain -eq 'CORP' -and $p.User -eq 'svc.jenkins' }
Assert-True '.\ad yerel makine'       { (Split-AccountName '.\svc').Domain -eq $env:COMPUTERNAME }
Assert-True 'oneksiz ad domainsiz'    { $p = Split-AccountName ' svc.jenkins '; $null -eq $p.Domain -and $p.User -eq 'svc.jenkins' }
Assert-True 'UPN domainsiz'           { $null -eq (Split-AccountName 'svc@corp.local').Domain }
Assert-True 'logon 0 ok'              { (Get-AccountCheckResult 'CORP\svc' 'CORP\svc' 0 '').Level -eq 'Ok' }
Assert-True 'logon 1385 warn (batch)' { $r = Get-AccountCheckResult 'svc' 'CORP\svc' 1385 ''; $r.Level -eq 'Warn' -and $r.Message -match 'batch' }
Assert-True 'logon 1326 fail'         { (Get-AccountCheckResult 'CORP\svc' 'CORP\svc' 1326 '').Level -eq 'Fail' }
Assert-True 'logon diger fail'        { (Get-AccountCheckResult 'CORP\svc' 'CORP\svc' 1909 '').Level -eq 'Fail' }
Assert-True 'cozulen ad mesajda'      { (Get-AccountCheckResult 'svc' 'HOST\svc' 0 '').Message -match "'svc' -> 'HOST\\svc'" }

# Kur dugmesi kapisi
Assert-True 'testler gecince kur'     { Test-CanInstall @{ Url = 'Ok'; Account = 'Warn'; Ws = 'Proxy' } }
Assert-True 'ws testi yoksa kur yok'  { -not (Test-CanInstall @{ Url = 'Ok'; Account = 'Ok'; Ws = $null }) }
Assert-True 'url fail kur yok'        { -not (Test-CanInstall @{ Url = 'Fail'; Account = 'Ok'; Ws = 'Ok' }) }
Assert-True 'ws fail kur yok'         { -not (Test-CanInstall @{ Url = 'Ok'; Account = 'Ok'; Ws = 'Fail' }) }

# Ozet
$summary = Format-InstallSummary @{ Steps = @('adim bir', 'adim iki'); Warnings = @('dikkat') } @(42, 43)
Assert-True 'ozet adimlari'           { $summary -match '- adim bir' -and $summary -match '- adim iki' }
Assert-True 'ozet uyarisi'            { $summary -match 'UYARI: dikkat' }
Assert-True 'ozet PID'                { $summary -match 'PID 42, 43' }
Assert-True 'ozet uyarisiz'           { (Format-InstallSummary @{ Steps = @('x'); Warnings = @() }) -notmatch 'UYARI' }

# Var olan wrapper'dan alanlar
$tmp = Join-Path $env:TEMP ('jatg-' + [guid]::NewGuid() + '.ps1')
try {
    [IO.File]::WriteAllText($tmp, (New-WrapperScript @wrapperArgs -TrustMode 'Pinned'))
    $existing = Read-ExistingWrapper $tmp
    Assert-True 'wrapper okunur: ad'    { $existing.AgentName -eq 'build-01' }
    Assert-True 'wrapper okunur: url'   { $existing.JenkinsUrl -eq 'https://jenkins.example.com/' }
    Assert-True 'wrapper okunur: java'  { $existing.JavaExe -eq "C:\jdk's\bin\java.exe" }
    Assert-True 'wrapper okunur: mod'   { $existing.TrustMode -eq 'Pinned' -and $existing.WorkDir -eq 'C:\jenkins' }
} finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}
Assert-True 'wrapper yoksa bos'       { (Read-ExistingWrapper (Join-Path $env:TEMP 'yok-yok.ps1')).Count -eq 0 }

# Yeniden acma
Assert-True 'relaunch STA ve dosya'   { $a = Get-GuiRelaunchArgument 'C:\t\x.ps1' 'https://x/y.ps1'; $a -match '-STA' -and $a -match '-File "C:\\t\\x.ps1"' -and $a -match 'Bypass' }

Assert-True 'relaunch iex: diske yazmaz' {
    $a = Get-GuiRelaunchArgument '' 'https://example.com/a.ps1'
    $cmd = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String(($a -split '-EncodedCommand ')[1]))
    $a -match '-STA' -and $a -notmatch '-File' -and $cmd -match "irm 'https://example.com/a.ps1' \| iex" -and $cmd -match 'Tls12'
}
Write-Host ''
if ($script:Failed -gt 0) {
    Write-Host "$script:Failed test basarisiz." -ForegroundColor Red
    exit 1
}
Write-Host 'Tum testler gecti.' -ForegroundColor Green
