# Install-JenkinsAgent.ps1 icindeki saf yardimci fonksiyonlarin testleri.
# Pester gerektirmez:  powershell.exe -NoProfile -File windows\tests\Install-JenkinsAgent.Tests.ps1
# Hata varsa cikis kodu 1 olur.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Install-JenkinsAgent.ps1')

$script:Failed = 0

function Assert-True([string] $Name, [scriptblock] $Test) {
    try {
        if (& $Test) { Write-Host "PASS  $Name" } else { Write-Host "FAIL  $Name" -ForegroundColor Red; $script:Failed++ }
    } catch {
        Write-Host "FAIL  $Name : $($_.Exception.Message)" -ForegroundColor Red
        $script:Failed++
    }
}

function Assert-Throws([string] $Name, [scriptblock] $Test) {
    $threw = $false
    try { & $Test | Out-Null } catch { $threw = $true }
    Assert-True $Name { $threw }
}

# Java surumu
Assert-True 'java 25'           { (Get-JavaMajorVersion 'openjdk version "25" 2025-09-16') -eq 25 }
Assert-True 'java 17.0.12'      { (Get-JavaMajorVersion 'openjdk version "17.0.12" 2024-07-16 LTS') -eq 17 }
Assert-True 'java 21 cok satir' { (Get-JavaMajorVersion "Picked up JAVA_TOOL_OPTIONS: -Xmx1g`nopenjdk version `"21.0.4`"") -eq 21 }
Assert-True 'java 1.8'          { (Get-JavaMajorVersion 'java version "1.8.0_421"') -eq 8 }
Assert-True 'java taninmayan'   { (Get-JavaMajorVersion 'command not found') -eq 0 }

# Java yolu
$root = Join-Path $env:TEMP ('jat-' + [guid]::NewGuid())
$bin = Join-Path $root 'jdk-25\bin'
New-Item -ItemType Directory -Path $bin -Force | Out-Null
$exe = Join-Path $bin 'java.exe'
Set-Content -LiteralPath $exe -Value ''
try {
    Assert-True 'JAVA_HOME klasoru'     { (Resolve-JavaExe (Join-Path $root 'jdk-25')) -eq $exe }
    Assert-True 'bin klasoru'           { (Resolve-JavaExe $bin) -eq $exe }
    Assert-True 'java.exe yolu'         { (Resolve-JavaExe $exe) -eq $exe }
    Assert-True 'tirnakli yol'          { (Resolve-JavaExe ('"' + $bin + '\"')) -eq $exe }
    Assert-True 'olmayan klasor'        { $null -eq (Resolve-JavaExe (Join-Path $root 'yok')) }
    Assert-True 'bos deger'             { $null -eq (Resolve-JavaExe '') }
    Assert-Throws 'UNC reddedilir'      { Resolve-JavaExe '\\server\share\jdk' }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}

# URL
Assert-True 'url sonuna / eklenir'   { (Get-NormalizedJenkinsUrl 'https://jenkins.example.com') -eq 'https://jenkins.example.com/' }
Assert-True 'fazla / temizlenir'     { (Get-NormalizedJenkinsUrl ' https://jenkins.example.com/// ') -eq 'https://jenkins.example.com/' }
Assert-True 'alt yol korunur'        { (Get-NormalizedJenkinsUrl 'http://ci.example.com:8080/jenkins') -eq 'http://ci.example.com:8080/jenkins/' }
Assert-True 'agent.jar url'          { (Get-AgentJarUrl 'https://jenkins.example.com') -eq 'https://jenkins.example.com/jnlpJars/agent.jar' }
Assert-Throws 'semasiz url reddedilir' { Get-NormalizedJenkinsUrl 'jenkins.example.com' }
Assert-Throws 'bos url reddedilir'     { Get-NormalizedJenkinsUrl '' }

# Agent adi ve surec eslesmesi
Assert-True 'gecerli ad'          { Test-AgentName 'build-01.win_x64' }
Assert-True 'bosluklu ad red'     { -not (Test-AgentName 'build 01') }
Assert-True 'yol karakteri red'   { -not (Test-AgentName 'a\b') }
$prevCulture = [Threading.Thread]::CurrentThread.CurrentCulture
[Threading.Thread]::CurrentThread.CurrentCulture = 'tr-TR'
Assert-True 'tr-TR buyuk I'       { Test-AgentName 'BUILDIST01' }
[Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
$pattern = Get-AgentNamePattern 'build-01'
Assert-True 'ad eslesir'          { 'java -jar C:\a\agent.jar -url x -name build-01 -webSocket' -match $pattern }
Assert-True 'satir sonunda eslesir' { 'java -jar agent.jar -name build-01' -match $pattern }
Assert-True 'tirnakli ad eslesir' { 'java.exe -jar "C:\a b\agent.jar" -name "build-01" -webSocket' -match $pattern }
Assert-True 'onek eslesmez'       { -not ('java -jar agent.jar -name build-010 -webSocket' -match $pattern) }
Assert-True 'nokta joker degil'   { -not ('java -jar agent.jar -name aXb' -match (Get-AgentNamePattern 'a.b')) }

# Hesap
Assert-True 'SYSTEM'              { Test-IsSystemAccount 'SYSTEM' }
Assert-True 'NT AUTHORITY\SYSTEM' { Test-IsSystemAccount 'NT AUTHORITY\SYSTEM' }
Assert-True 'bos hesap SYSTEM'    { Test-IsSystemAccount '' }
Assert-True 'kullanici'           { -not (Test-IsSystemAccount 'CORP\svc-build') }
Assert-True 'UNC tespiti'         { (Test-IsUncPath '\\srv\x') -and -not (Test-IsUncPath 'C:\x') }

# Gorev ve yeniden baslatma argumanlari
Assert-True 'gorev argumani'      { (Get-TaskArgument 'C:\jenkins agent\start-agent.ps1') -eq '-NoProfile -ExecutionPolicy Bypass -File "C:\jenkins agent\start-agent.ps1"' }
Assert-True 'gorev adi'           { (Get-TaskName 'build-01') -eq 'JenkinsAgent-build-01' }
$password = New-Object Security.SecureString
$password.AppendChar('p')
$cred = New-Object pscredential('u', $password)
$relaunch = Get-RelaunchArgument -Bound ([ordered]@{ JenkinsUrl = 'https://jenkins.example.com/'; InstallDir = 'C:\a b'; NonInteractive = [switch]$true; Force = [switch]$false; RunAsCredential = $cred }) -ScriptPath 'C:\t\i.ps1'
Assert-True 'relaunch argumanlari' { $relaunch -eq '-NoProfile -ExecutionPolicy Bypass -NoExit -File "C:\t\i.ps1" -JenkinsUrl "https://jenkins.example.com/" -InstallDir "C:\a b" -NonInteractive' }
$relaunchSecret = Get-RelaunchArgument -Bound ([ordered]@{ AgentName = 'build-01'; Secret = 'abc123'; NonInteractive = [switch]$true }) -ScriptPath 'C:\t\i.ps1'
Assert-True 'relaunch secret tasimaz' { $relaunchSecret -eq '-NoProfile -ExecutionPolicy Bypass -NoExit -File "C:\t\i.ps1" -AgentName "build-01"' }
Assert-True 'relaunch secret yok'     { -not $relaunchSecret.Contains('abc123') }

# Yerel yol kontrolu
Assert-Throws 'UNC kurulum klasoru red' { Assert-LocalPath '\\server\share\jenkins-agent' }
Assert-True 'yerel klasor kabul'        { Assert-LocalPath 'C:\jenkins-agent'; $true }

# Uretilen wrapper
$wrapper = New-WrapperScript -AgentName 'build-01' -JenkinsUrl 'https://jenkins.example.com/' -JavaExe "C:\o'java\bin\java.exe" -InstallDir 'C:\jenkins-agent' -WorkDir 'C:\jenkins'
$parseErrors = $null
[System.Management.Automation.Language.Parser]::ParseInput($wrapper, [ref]$null, [ref]$parseErrors) | Out-Null
Assert-True 'wrapper parse hatasiz'   { $parseErrors.Count -eq 0 }
Assert-True 'wrapper yer tutucu yok'  { $wrapper -notmatch '__[A-Z_]+__' }
Assert-True 'wrapper tirnak kacisi'   { $wrapper.Contains("`$JavaExe    = 'C:\o''java\bin\java.exe'") }
Assert-True 'wrapper secret dosyadan' { $wrapper.Contains("'-secret', ('@' + `$SecretFile)") -and $wrapper.Contains("C:\jenkins-agent\secret.txt") }
Assert-True 'wrapper fonksiyonlar'    { $wrapper.Contains('function Get-AgentProcess {') -and $wrapper.Contains('function Get-AgentNamePattern {') -and $wrapper.Contains('function Get-TrustArgument {') }
Assert-True 'wrapper varsayilan Windows' { $wrapper.Contains("`$TrustMode  = 'Windows'") }
foreach ($mode in 'Pinned', 'Insecure') {
    $modeWrapper = New-WrapperScript -AgentName 'build-01' -JenkinsUrl 'https://jenkins.example.com/' -JavaExe 'C:\java\bin\java.exe' -InstallDir 'C:\jenkins agent' -WorkDir 'C:\jenkins' -TrustMode $mode
    $modeErrors = $null
    [System.Management.Automation.Language.Parser]::ParseInput($modeWrapper, [ref]$null, [ref]$modeErrors) | Out-Null
    Assert-True "wrapper $mode parse hatasiz" { $modeErrors.Count -eq 0 }
    Assert-True "wrapper $mode modu"          { $modeWrapper.Contains("`$TrustMode  = '$mode'") -and $modeWrapper.Contains("`$TrustStore = 'C:\jenkins agent\truststore.p12'") }
}

# Sertifika
$pinnedArgs = Get-TrustArgument 'Pinned' 'C:\a b\truststore.p12' 'changeit'
Assert-True 'pinned java argumanlari' { ($pinnedArgs.Java -join '|') -eq '-Djavax.net.ssl.trustStore=C:\a b\truststore.p12|-Djavax.net.ssl.trustStoreType=PKCS12|-Djavax.net.ssl.trustStorePassword=changeit' }
Assert-True 'pinned agent argumani yok' { @($pinnedArgs.Agent).Count -eq 0 }
$windowsArgs = Get-TrustArgument 'Windows' 'x' 'y'
Assert-True 'windows java argumani'   { ($windowsArgs.Java -join '|') -eq '-Djavax.net.ssl.trustStoreType=Windows-ROOT' -and @($windowsArgs.Agent).Count -eq 0 }
$insecureArgs = Get-TrustArgument 'Insecure' 'x' 'y'
Assert-True 'insecure agent argumani' { ($insecureArgs.Agent -join '|') -eq '-noCertificateCheck' -and -not (($insecureArgs.Java -join ' ') -match 'trustStore=') }
Assert-True 'storepass sabit'         { $TrustStorePassword -eq 'changeit' -and $TrustStoreFile -eq 'truststore.p12' }
$sha = 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'
Assert-True 'thumbprint ayni'         { (ConvertTo-Thumbprint $sha) -eq $sha }
Assert-True 'thumbprint kucuk ve :'   { (ConvertTo-Thumbprint (($sha.ToLowerInvariant() -split '(..)' | Where-Object { $_ }) -join ':')) -eq $sha }
Assert-True 'thumbprint bosluklu'     { (ConvertTo-Thumbprint (' ' + $sha.Substring(0, 32) + ' ' + $sha.Substring(32) + ' ')) -eq $sha }
Assert-True 'thumbprint kisa red'     { $null -eq (ConvertTo-Thumbprint 'ABCD') }
Assert-True 'thumbprint SHA-1 red'    { $null -eq (ConvertTo-Thumbprint ('A' * 40)) }
Assert-True 'thumbprint hex disi red' { $null -eq (ConvertTo-Thumbprint ('G' * 64)) }
Assert-True 'thumbprint bos red'      { $null -eq (ConvertTo-Thumbprint '') }
Assert-True 'kendinden imzali'        { Test-IsSelfIssued 'CN=Corp Root, DC=corp' 'CN=Corp Root, DC=corp' }
Assert-True 'site sertifikasi'        { -not (Test-IsSelfIssued 'CN=jenkins.corp' 'CN=Corp Root, DC=corp') }
Initialize-TlsHelper
Assert-True 'sha256 hesap'            { [JenkinsAgentTls]::GetSha256([Text.Encoding]::ASCII.GetBytes('abc')) -eq $sha }
Assert-True 'pin: hatasiz zincir'     { [JenkinsAgentTls]::IsPinnedChainValid($null, 'None', $sha) }
Assert-True 'pin: ad uyusmazligi red' { -not [JenkinsAgentTls]::IsPinnedChainValid($null, 'RemoteCertificateNameMismatch', $sha) }
Assert-True 'pin: zincir yok red'     { -not [JenkinsAgentTls]::IsPinnedChainValid($null, 'RemoteCertificateChainErrors', $sha) }
Assert-True 'global callback yok'     { $null -eq [Net.ServicePointManager]::ServerCertificateValidationCallback }
Assert-True 'http TLS kontrolu yok'   { $null -eq (Get-JenkinsTls 'http://jenkins.example.com/') }
Assert-True 'http Windows modu'       { (Resolve-TrustMode -Probe $null -TrustStorePath 'C:\yok\truststore.p12').Mode -eq 'Windows' }
Assert-True 'olmayan truststore bos'  { @(Get-TrustStoreThumbprint 'C:\yok\truststore.p12').Count -eq 0 }

# Guven karari (sahte probe)
$rsa = [Security.Cryptography.RSA]::Create(2048)
$certRequest = New-Object Security.Cryptography.X509Certificates.CertificateRequest('CN=Test Root', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
$testCert = $certRequest.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-1), [DateTimeOffset]::Now.AddDays(1)).RawData
$testSha = [JenkinsAgentTls]::GetSha256($testCert)
function New-FakeProbe([string] $PolicyErrors = 'RemoteCertificateChainErrors', [string] $ChainProblems = 'NoError', $Certificate = $testCert) {
    $probe = New-Object JenkinsAgentTlsProbe
    $probe.PolicyErrors = $PolicyErrors
    $probe.ChainProblems = $ChainProblems
    $probe.TopCertificate = $Certificate
    return $probe
}
function Invoke-Trust($Probe, [string[]] $Answers = @()) {
    # Read-Host sirayla verilen cevaplari doner; sorulan soru sayisi $script:Asked'da.
    $script:Answers = $Answers
    $script:Asked = 0
    try { return (Resolve-TrustMode -Probe $Probe -TrustStorePath 'C:\yok\truststore.p12' 6>$null).Mode }
    catch { return 'THROW' }
}
function Read-Host { $answer = $script:Answers[$script:Asked]; $script:Asked++; return $answer }
$untrusted = New-FakeProbe
$expired = New-FakeProbe -ChainProblems 'NotTimeValid'

$NonInteractive = $true; $Force = $true
Assert-True 'NI+Force parametresiz red'   { (Invoke-Trust $untrusted) -eq 'THROW' }
Assert-True 'NI+Force suresi gecmis red'  { (Invoke-Trust $expired) -eq 'THROW' }
$TrustedCertThumbprint = $testSha.ToLowerInvariant()
Assert-True 'NI thumbprint eslesir'       { (Invoke-Trust $untrusted) -eq 'Pinned' }
Assert-True 'NI thumbprint suresi gecmis' { (Invoke-Trust $expired) -eq 'THROW' }
$TrustedCertThumbprint = '0' * 64
Assert-True 'NI thumbprint uyusmaz'       { (Invoke-Trust $untrusted) -eq 'THROW' }
$TrustedCertThumbprint = $null
Assert-True 'ad uyusmazligi red'          { (Invoke-Trust (New-FakeProbe -PolicyErrors 'RemoteCertificateNameMismatch')) -eq 'THROW' }
Assert-True 'sertifika yok red'           { (Invoke-Trust (New-FakeProbe -PolicyErrors 'RemoteCertificateNotAvailable' -Certificate $null)) -eq 'THROW' }
$SkipCertificateCheck = $true
Assert-True 'sertifika yok + Skip'        { (Invoke-Trust (New-FakeProbe -PolicyErrors 'RemoteCertificateNotAvailable' -Certificate $null)) -eq 'Insecure' }
$SkipCertificateCheck = $false
Assert-True 'Windows guveniyor'           { (Resolve-TrustMode -Probe (New-Object JenkinsAgentTlsProbe -Property @{ Trusted = $true }) -TrustStorePath 'x' 6>$null).Mode -eq 'Windows' }

$NonInteractive = $false
Assert-True 'Force pin onayini vermez'    { (Invoke-Trust $untrusted @('1', '')) -eq 'THROW' }
Assert-True 'Force bypass onayini vermez' { (Invoke-Trust $untrusted @('2', '')) -eq 'THROW' }
$Force = $false
Assert-True 'pin onayla'                  { (Invoke-Trust $untrusted @('1', 'e')) -eq 'Pinned' }
Assert-True 'bypass onayla'               { (Invoke-Trust $untrusted @('2', 'e')) -eq 'Insecure' }
Assert-True 'iptal'                       { (Invoke-Trust $untrusted @('3')) -eq 'THROW' }
Assert-True 'gecersiz secim tekrar sorar' { ((Invoke-Trust $untrusted @('4', 'x', '1', 'e')) -eq 'Pinned') -and $script:Asked -eq 4 }
Assert-True 'suresi gecmis pin sunulmaz'  { ((Invoke-Trust $expired @('1', '3')) -eq 'THROW') -and $script:Asked -eq 2 }
Assert-True 'suresi gecmis varsayilan iptal' { (Invoke-Trust $expired @('')) -eq 'THROW' }
Assert-True 'suresi gecmis bypass'        { (Invoke-Trust $expired @('2', 'e')) -eq 'Insecure' }
Remove-Item function:Read-Host

# Sistem proxy'si
$prevProxy = [Net.WebRequest]::DefaultWebProxy
[Net.WebRequest]::DefaultWebProxy = New-Object Net.WebProxy('http://proxy.local:8080', $false, [string[]] @('jenkins\.direct\.org'))
Assert-True 'proxy tespit edilir'     { (Get-SystemProxy 'https://jenkins.example.com/') -eq 'http://proxy.local:8080/' }
Assert-True 'proxy bypass listesi'    { $null -eq (Get-SystemProxy 'https://jenkins.direct.org/') }
[Net.WebRequest]::DefaultWebProxy = $prevProxy

# Java ciktisi logu
Assert-True 'wrapper java logu'       { $wrapper.Contains("`$JavaLogPath = 'C:\jenkins-agent\agent-java.log'") -and $wrapper.Contains('ForEach-Object { Add-JavaLog') -and $wrapper.Contains('function Limit-LogFile {') }
$logDir = Join-Path $env:TEMP ('jat-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $logDir | Out-Null
try {
    $log = Join-Path $logDir 'agent-java.log'
    Set-Content -LiteralPath $log -Value ('x' * 50)
    Limit-LogFile $log 100
    Assert-True 'log sinir altinda kalir'  { (Test-Path -LiteralPath $log) -and -not (Test-Path -LiteralPath "$log.1") }
    Set-Content -LiteralPath "$log.1" -Value 'eski yedek'
    Set-Content -LiteralPath $log -Value ('y' * 200)
    Limit-LogFile $log 100
    Assert-True 'log tek yedege doner'     { (-not (Test-Path -LiteralPath $log)) -and ((Get-Content -LiteralPath "$log.1") -like 'yyy*') -and @(Get-ChildItem -LiteralPath $logDir).Count -eq 1 }
    Assert-True 'olmayan log hata vermez'  { Limit-LogFile (Join-Path $logDir 'yok.log') 100; $true }
} finally {
    Remove-Item -LiteralPath $logDir -Recurse -Force
}

# Cift agent tespiti ve secret maskeleme
$own = 'java.exe -Djavax.net.ssl.trustStoreType=Windows-ROOT -jar C:\jenkins-agent\agent.jar -url https://j/ -secret @C:\jenkins-agent\secret.txt -name build-01 -webSocket'
$manual = 'java -jar D:\tmp\agent.jar -url https://j/ -secret ' + ('ab' * 32) + ' -name build-01 -webSocket'
$jnlp = 'java -jar agent.jar -jnlpUrl https://j/computer/build-01/jenkins-agent.jnlp ' + ('cd' * 32) + ' -workDir C:\x'
Assert-True 'kendi sureci'            { (Test-IsNodeAgentCommandLine $own 'build-01') -and (Test-IsOwnAgentCommandLine $own 'build-01' 'C:\jenkins-agent\agent.jar') }
Assert-True 'elle baslatilan yabanci' { (Test-IsNodeAgentCommandLine $manual 'build-01') -and -not (Test-IsOwnAgentCommandLine $manual 'build-01' 'C:\jenkins-agent\agent.jar') }
Assert-True 'jnlpUrl yabanci'         { (Test-IsNodeAgentCommandLine $jnlp 'build-01') -and -not (Test-IsOwnAgentCommandLine $jnlp 'build-01' 'C:\jenkins-agent\agent.jar') }
Assert-True 'baska node eslesmez'     { -not (Test-IsNodeAgentCommandLine $jnlp 'build-010') -and -not (Test-IsNodeAgentCommandLine 'java -jar app.jar -name build-01' 'build-01') }
Assert-True 'secret maskelenir'       { (Hide-Secret $manual) -eq 'java -jar D:\tmp\agent.jar -url https://j/ -secret *** -name build-01 -webSocket' }
Assert-True 'konumsal secret maskelenir' { -not (Hide-Secret $jnlp).Contains('cdcd') -and (Hide-Secret $jnlp).Contains('/computer/build-01/') }
Assert-True 'tirnakli secret maskelenir' { (Hide-Secret 'x -secret "a b" -name n') -eq 'x -secret *** -name n' }

# Mevcut zamanlanmis gorevler
function New-FakeTask([string] $Name, [string] $Execute, [string] $Arguments) {
    return [pscustomobject]@{ TaskName = $Name; TaskPath = '\'; State = 'Ready'; Actions = @([pscustomobject]@{ Execute = $Execute; Arguments = $Arguments }) }
}
Assert-True 'gorev: agent.jar action'   { Test-IsJenkinsTask (New-FakeTask 'Eski' 'java.exe' '-jar C:\x\agent.jar -name build-01') }
Assert-True 'gorev: jenkins adli'       { Test-IsJenkinsTask (New-FakeTask 'Jenkins Slave' 'cmd.exe' '/c C:\x\run.bat') }
Assert-True 'gorev: ilgisiz'            { -not (Test-IsJenkinsTask (New-FakeTask 'Yedek' 'robocopy.exe' 'C:\a D:\b')) }
Assert-True 'gorev komutu maskeli'      { (Get-TaskCommandText (New-FakeTask 'Eski' 'java.exe' ('-jar agent.jar -secret ' + ('ef' * 32)))) -eq 'java.exe -jar agent.jar -secret ***' }

# Gorev karari (sahte Task Scheduler): onaylanan gorev silinmez, devre disi birakilip doner
function Get-ScheduledTask { $script:FakeTasks }
function Stop-ScheduledTask { }
function Disable-ScheduledTask([string] $TaskPath, [string] $TaskName) { $script:Disabled += $TaskName }
function Unregister-ScheduledTask([string] $TaskPath, [string] $TaskName) { $script:Removed += $TaskName }
function Invoke-TaskCheck {
    $script:Disabled = @(); $script:Removed = @()
    try { $script:Returned = @(Resolve-ExistingAgentTask 'JenkinsAgent-build-01' 'build-01' 6>$null); return 'OK' } catch { return 'THROW' }
}
$NonInteractive = $true; $Force = $false; $ReplaceExistingTask = $false
$ownTask = New-FakeTask 'JenkinsAgent-build-01' 'powershell.exe' '-File C:\jenkins-agent\start-agent.ps1'
$otherTasks = @((New-FakeTask 'Jenkins Eski' 'java.exe' '-jar D:\agent.jar -name build-01'), (New-FakeTask 'Jenkins Yedek' 'robocopy.exe' 'D:\jenkins E:\yedek'), (New-FakeTask 'Baska Node' 'java.exe' '-jar D:\agent.jar -name build-02'), (New-FakeTask 'JenkinsAgent-diger' 'powershell.exe' '-File x'))
$script:FakeTasks = @($ownTask) + $otherTasks
Assert-True 'NI karar goreve dokunmaz' { ((Invoke-TaskCheck) -eq 'OK') -and (($script:Returned.TaskName -join ',') -eq 'JenkinsAgent-build-01') -and $script:Disabled.Count -eq 0 -and $script:Removed.Count -eq 0 }
Disable-ReplacedTask $script:Returned 6>$null
Assert-True 'onaydan sonra devre disi, silinmez' { (($script:Disabled -join ',') -eq 'JenkinsAgent-build-01') -and $script:Removed.Count -eq 0 }
$ReplaceExistingTask = $true
$script:FakeTasks = $otherTasks
Assert-True 'NI ReplaceExistingTask sadece bu node' { ((Invoke-TaskCheck) -eq 'OK') -and (($script:Returned.TaskName -join ',') -eq 'Jenkins Eski') }
Remove-ReplacedTask @($ownTask, $otherTasks[0]) 'JenkinsAgent-build-01' 6>$null
Assert-True 'kayittan sonra sadece yabanci silinir' { ($script:Removed -join ',') -eq 'Jenkins Eski' }
$ReplaceExistingTask = $false; $NonInteractive = $false
function Read-Host { 'h' }
$script:FakeTasks = @(New-FakeTask 'JenkinsAgent-build-01' 'powershell.exe' 'x')
Assert-True 'kendi gorevi reddedilirse dur' { ((Invoke-TaskCheck) -eq 'THROW') -and $script:Disabled.Count -eq 0 }
Remove-Item function:Read-Host, function:Get-ScheduledTask, function:Stop-ScheduledTask, function:Disable-ScheduledTask, function:Unregister-ScheduledTask
$NonInteractive = $false

# WebSocket on kontrolu: Jenkins 2.580.3'te olculen kod ve govde kombinasyonlari, sahte sunucu uzerinden
$J = "X-Jenkins: 2.580.3`r`n"
$wsCases = @(
    @{ Name = '500 + X-Jenkins ad ve secret dogru'; Reply = "HTTP/1.1 500 Server Error`r`n${J}Content-Length: 20`r`n`r`njava.io.IOException!"; Kind = 'Ok' }
    @{ Name = '101 tamam';                Reply = "HTTP/1.1 101 Switching Protocols`r`nUpgrade: websocket`r`n`r`nKALAN"; Kind = 'Ok' }
    @{ Name = '403 secret yanlis';        Reply = "HTTP/1.1 403 Forbidden`r`n${J}Content-Length: 0`r`n`r`n"; Kind = 'Secret' }
    @{ Name = '400 no such agent';        Reply = "HTTP/1.1 400 Bad Request`r`n${J}Content-Length: 14`r`n`r`nno such agent`n"; Kind = 'Node' }
    @{ Name = '400 baslik yok';           Reply = "HTTP/1.1 400 Bad Request`r`n${J}Content-Length: 66`r`n`r`nThis endpoint is only for use from agent.jar in WebSocket mode....."; Kind = 'Headers' }
    @{ Name = '502 X-Jenkins yok';        Reply = "HTTP/1.1 502 Bad Gateway`r`nServer: nginx`r`nContent-Length: 39`r`n`r`n<html><h1>502 Bad Gateway</h1></html>.."; Kind = 'NotJenkins' }
    @{ Name = '404 IIS sayfasi';          Reply = "HTTP/1.1 404 Not Found`r`nServer: Microsoft-IIS/10.0`r`n`r`n<html>IIS 404</html>"; Kind = 'NotJenkins' }
    @{ Name = '500 X-Jenkins yok';        Reply = "HTTP/1.1 500 Server Error`r`nContent-Length: 5`r`n`r`nhata!"; Kind = 'NotJenkins' }
    @{ Name = '404 Jenkins diger';        Reply = "HTTP/1.1 404 Not Found`r`n${J}Content-Length: 9`r`n`r`nnot found"; Kind = 'Other' }
    @{ Name = 'secret govdede maskelenir'; Reply = "HTTP/1.1 409 Conflict`r`n${J}Content-Length: 17`r`n`r`nbad key s3cr3t ok"; Kind = 'Other' }
)
$listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = $listener.LocalEndpoint.Port
$serverPs = [powershell]::Create().AddScript({
    param($Listener, $Replies)
    $requests = @()
    foreach ($reply in $Replies) {
        $server = $Listener.AcceptTcpClient()
        $server.ReceiveTimeout = 10000
        $reader = New-Object IO.StreamReader($server.GetStream())
        $lines = @()
        while (($line = $reader.ReadLine())) { $lines += $line }
        $requests += ,$lines
        $bytes = [Text.Encoding]::ASCII.GetBytes($reply)
        $server.GetStream().Write($bytes, 0, $bytes.Length)
        Start-Sleep -Milliseconds 300
        $server.Close()
    }
    return ,$requests
}).AddArgument($listener).AddArgument([string[]] @($wsCases | ForEach-Object { $_.Reply }))
$serverRun = $serverPs.BeginInvoke()
try {
    $wsResults = @(foreach ($case in $wsCases) {
        $raw = [JenkinsAgentTls]::ProbeWebSocket("http://127.0.0.1:$port/jenkins/wsagents/", 'build-01', 's3cr3t', 'Windows', '')
        @{ Raw = $raw; Result = (Get-WebSocketCheckResult $raw 's3cr3t') }
    })
    $requests = @($serverPs.EndInvoke($serverRun) | ForEach-Object { $_ })
} finally { $listener.Stop(); $serverPs.Dispose() }
for ($n = 0; $n -lt $wsCases.Count; $n++) {
    $case = $wsCases[$n]; $r = $wsResults[$n].Result
    Assert-True "ws $($case.Name)" { ($r.Kind -eq $case.Kind) -and ($r.Ok -eq ($case.Kind -eq 'Ok')) }
}
$lines = $requests[0]
$wsKey = ($lines | Where-Object { $_ -like 'Sec-WebSocket-Key: *' }) -replace '^Sec-WebSocket-Key: ', ''
Assert-True 'ws istek satiri'         { $lines[0] -eq 'GET /jenkins/wsagents/ HTTP/1.1' }
Assert-True 'ws istek basliklari'     { ($lines -contains 'Node-Name: build-01') -and ($lines -contains 'Secret-Key: s3cr3t') -and ($lines -contains 'Upgrade: websocket') -and ($lines -contains 'Connection: Upgrade') -and ($lines -contains 'Sec-WebSocket-Version: 13') -and ($lines -contains 'X-Remoting-Capability: dummy') }
Assert-True 'ws Secret basligi yok'   { -not ($lines -like 'Secret: *') }
Assert-True 'ws anahtar 16 bayt'      { [Convert]::FromBase64String($wsKey).Length -eq 16 }
Assert-True 'ws anahtar rastgele'     { $wsKey -ne (($requests[1] | Where-Object { $_ -like 'Sec-WebSocket-Key: *' }) -replace '^Sec-WebSocket-Key: ', '') }
Assert-True 'ws 101 govde okunmaz'    { -not $wsResults[1].Raw.Contains('KALAN') }
Assert-True 'ws govde okunur'         { $wsResults[3].Raw.Contains('no such agent') }
Assert-True 'ws secret maskelenir'    { ($wsResults[9].Result.Message -match 'bad key \*\*\* ok') -and -not $wsResults[9].Result.Message.Contains('s3cr3t') }
Assert-True 'ws diger kod ve ozet'    { $wsResults[8].Result.Message -match '404.*not found' }
Assert-True 'ws proxy ozeti'          { $wsResults[5].Result.Message -match '502 Bad Gateway' }
Assert-True 'ws 403 proxy notu yok'   { (Get-WebSocketCheckResult "HTTP/1.1 403 Forbidden`r`n`r`n").Message -notmatch 'proxy' }
Assert-True 'ws 500 mesaji kodlu'     { $wsResults[0].Result.Message -match "ad ve secret'i kabul etti \(500\)" }
# Govde okumasi toplam 3 sn ile sinirli: sunucu Content-Length'siz ve yarim saniyede bir bayt gonderir
$listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = $listener.LocalEndpoint.Port
$serverPs = [powershell]::Create().AddScript({
    param($Listener)
    $server = $Listener.AcceptTcpClient()
    $reader = New-Object IO.StreamReader($server.GetStream())
    while (($line = $reader.ReadLine())) { }
    $stream = $server.GetStream()
    $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 500 Server Error`r`nX-Jenkins: 1`r`n`r`n")
    $stream.Write($head, 0, $head.Length)
    try { for ($n = 0; $n -lt 20; $n++) { $stream.WriteByte(65); Start-Sleep -Milliseconds 500 } } catch { }
    $server.Close()
}).AddArgument($listener)
$serverRun = $serverPs.BeginInvoke()
try {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $slow = [JenkinsAgentTls]::ProbeWebSocket("http://127.0.0.1:$port/wsagents/", 'build-01', 's', 'Windows', '')
    $watch.Stop()
} finally { $listener.Stop(); try { $serverPs.EndInvoke($serverRun) } catch { }; $serverPs.Dispose() }
Assert-True 'ws govde okumasi 3 sn sinirli' { ($watch.Elapsed.TotalSeconds -lt 5) -and $slow.Contains('AA') }
Assert-True 'ws bos yanit'            { (Get-WebSocketCheckResult '').Kind -eq 'NotJenkins' }
Assert-Throws 'ws satir sonlu secret red' { [JenkinsAgentTls]::ProbeWebSocket('http://127.0.0.1:1/', 'n', "a`nb", 'Windows', '') }
Assert-Throws 'ws kontrol karakterli ad red' { [JenkinsAgentTls]::ProbeWebSocket('http://127.0.0.1:1/', "n`rX: y", 's', 'Windows', '') }

# Mod degisince eski truststore silinir
$storeDir = Join-Path $env:TEMP ('jat-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $storeDir | Out-Null
try {
    foreach ($mode in 'Windows', 'Insecure') {
        $store = Join-Path $storeDir 'truststore.p12'
        Set-Content -LiteralPath $store -Value 'eski'
        Set-TrustStore -Trust @{ Mode = $mode } -JavaExe 'C:\yok\java.exe' -Path $store -Identity $null 6>$null
        Assert-True "$mode modunda truststore silinir" { -not (Test-Path -LiteralPath $store) }
    }
} finally {
    Remove-Item -LiteralPath $storeDir -Recurse -Force
}

# Gorev hesabi: ad normallestirme ve erken parola dogrulamasi (LogonUser sahte)
Assert-True 'hesap .\ yerel'          { (Resolve-AccountName '.\svc.jenkins') -eq "$env:COMPUTERNAME\svc.jenkins" }
Assert-True 'hesap DOMAIN\ korunur'   { (Resolve-AccountName 'CORP\svc.jenkins') -eq 'CORP\svc.jenkins' }
Assert-True 'hesap oneksiz bulunur'   { (Resolve-AccountName $env:USERNAME) -like "*\$env:USERNAME" }
Assert-Throws 'hesap bilinmiyor'      { Resolve-AccountName ('yok-' + [guid]::NewGuid().ToString('N').Substring(0, 12)) }
$bogusPassword = New-Object Security.SecureString
'x'.ToCharArray() | ForEach-Object { $bogusPassword.AppendChar($_) }
Assert-True 'LogonUser yanlis parola 1326' { (Get-LogonError (New-Object pscredential(("$env:COMPUTERNAME\yok-" + [guid]::NewGuid().ToString('N').Substring(0, 12)), $bogusPassword))) -eq 1326 }
Assert-True 'ipucu yanlis parola'     { (Get-TaskErrorHint 'HRESULT 0x8007052e,Register-ScheduledTask') -match 'parola' }
Assert-True 'ipucu batch hakki'       { (Get-TaskErrorHint 'HRESULT 0x80070569') -match 'batch job' }
$svcPassword = New-Object Security.SecureString
'yanlis'.ToCharArray() | ForEach-Object { $svcPassword.AppendChar($_) }
$svcCred = New-Object pscredential("$env:COMPUTERNAME\svc.test", $svcPassword)
function Invoke-CredentialCheck([int[]] $Codes, [bool] $Interactive) {
    # Get-LogonError sirayla verilen kodlari doner; Get-Credential cagri sayisi $script:Prompted'da.
    $script:Codes = $Codes; $script:Tried = 0; $script:Prompted = 0
    & {
        $NonInteractive = -not $Interactive; $RunAs = $null; $RunAsCredential = $null
        if ($Interactive) { $RunAs = 'CORP\svc.test' } else { $RunAsCredential = $svcCred }
        function Get-LogonError { $code = $script:Codes[$script:Tried]; $script:Tried++; return $code }
        function Get-Credential { $script:Prompted++; return New-Object pscredential('CORP\svc.test', $svcPassword) }
        try { $c = Read-RunAsCredential 6>$null; return "OK:$($c.UserName)" } catch { return 'THROW' }
    }
}
Assert-True 'NI yanlis parola hata'      { ((Invoke-CredentialCheck @(1326) $false) -eq 'THROW') -and $script:Tried -eq 1 }
Assert-True 'NI dogru parola'            { (Invoke-CredentialCheck @(0) $false) -eq "OK:$env:COMPUTERNAME\svc.test" }
Assert-True 'batch hakki yok, devam'     { (Invoke-CredentialCheck @(1385) $false) -eq "OK:$env:COMPUTERNAME\svc.test" }
Assert-True 'kilitli hesap hata'         { (Invoke-CredentialCheck @(1909) $false) -eq 'THROW' }
Assert-True 'yanlis parola tekrar sorar' { ((Invoke-CredentialCheck @(1326, 0) $true) -eq 'OK:CORP\svc.test') -and $script:Prompted -eq 2 }
Assert-True 'deneme siniri'              { ((Invoke-CredentialCheck @(1326, 1326, 1326, 0) $true) -eq 'THROW') -and $script:Prompted -eq 3 }

# Kurulum akisi (sahte Task Scheduler): kayit basarisizsa eski gorev korunur, "tamamlandi" basilmaz
$flowDir = Join-Path $env:TEMP ('jat-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $flowDir | Out-Null
function Get-FlowLog { (@($InstallLog.Pending) + @(Get-Content -LiteralPath (Join-Path $flowDir 'install.log') -ErrorAction SilentlyContinue)) -join "`n" }
function Invoke-InstallFlow([string] $RegisterError, $Credential, [int] $LogonCode = 0, [string[]] $Answers = @()) {
    $script:Calls = @()
    $InstallLog.Path = $null; $InstallLog.Pending.Clear()
    Remove-Item -LiteralPath (Join-Path $flowDir 'install.log') -ErrorAction SilentlyContinue
    $script:FakeTasks = @([pscustomobject]@{ TaskName = 'JenkinsAgent-build-01'; TaskPath = '\'; State = 'Running'; Actions = @([pscustomobject]@{ Execute = 'powershell.exe'; Arguments = '-File C:\jenkins-agent\start-agent.ps1' }) })
    & {
        $JenkinsUrl = 'http://jenkins.example.com/'; $AgentName = 'build-01'; $InstallDir = $flowDir; $WorkDir = $flowDir
        $NonInteractive = ($Answers.Count -eq 0); $Force = $false; $ReplaceExistingTask = $false; $RunAs = $null; $RunAsCredential = $Credential
        $script:Answers = $Answers; $script:Asked = 0
        function Read-Host { $answer = $script:Answers[$script:Asked]; $script:Asked++; return $answer }
        function Write-Host { }
        function Get-LogonError { $LogonCode }
        function Get-AccountIdentity { $null }
        function Initialize-Directory { }
        function Get-JavaExe { 'C:\java\bin\java.exe' }
        function Stop-ExistingAgentProcess { $script:Calls += 'stop-java' }
        function Set-TrustStore { }
        function Save-AgentJar { }
        function Read-SecretValue { 'S3CR3T-DEGER' }
        function Write-SecretFile { }
        function Set-RestrictedAcl { }
        function Test-AgentWebSocket { @{ Ok = $true; Code = 101; Message = 'WebSocket on kontrolu basarili (101).' } }
        function New-LockedFile { }
        function Show-TaskStatus { }
        function Get-ScheduledTask { $script:FakeTasks }
        function Stop-ScheduledTask { }
        function Disable-ScheduledTask([string] $TaskPath, [string] $TaskName) { $script:Calls += "disable:$TaskName" }
        function Enable-ScheduledTask([string] $TaskPath, [string] $TaskName) { $script:Calls += "enable:$TaskName" }
        function Start-ScheduledTask([string] $TaskPath, [string] $TaskName) { $script:Calls += "start:$TaskName" }
        function Unregister-ScheduledTask([string] $TaskPath, [string] $TaskName) { $script:Calls += "unregister:$TaskName" }
        function Register-ScheduledTask {
            if ($RegisterError) { throw $RegisterError }
            $script:Calls += 'register'
        }
        try { Invoke-Install 6>$null; return 'OK' } catch { return "THROW:$($_.Exception.Message)" }
    }
}
try {
    $regFail = Invoke-InstallFlow 'The user name or password is incorrect. (HRESULT 0x8007052e)'
    Assert-True 'kayit hatasi kurulumu durdurur' { $regFail -like 'THROW:Zamanlanmis gorev kaydedilemedi*' }
    Assert-True 'kayit hatasinda tamamlandi yok'  { (Get-FlowLog) -notmatch 'tamamlandi' }
    Assert-True 'kayit hatasinda eski gorev kalir' { (-not ($script:Calls -match '^unregister')) -and ($script:Calls -contains 'enable:JenkinsAgent-build-01') -and ($script:Calls -contains 'start:JenkinsAgent-build-01') }
    $ok = Invoke-InstallFlow ''
    Assert-True 'SYSTEM kurulum tamamlanir'     { ($ok -eq 'OK') -and ((Get-FlowLog) -match 'Kurulum tamamlandi') }
    Assert-True 'install.log ozet var, secret yok' { ((Get-FlowLog) -match 'yerinde degistirilecek') -and ((Get-FlowLog) -notmatch 'S3CR3T') }
    Assert-True 'basarida eski gorev yerinde degisir' { (($script:Calls -join ',') -eq 'disable:JenkinsAgent-build-01,stop-java,register,start:JenkinsAgent-build-01') }
    $early = Invoke-InstallFlow '' $svcCred 1326
    Assert-True 'yanlis parola goreve dokunmadan durur' { ($early -like 'THROW:Gorev hesabi dogrulanamadi*') -and $script:Calls.Count -eq 0 -and ((Get-FlowLog) -notmatch 'tamamlandi') }
    # Etkilesimli: hesap (SYSTEM), kendi gorevi (evet), ozet onayina 'h'
    $declined = Invoke-InstallFlow '' $null 0 @('', '', 'h')
    Assert-True 'ozet reddedilirse degisiklik yok' { ($declined -like 'THROW:Kurulum iptal edildi*') -and $script:Calls.Count -eq 0 -and $script:Asked -eq 3 }
} finally {
    Remove-Item -LiteralPath $flowDir -Recurse -Force
    $InstallLog.Path = $null; $InstallLog.Pending.Clear()
}

# Node adi ve secret: WebSocket sonucu alindigi anda yorumlanir
function Invoke-NodeCheck([string[]] $Kinds, [bool] $Interactive, [string[]] $Answers = @(), [bool] $AgentRunning = $false) {
    $script:Kinds = $Kinds; $script:Tried = 0; $script:Answers = $Answers; $script:Asked = 0
    & {
        $NonInteractive = -not $Interactive; $Force = $false; $Secret = 'ilk'; $AgentName = $null
        function Write-Host { }
        function Read-Host { $answer = $script:Answers[$script:Asked]; $script:Asked++; return $answer }
        function ConvertTo-PlainText { 'yeni' }
        function Test-IsNodeAgentRunning { $AgentRunning }
        function Test-AgentWebSocket([string] $Url, [string] $Name, [string] $SecretText) {
            $kind = $script:Kinds[$script:Tried]; $script:Tried++
            @{ Ok = ($kind -eq 'Ok'); Code = 0; Kind = $kind; Message = "sonuc $kind" }
        }
        try { $r = Read-CheckedNodeSecret -Url 'http://j/' -Name 'build-01' -SecretPath 'C:\yok\secret.txt' -Trust @{ Mode = 'Windows' }; return "$($r.Name)|$($r.Secret)" } catch { return 'THROW' }
    }
}
Assert-True 'ws ok devam'                  { (Invoke-NodeCheck @('Ok') $false) -eq 'build-01|ilk' }
Assert-True 'NI secret yanlis hata'        { (Invoke-NodeCheck @('Secret') $false) -eq 'THROW' }
Assert-True 'NI node yok hata'             { (Invoke-NodeCheck @('Node') $false) -eq 'THROW' }
Assert-True 'secret yanlis ad ve secret tekrar sorar' { ((Invoke-NodeCheck @('Secret', 'Ok') $true @('', 'build-02', 's')) -eq 'build-02|yeni') -and $script:Tried -eq 2 }
Assert-True 'node yok tekrar sorar'        { ((Invoke-NodeCheck @('Node', 'Ok') $true @('', 'build-02', 's')) -eq 'build-02|yeni') -and $script:Tried -eq 2 }
Assert-True 'deneme siniri'                { ((Invoke-NodeCheck @('Secret', 'Secret', 'Secret', 'Ok') $true @('', 'a', 's', '', 'b', 's')) -eq 'THROW') -and $script:Tried -eq 3 }
Assert-True 'hayir: dogrulamadan devam'    { ((Invoke-NodeCheck @('Secret') $true @('h')) -eq 'build-01|ilk') -and $script:Tried -eq 1 }
Assert-True 'NI proxy uyarip devam'        { (Invoke-NodeCheck @('NotJenkins') $false) -eq 'build-01|ilk' }
Assert-True 'NI baslik silinmis uyarip devam' { (Invoke-NodeCheck @('Headers') $false) -eq 'build-01|ilk' }
Assert-True 'proxy hayir derse dur'        { (Invoke-NodeCheck @('Other') $true @('h')) -eq 'THROW' }
Assert-True 'NI 403 + calisan agent devam' { ((Invoke-NodeCheck @('Secret') $false @() $true) -eq 'build-01|ilk') -and $script:Tried -eq 1 }
Assert-True '403 + calisan agent sormaz'   { ((Invoke-NodeCheck @('Secret') $true @() $true) -eq 'build-01|ilk') -and $script:Asked -eq 0 }
Assert-True 'node yok + calisan agent hata' { (Invoke-NodeCheck @('Node') $false @() $true) -eq 'THROW' }
Assert-True 'NI gecersiz ad hata'          { $NonInteractive = $true; $AgentName = 'a b'; try { Read-AgentName 6>$null; $false } catch { $true } }

# Ana script: parse, BOM yok (irm | iex bozulur), sadece ASCII
$scriptPath = Join-Path $PSScriptRoot '..\Install-JenkinsAgent.ps1'
$scriptErrors = $null
[System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $scriptPath).ProviderPath, [ref]$null, [ref]$scriptErrors) | Out-Null
$bytes = [IO.File]::ReadAllBytes((Resolve-Path $scriptPath).ProviderPath)
Assert-True 'script parse hatasiz'    { $scriptErrors.Count -eq 0 }
Assert-True 'script BOM yok'          { -not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) }
Assert-True 'script sadece ASCII'     { @($bytes | Where-Object { $_ -gt 127 }).Count -eq 0 }

Write-Host ''
if ($script:Failed -gt 0) {
    Write-Host "$script:Failed test basarisiz." -ForegroundColor Red
    exit 1
}
Write-Host 'Tum testler gecti.' -ForegroundColor Green
