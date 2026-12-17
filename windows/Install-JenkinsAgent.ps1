<#
.SYNOPSIS
    Jenkins inbound (webSocket) agent kurulumu - Windows.

.DESCRIPTION
    Adim adim sorarak (veya parametrelerle sormadan) bir Jenkins inbound agent kurar:
      - Java (Temurin indir / klasor yolu / klasor sec), surum >= 17 kontrolu
      - agent.jar indirme
      - secret dosyasi (sadece SYSTEM, Administrators ve gorev hesabi okuyabilir)
      - start-agent.ps1 wrapper'i (ayni node icin ikinci java baslatmaz)
      - Jenkins sertifikasini Windows dogrulayamazsa: onayla sabitleme (truststore.p12) veya kontrolu kapatma
      - "JenkinsAgent-<AgentName>" zamanlanmis gorevi (acilista + dakikada bir)
      - Girdiler alindigi anda dogrulanir. Gorev, agent, sertifika ve surec degisiklikleri ozet ve onaydan sonra
        yapilir; klasor ve Java hazirligi onaydan once yapilabilir. Log: <kurulum>\install.log

    Windows PowerShell 5.1 ile calisir. Yonetici yetkisi gerekir.

.EXAMPLE
    .\Install-JenkinsAgent.ps1

.EXAMPLE
    .\Install-JenkinsAgent.ps1 -JenkinsUrl https://jenkins.example.com/ -AgentName build-01 -JavaMode Download -NonInteractive -Secret <secret>

.EXAMPLE
    .\Install-JenkinsAgent.ps1 -Uninstall -AgentName build-01
#>
[CmdletBinding()]
param(
    [string] $JenkinsUrl,
    [string] $AgentName,
    [string] $Secret,
    [string] $InstallDir,
    [string] $WorkDir,
    [string] $JavaHome,
    # Download | Path | Browse. ValidateSet yok: irm | iex altinda bos degerle hata veriyor.
    [string] $JavaMode,
    [int] $JavaVersion = 25,
    [string] $RunAs,
    [pscredential] $RunAsCredential,
    [switch] $Uninstall,
    # Soru sorma; verilmeyen degerler icin varsayilanlari kullan.
    [switch] $NonInteractive,
    # Onay sorularina (agent.jar ustune yaz, klasoru sil vb.) evet de.
    [switch] $Force,
    # Windows'un dogrulayamadigi Jenkins sertifikasini sormadan sabitle (SHA-256, hex).
    [string] $TrustedCertThumbprint,
    # Jenkins sertifikasi hic dogrulanmaz. Guvensiz, sadece son care.
    [switch] $SkipCertificateCheck,
    # -NonInteractive ile: elle eklenmis/eski Jenkins agent gorevlerini de sormadan sil.
    [switch] $ReplaceExistingTask
)

$ScriptUrl = 'https://raw.githubusercontent.com/iso-bt/Jenkins-Agent-Installer/master/windows/Install-JenkinsAgent.ps1'

$DefaultInstallDir = 'C:\jenkins-agent'
$DefaultWorkDir = 'C:\jenkins'
$MinJavaMajor = 17
$TotalSteps = 8
$TrustStoreFile = 'truststore.p12'
# Gizli degil: truststore sadece herkese acik bir sertifika icerir, keytool bos parola kabul etmez.
$TrustStorePassword = 'changeit'

$BoundArgs = @{}
if ($PSBoundParameters) {
    foreach ($key in $PSBoundParameters.Keys) { $BoundArgs[$key] = $PSBoundParameters[$key] }
}

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------------
# Yardimci fonksiyonlar (testler bunlari dot-source ederek kullanir)
# ---------------------------------------------------------------------------

# install.log: kurulum klasoru belli olana kadar satirlar bellekte bekler. Buraya secret veya parola gelmez;
# Start-Transcript kullanilmaz, Read-Host girdilerini de kaydedebilir.
$InstallLog = @{ Path = $null; Pending = New-Object Collections.Generic.List[string] }
$MaxInstallLogBytes = 10MB

function Write-InstallLog([string] $Text) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text
    if (-not $InstallLog.Path) {
        $InstallLog.Pending.Add($line)
        return
    }
    Limit-LogFile $InstallLog.Path $MaxInstallLogBytes
    try { [IO.File]::AppendAllText($InstallLog.Path, $line + "`r`n") } catch { }
}

function Open-InstallLog([string] $Path) {
    $InstallLog.Path = $Path
    $pending = @($InstallLog.Pending)
    $InstallLog.Pending.Clear()
    try { [IO.File]::AppendAllText($Path, (($pending | ForEach-Object { $_ + "`r`n" }) -join '')) } catch { }
}

function Write-Step([int] $Number, [string] $Text) {
    $line = '[{0}/{1}] {2}' -f $Number, $TotalSteps, $Text
    Write-Host ''
    Write-Host $line -ForegroundColor Cyan
    Write-InstallLog $line
}

function Write-Info([string] $Text) { Write-Host "  $Text"; Write-InstallLog "  $Text" }
function Write-Ok([string] $Text) { Write-Host "  $Text" -ForegroundColor Green; Write-InstallLog "  $Text" }
function Write-Warn([string] $Text) { Write-Host "  $Text" -ForegroundColor Yellow; Write-InstallLog "  $Text" }

function Read-Value {
    param([string] $Prompt, [string] $Default, [switch] $Required)
    if ($NonInteractive) {
        if ($Required -and -not $Default) { throw "$Prompt verilmedi (-NonInteractive modunda parametre olarak verin)." }
        return $Default
    }
    $suffix = ''
    if ($Default) { $suffix = " [$Default]" }
    while ($true) {
        $value = Read-Host "  $Prompt$suffix"
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value.Trim() }
        if ($Default -or -not $Required) { return $Default }
    }
}

function Confirm-Choice([string] $Question, [bool] $Default) {
    if ($Force) { return $true }
    if ($NonInteractive) { return $Default }
    $hint = 'e/H'
    if ($Default) { $hint = 'E/h' }
    $answer = Read-Host "  $Question [$hint]"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return ($answer.Trim() -match '^(e|evet|y|yes)$')
}

function Test-IsAdmin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-NormalizedJenkinsUrl([string] $Url) {
    $value = "$Url".Trim()
    if ($value -notmatch '^https?://[^/\s]+') {
        throw "Gecersiz Jenkins URL: '$Url' (http:// veya https:// ile baslamali)."
    }
    return $value.TrimEnd('/') + '/'
}

function Get-AgentJarUrl([string] $Url) {
    return (Get-NormalizedJenkinsUrl $Url) + 'jnlpJars/agent.jar'
}

function Test-AgentName([string] $Name) {
    # Gorev adi, dosya adi ve regex icinde kullanildigi icin sade karakterlerle sinirli.
    # -cmatch: tr-TR kulturunde -match buyuk 'I' harfini [A-Za-z] ile eslestirmiyor.
    return ($Name -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$')
}

function Test-IsUncPath([string] $Path) {
    return ("$Path".Trim().Trim('"') -like '\\*')
}

function Assert-LocalPath([string] $Path) {
    if (Test-IsUncPath $Path) { throw "Ag (UNC) yolu desteklenmiyor: $Path. Yerel bir klasor verin." }
}

function Test-IsSystemAccount([string] $Account) {
    return ((-not $Account) -or ($Account -match '^(NT AUTHORITY\\)?SYSTEM$') -or ($Account -eq 'S-1-5-18'))
}

function Get-JavaMajorVersion([string] $VersionText) {
    # openjdk version "25" 2025-09-16 / "17.0.12" / java version "1.8.0_421"
    if ($VersionText -notmatch 'version "(\d+)(?:\.(\d+))?') { return 0 }
    $major = [int] $Matches[1]
    if ($major -eq 1 -and $Matches[2]) { $major = [int] $Matches[2] }
    return $major
}

function Resolve-JavaExe([string] $Path) {
    # JAVA_HOME, bin klasoru veya java.exe yolunu kabul eder; bulunamazsa $null doner.
    $value = "$Path".Trim().Trim('"')
    if (-not $value) { return $null }
    if (Test-IsUncPath $value) { throw "Ag (UNC) yolu desteklenmiyor: $value. Java'yi yerel diske kopyalayin." }
    if ((Split-Path -Leaf $value) -ieq 'java.exe') {
        $candidates = @($value)
    } else {
        $candidates = @((Join-Path $value 'bin\java.exe'), (Join-Path $value 'java.exe'))
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return (Resolve-Path -LiteralPath $candidate).ProviderPath }
    }
    return $null
}

function Get-JavaVersionText([string] $JavaExe) {
    # java -version stderr'e yazar; 5.1'de Stop tercihinde bu bir hata kaydina donusur.
    $ErrorActionPreference = 'Continue'
    return ((& $JavaExe -version 2>&1 | ForEach-Object { "$_" }) -join "`n")
}

function Test-JavaExe([string] $JavaExe) {
    $major = Get-JavaMajorVersion (Get-JavaVersionText $JavaExe)
    if ($major -lt $MinJavaMajor) {
        throw "Java surumu $MinJavaMajor veya ustu olmali (bulunan: $major): $JavaExe"
    }
    return $major
}

function Get-TemurinUrl([int] $Version, [string] $ImageType) {
    return 'https://api.adoptium.net/v3/binary/latest/{0}/ga/windows/x64/{1}/hotspot/normal/eclipse' -f $Version, $ImageType
}

function Save-Download([string] $Url, [string] $OutFile) {
    Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing
}

# Sertifika callback'leri C# icinde: PowerShell scriptblock'u thread pool'da "no Runspace" ile patlar.
# Dogrulama sadece bu isteklerde degisir, ServicePointManager'a global callback konmaz.
$TlsHelperSource = @'
using System;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.RegularExpressions;

public class JenkinsAgentTlsProbe {
    public bool Trusted;
    public string PolicyErrors;
    // Sabitlemenin cozemeyecegi zincir hatalari (suresi gecmis, imza gecersiz vb.); yoksa "NoError".
    public string ChainProblems;
    public byte[] TopCertificate;
}

public static class JenkinsAgentTls {
    const X509ChainStatusFlags AllowedStatus = X509ChainStatusFlags.UntrustedRoot | X509ChainStatusFlags.PartialChain |
        X509ChainStatusFlags.RevocationStatusUnknown | X509ChainStatusFlags.OfflineRevocation;

    static HttpWebRequest CreateRequest(string url, RemoteCertificateValidationCallback callback) {
        HttpWebRequest request = (HttpWebRequest)WebRequest.Create(url);
        request.Timeout = 30000;
        request.KeepAlive = false;
        request.ServerCertificateValidationCallback = callback;
        return request;
    }

    public static string GetSha256(byte[] data) {
        using (SHA256 sha = SHA256.Create()) {
            return BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "");
        }
    }

    public static X509ChainStatusFlags GetChainProblems(X509Chain chain) {
        X509ChainStatusFlags problems = X509ChainStatusFlags.NoError;
        if (chain == null) return problems;
        foreach (X509ChainElement element in chain.ChainElements) {
            foreach (X509ChainStatus status in element.ChainElementStatus) {
                problems |= status.Status & ~AllowedStatus;
            }
        }
        return problems;
    }

    // Normal Windows dogrulamasi; basarisizsa zincirin en ustundeki sertifika (varsa kok) saklanir.
    public static JenkinsAgentTlsProbe Probe(string url) {
        JenkinsAgentTlsProbe result = new JenkinsAgentTlsProbe();
        HttpWebRequest request = CreateRequest(url, delegate(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) {
            result.PolicyErrors = errors.ToString();
            result.ChainProblems = GetChainProblems(chain).ToString();
            if (chain != null && chain.ChainElements.Count > 0) {
                result.TopCertificate = chain.ChainElements[chain.ChainElements.Count - 1].Certificate.RawData;
            } else if (cert != null) {
                result.TopCertificate = cert.GetRawCertData();
            }
            return errors == SslPolicyErrors.None;
        });
        request.Method = "HEAD";
        try {
            request.GetResponse().Close();
        } catch (WebException ex) {
            // HTTP hata kodu (403 vb.) TLS'in basarili oldugunu gosterir.
            if (ex.Response != null) {
                ex.Response.Close();
            } else if (result.PolicyErrors == null || result.PolicyErrors == "None") {
                throw;
            }
        }
        result.Trusted = (result.PolicyErrors == null || result.PolicyErrors == "None");
        return result;
    }

    // Ad eslesmeli, imzalar gecerli ve sabitlenen sertifika zincirde olmali; sadece "kok guvenilmiyor" hos gorulur.
    public static bool IsPinnedChainValid(X509Chain chain, SslPolicyErrors errors, string pinnedSha256) {
        if (errors == SslPolicyErrors.None) return true;
        if ((errors & ~SslPolicyErrors.RemoteCertificateChainErrors) != SslPolicyErrors.None || chain == null) return false;
        if (GetChainProblems(chain) != X509ChainStatusFlags.NoError) return false;
        foreach (X509ChainElement element in chain.ChainElements) {
            if (GetSha256(element.Certificate.RawData) == pinnedSha256) return true;
        }
        return false;
    }

    // pinnedSha256 bossa sertifika hic dogrulanmaz (kullanici acikca secti). PowerShell $null'i "" olarak gecirir.
    public static void Download(string url, string path, string pinnedSha256) {
        HttpWebRequest request = CreateRequest(url, delegate(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) {
            return String.IsNullOrEmpty(pinnedSha256) || IsPinnedChainValid(chain, errors, pinnedSha256);
        });
        using (WebResponse response = request.GetResponse())
        using (Stream input = response.GetResponseStream())
        using (FileStream output = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None)) {
            input.CopyTo(output);
        }
    }

    // WebSocket on kontrolu: durum satiri, basliklar ve govdenin ilk 1 KB'i okunur, baglanti kapatilir.
    // X-Remoting-Capability bilerek gecersiz (dummy): Jenkins ad ve secret'i kontrol eder, sonra capability'yi
    // ayristiramayip 500 doner. Upgrade ve oturum olmaz, calisan agent etkilenmez.
    // trustMode: Windows (normal dogrulama), Pinned (pinnedSha256 ile), Insecure (dogrulama yok).
    public static string ProbeWebSocket(string url, string nodeName, string secret, string trustMode, string pinnedSha256) {
        // Baslik enjeksiyonu: kontrol karakteri (CR, LF dahil) iceren deger istege yazilmaz.
        foreach (char c in nodeName + secret) {
            if (Char.IsControl(c)) throw new ArgumentException("Node adi veya secret kontrol karakteri iceremez.");
        }
        Uri uri = new Uri(url);
        using (TcpClient client = new TcpClient()) {
            IAsyncResult connect = client.BeginConnect(uri.DnsSafeHost, uri.Port, null, null);
            if (!connect.AsyncWaitHandle.WaitOne(30000)) throw new TimeoutException("Baglanti zaman asimina ugradi: " + uri.Authority);
            client.EndConnect(connect);
            client.ReceiveTimeout = 30000;
            client.SendTimeout = 30000;
            Stream stream = client.GetStream();
            if (uri.Scheme == Uri.UriSchemeHttps) {
                SslStream ssl = new SslStream(stream, false, delegate(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) {
                    if (trustMode == "Insecure") return true;
                    if (trustMode == "Pinned") return IsPinnedChainValid(chain, errors, pinnedSha256);
                    return errors == SslPolicyErrors.None;
                });
                // SecurityProtocolType ve SslProtocols degerleri ayni; script Tls12'yi acik tutuyor.
                ssl.AuthenticateAsClient(uri.DnsSafeHost, null, (SslProtocols)(int)ServicePointManager.SecurityProtocol, false);
                stream = ssl;
            }
            byte[] key = new byte[16];
            using (RandomNumberGenerator rng = RandomNumberGenerator.Create()) { rng.GetBytes(key); }
            string request = "GET " + uri.PathAndQuery + " HTTP/1.1\r\n" +
                "Host: " + uri.Authority + "\r\n" +
                "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Key: " + Convert.ToBase64String(key) + "\r\nSec-WebSocket-Version: 13\r\n" +
                "Node-Name: " + nodeName + "\r\nSecret-Key: " + secret + "\r\n" +
                "X-Remoting-Capability: dummy\r\n\r\n";
            byte[] data = Encoding.ASCII.GetBytes(request);
            stream.Write(data, 0, data.Length);
            stream.Flush();
            StringBuilder response = new StringBuilder();
            int b;
            while (response.Length < 16384 && (b = stream.ReadByte()) >= 0) {
                response.Append((char)b);
                if (response.Length >= 4 && response.ToString(response.Length - 4, 4) == "\r\n\r\n") break;
            }
            // 101 beklenmez (capability gecersiz); gelirse baglanti hemen kapanir, govde okunmaz.
            string head = response.ToString();
            if (!Regex.IsMatch(head, @"^HTTP/\d(?:\.\d)?\s+101")) {
                // Govdenin basi teshis icin okunur; Content-Length yoksa (chunked, keep-alive) toplam 3 sn'de durur.
                long remaining = 1024, length;
                Match header = Regex.Match(head, @"(?im)^Content-Length:\s*(\d+)");
                if (header.Success && long.TryParse(header.Groups[1].Value, out length)) remaining = Math.Min(length, remaining);
                DateTime deadline = DateTime.UtcNow.AddSeconds(3);
                try {
                    while (remaining-- > 0) {
                        int left = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
                        if (left <= 0) break;
                        client.ReceiveTimeout = left;
                        if ((b = stream.ReadByte()) < 0) break;
                        response.Append((char)b);
                    }
                } catch (IOException) { }
            }
            stream.Dispose();
            return response.ToString();
        }
    }
}
'@

function Initialize-TlsHelper {
    if (-not ('JenkinsAgentTls' -as [type])) { Add-Type -TypeDefinition $TlsHelperSource -IgnoreWarnings -WarningAction SilentlyContinue }
    # Add-Type bir oturumda tipi yeniden tanimlayamaz; eski surumden kalan tipte yeni metotlar yoktur.
    if (-not [JenkinsAgentTls].GetMethod('ProbeWebSocket')) {
        throw 'Bu PowerShell oturumunda scriptin eski bir surumu yuklu. Yeni bir PowerShell penceresinde tekrar calistirin.'
    }
}

function ConvertTo-Thumbprint([string] $Value) {
    # "AB:CD..", "ab cd..", "AB-CD.." -> "ABCD.."; 64 hane hex degilse $null.
    $hex = ("$Value" -replace '[\s:-]', '').ToUpperInvariant()
    if ($hex -cmatch '^[0-9A-F]{64}$') { return $hex }
    return $null
}

function Test-IsSelfIssued([string] $Subject, [string] $Issuer) {
    return ($Subject -eq $Issuer)
}

function Get-TrustStoreThumbprint([string] $Path) {
    # Okunamayan truststore yok sayilir; kurulum sertifikayi tekrar sorar.
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try {
        $certs = New-Object Security.Cryptography.X509Certificates.X509Certificate2Collection
        $certs.Import($Path, $TrustStorePassword, 'DefaultKeySet')
        return @($certs | ForEach-Object { [JenkinsAgentTls]::GetSha256($_.RawData) })
    } catch {
        return @()
    }
}

function Get-JenkinsTls([string] $Url) {
    # http'de TLS yok, Windows modu kalir.
    if ($Url -notmatch '^https://') { return $null }
    Initialize-TlsHelper
    try {
        $probe = [JenkinsAgentTls]::Probe($Url)
    } catch {
        throw "Jenkins'e baglanilamadi ($Url): $($_.Exception.GetBaseException().Message)"
    }
    if ($probe.Trusted) {
        Write-Ok 'Jenkins sertifikasi Windows tarafindan dogrulandi.'
    } else {
        Write-Warn "Jenkins sertifikasi Windows tarafindan dogrulanamadi ($($probe.PolicyErrors))."
        $proxy = Get-SystemProxy $Url
        if ($proxy) {
            Write-Warn "Sistem proxy'si kullaniliyor ($proxy). Java bu proxy'yi kullanmaz; proxy TLS'e araya giriyorsa burada gorulen sertifika agent'in gorecegi sertifikadan farkli olabilir."
        }
    }
    return $probe
}

function Get-SystemProxy([string] $Url) {
    # Hedef icin kullanilan sistem proxy'si; dogrudan baglantida $null.
    try {
        $uri = [uri] $Url
        $proxy = [Net.WebRequest]::DefaultWebProxy
        if ((-not $proxy) -or $proxy.IsBypassed($uri)) { return $null }
        $address = $proxy.GetProxy($uri)
        if ((-not $address) -or ($address -eq $uri)) { return $null }
        return $address.ToString()
    } catch {
        return $null
    }
}

function Show-Certificate([byte[]] $Data) {
    $cert = New-Object Security.Cryptography.X509Certificates.X509Certificate2(, $Data)
    Write-Info "Konu       : $($cert.Subject)"
    Write-Info "Veren      : $($cert.Issuer)"
    Write-Info ("Gecerlilik : {0:yyyy-MM-dd} - {1:yyyy-MM-dd}" -f $cert.NotBefore, $cert.NotAfter)
    Write-Info "SHA-256    : $([JenkinsAgentTls]::GetSha256($Data))"
    Write-Info "SHA-1      : $($cert.Thumbprint)"
    if (-not (Test-IsSelfIssued $cert.Subject $cert.Issuer)) {
        Write-Warn 'Kok sertifika alinamadi; sitenin kendi sertifikasi sabitlenecek. Sertifika yenilenince bu script tekrar calistirilmali.'
    }
}

function Resolve-TrustMode($Probe, [string] $TrustStorePath) {
    if ((-not $Probe) -or $Probe.Trusted) { return @{ Mode = 'Windows' } }
    if ($SkipCertificateCheck) {
        Write-Warn 'Sertifika kontrolu kapali (-SkipCertificateCheck).'
        return @{ Mode = 'Insecure' }
    }
    if ($Probe.PolicyErrors -match 'NameMismatch') {
        throw 'Sertifikadaki ad Jenkins adresiyle eslesmiyor; sabitleme bunu cozmez. Dogru adresi kullanin veya -SkipCertificateCheck verin.'
    }
    if (-not $Probe.TopCertificate) {
        throw "Sunucu sertifikasi alinamadi ($($Probe.PolicyErrors)). Sertifika kontrolu kapatilacaksa -SkipCertificateCheck verin."
    }
    $problem = $null
    if ($Probe.ChainProblems -and $Probe.ChainProblems -ne 'NoError') {
        $problem = "Sertifika zinciri gecersiz ($($Probe.ChainProblems)); sabitlenemez. Suresi gecmis veya hatali sertifikayi Jenkins tarafinda yenileyin."
    }
    $sha = [JenkinsAgentTls]::GetSha256($Probe.TopCertificate)
    $pinned = @{ Mode = 'Pinned'; Certificate = $Probe.TopCertificate }
    if ($TrustedCertThumbprint) {
        if ($problem) { throw $problem }
        $expected = ConvertTo-Thumbprint $TrustedCertThumbprint
        if (-not $expected) { throw "Gecersiz -TrustedCertThumbprint: $TrustedCertThumbprint (64 haneli SHA-256 hex)." }
        if ($expected -ne $sha) { throw "Sunucu sertifikasi -TrustedCertThumbprint ile eslesmiyor (sunucu: $sha)." }
        Write-Ok 'Sertifika -TrustedCertThumbprint ile eslesti, sabitleniyor.'
        return $pinned
    }
    if ((-not $problem) -and ((Get-TrustStoreThumbprint $TrustStorePath) -contains $sha)) {
        Write-Ok 'Ayni sertifika zaten sabitlenmis, mevcut truststore kullaniliyor.'
        return $pinned
    }
    if ($NonInteractive) {
        if ($problem) { throw "$problem Ya da -SkipCertificateCheck verin." }
        throw "Jenkins sertifikasi dogrulanamadi. $(Get-RootCaHint) Ya da -TrustedCertThumbprint $sha veya -SkipCertificateCheck verin."
    }
    Show-Certificate $Probe.TopCertificate
    if ($problem) { Write-Warn $problem }
    return (Read-TrustChoice -Pinned $pinned -CanPin (-not $problem))
}

function Get-RootCaHint { return 'Sirket kok sertifikasini (root CA) Windows sertifika deposuna yukleyip tekrar calistirin.' }

function Read-TrustChoice($Pinned, [bool] $CanPin) {
    # -Force guven sorularina kendiliginden evet demesin; Confirm-Choice $Force'u bu kapsamdan okur.
    $Force = $false
    $default = '3'
    if ($CanPin) {
        Write-Info '1) Sertifikayi sabitle (onerilen)'
        $default = '1'
    }
    Write-Info '2) Sertifika kontrolunu kapat (guvensiz)'
    Write-Info '3) Iptal'
    while ($true) {
        $choice = Read-Value 'Secim' $default
        if ($choice -eq '1' -and $CanPin) {
            if (Confirm-Choice 'Bu sertifikaya guvenilsin mi?' $false) { return $Pinned }
            break
        }
        if ($choice -eq '2') {
            Write-Warn 'UYARI: Sertifika kontrolu kapanirsa agda araya giren biri Jenkins gibi davranip secret''i ele gecirebilir ve agent''a is (kod) gonderebilir.'
            if (Confirm-Choice 'Sertifika kontrolu yine de kapatilsin mi?' $false) { return @{ Mode = 'Insecure' } }
            break
        }
        if ($choice -eq '3') { break }
        Write-Warn "Gecersiz secim: $choice"
    }
    throw "Kurulum iptal edildi. $(Get-RootCaHint)"
}

function Set-TrustStore($Trust, [string] $JavaExe, [string] $Path, $Identity) {
    # Mod tutarli kalsin: sabitleme yoksa eski truststore silinir.
    if ($Trust.Mode -ne 'Pinned') {
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Force
            Write-Info "Kullanilmayan truststore silindi: $Path"
        }
        return
    }
    if ((Get-TrustStoreThumbprint $Path) -notcontains [JenkinsAgentTls]::GetSha256($Trust.Certificate)) {
        $keytool = Join-Path (Split-Path -Parent $JavaExe) 'keytool.exe'
        if (-not (Test-Path -LiteralPath $keytool)) { throw "keytool.exe bulunamadi: $keytool" }
        $cer = Join-Path $env:TEMP ('jenkins-ca-{0}.cer' -f [guid]::NewGuid())
        try {
            [IO.File]::WriteAllBytes($cer, $Trust.Certificate)
            if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
            # keytool stderr'e yazabilir; 5.1'de Stop tercihinde bu bir hata kaydina donusur.
            $ErrorActionPreference = 'Continue'
            $output = (& $keytool -importcert -noprompt -alias jenkins-ca -file $cer -storetype PKCS12 -keystore $Path -storepass $TrustStorePassword 2>&1 | ForEach-Object { "$_" }) -join ' '
            if ($LASTEXITCODE -ne 0) { throw "truststore olusturulamadi: $output" }
        } finally {
            Remove-Item -LiteralPath $cer -Force -ErrorAction SilentlyContinue
        }
    }
    Set-RestrictedAcl -Path $Path -Identity $Identity -Rights 'Read'
    Write-Ok "Sertifika sabitlendi: $Path"
}

function Get-TrustArgument([string] $TrustMode, [string] $TrustStore, [string] $Password) {
    # -D argumanlari tek parca string olmali: PowerShell tirnaksiz -Dfoo.bar'i noktalardan boler.
    if ($TrustMode -eq 'Pinned') {
        return @{
            Java  = @(('-Djavax.net.ssl.trustStore=' + $TrustStore), '-Djavax.net.ssl.trustStoreType=PKCS12', ('-Djavax.net.ssl.trustStorePassword=' + $Password))
            Agent = @()
        }
    }
    # Kurum ici CA ile imzali Jenkins sertifikalari icin Java, Windows sertifika deposuna guvenir.
    $windows = @('-Djavax.net.ssl.trustStoreType=Windows-ROOT')
    if ($TrustMode -eq 'Insecure') { return @{ Java = $windows; Agent = @('-noCertificateCheck') } }
    return @{ Java = $windows; Agent = @() }
}

function Get-WebSocketCheckResult([string] $Response, [string] $Secret) {
    # Ham yaniti (durum satiri, basliklar, govdenin basi) yorumlar. Secret govdede yansirsa maskelenir.
    # Kind: Ok | Secret | Node | Headers | NotJenkins | Other. Secret ve Node'da ad ve secret yeniden sorulur.
    $code = 0
    if ($Response -match '^HTTP/\d(?:\.\d)?\s+(\d{3})') { $code = [int] $Matches[1] }
    $parts = "$Response" -split "`r`n`r`n", 2
    $fromJenkins = $parts[0] -match '(?im)^X-Jenkins:'
    $body = ''
    if ($parts.Count -gt 1) { $body = $parts[1] }
    if ($Secret) { $body = $body.Replace($Secret, '***') }
    $summary = (($body -replace '<[^>]*>', ' ') -replace '\s+', ' ').Trim()
    if ($summary.Length -gt 200) { $summary = $summary.Substring(0, 200) + '...' }
    if ($summary) { $summary = " Yanit: $summary" }
    $notJenkins = "Istek Jenkins'e ulasmadi: araya giren proxy (IIS, nginx, F5 vb.) ya da Jenkins URL'si sorunlu. /wsagents/ icin Upgrade ve Connection basliklari iletilmeli."
    $kind = 'Other'; $message = "Beklenmeyen yanit ($code).$summary"
    if ($code -eq 0) { $kind = 'NotJenkins'; $message = "Gecerli bir HTTP yaniti alinamadi. $notJenkins" }
    elseif ($code -eq 101) { $kind = 'Ok'; $message = 'Jenkins WebSocket baglantisini kabul etti (101); baglanti hemen kapatildi.' }
    elseif ($code -eq 400 -and $body -match 'no such agent') { $kind = 'Node'; $message = "Jenkins bu adla bir node bulamadi (400 no such agent): node adi yanlis ya da node'un launch method'u inbound degil." }
    elseif ($code -eq 400 -and $body -match 'only for use from agent\.jar') { $kind = 'Headers'; $message = "Istek basliklari Jenkins'e ulasmadi (400). Araya giren proxy Node-Name, Secret-Key ve X-Remoting-Capability basliklarini siliyor olabilir." }
    elseif ($code -eq 403) { $kind = 'Secret'; $message = "Jenkins secret'i reddetti (403). Jenkins > Nodes > <node> sayfasindaki secret'i kontrol edin." }
    elseif (-not $fromJenkins) { $kind = 'NotJenkins'; $message = "Yanit Jenkins'ten gelmedi ($code, X-Jenkins basligi yok). $notJenkins$summary" }
    elseif ($code -eq 500) { $kind = 'Ok'; $message = "Jenkins ad ve secret'i kabul etti ($code)." }
    return @{ Ok = ($kind -eq 'Ok'); Code = $code; Kind = $kind; Message = $message }
}

function Test-AgentWebSocket([string] $Url, [string] $Name, [string] $SecretText, $Trust) {
    # Gecersiz capability ile istek: Jenkins oturum acmaz, node online olmaz. Secret ekrana/loga yazilmaz.
    Initialize-TlsHelper
    $pin = ''
    if ($Trust.Mode -eq 'Pinned') { $pin = [JenkinsAgentTls]::GetSha256($Trust.Certificate) }
    try {
        $response = [JenkinsAgentTls]::ProbeWebSocket($Url + 'wsagents/', $Name, $SecretText, $Trust.Mode, $pin)
        return (Get-WebSocketCheckResult $response $SecretText)
    } catch {
        return @{ Ok = $false; Code = 0; Kind = 'Other'; Message = "WebSocket on kontrolu yapilamadi: $($_.Exception.GetBaseException().Message)" }
    }
}

function Test-IsNodeAgentRunning([string] $Name) {
    # Node bagliyken Jenkins dogru secret'a da 403 doner; bu makinede agent calisiyorsa secret dogrulanamaz.
    if (@(Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe'" | Where-Object { Test-IsNodeAgentCommandLine $_.CommandLine $Name }).Count -gt 0) { return $true }
    $task = Get-ScheduledTask -TaskPath '\' -TaskName (Get-TaskName $Name) -ErrorAction SilentlyContinue
    return ([bool] $task -and "$($task.State)" -eq 'Running')
}

function Install-Temurin([int] $Version, [string] $JavaRoot, $Identity) {
    if (-not (Test-Path -LiteralPath $JavaRoot)) {
        New-Item -ItemType Directory -Path $JavaRoot | Out-Null
        # java.exe gorev hesabiyla (cogunlukla SYSTEM) calisir, standart kullanicilar degistirememeli.
        Set-RestrictedAcl -Path $JavaRoot -Identity $Identity -Rights 'ReadAndExecute'
    }
    $zip = Join-Path $env:TEMP ('temurin-{0}.zip' -f [guid]::NewGuid())
    $extract = Join-Path $JavaRoot ('_extract-{0}' -f [guid]::NewGuid())
    try {
        $downloaded = $false
        foreach ($imageType in @('jre', 'jdk')) {
            $url = Get-TemurinUrl -Version $Version -ImageType $imageType
            try {
                Write-Info "Indiriliyor: $url"
                Save-Download $url $zip
                $downloaded = $true
                break
            } catch {
                Write-Warn "Temurin $Version $imageType indirilemedi: $($_.Exception.Message)"
            }
        }
        if (-not $downloaded) { throw "Temurin $Version indirilemedi." }

        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $extract)
        $top = @(Get-ChildItem -LiteralPath $extract -Directory)
        if ($top.Count -ne 1) { throw 'Java arsivinin yapisi beklenenden farkli.' }
        $target = Join-Path $JavaRoot $top[0].Name
        if (Test-Path -LiteralPath $target) {
            Write-Info "Bu surum zaten var, mevcut klasor kullaniliyor: $target"
        } else {
            Move-Item -LiteralPath $top[0].FullName -Destination $target
        }
        return $target
    } finally {
        Remove-Item -LiteralPath $extract -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

function Select-FolderDialog {
    # Server Core veya STA olmayan oturumlarda $null doner, cagiran yolu elle sorar.
    try {
        if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { return $null }
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = 'Java klasorunu secin (JAVA_HOME veya bin)'
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.SelectedPath }
    } catch {
        Write-Warn "Klasor secme penceresi acilamadi: $($_.Exception.Message)"
    }
    return $null
}

function Get-JavaCandidatePath([string] $Mode, [string] $JavaRoot, $Identity) {
    if ($Mode -eq 'Download') { return (Install-Temurin -Version $JavaVersion -JavaRoot $JavaRoot -Identity $Identity) }
    if ($Mode -eq 'Browse') {
        $selected = Select-FolderDialog
        if ($selected) { return $selected }
        Write-Warn 'Klasor secilmedi, yolu elle girin.'
    }
    return (Read-Value 'Java klasoru (JAVA_HOME, bin veya java.exe yolu)' '' -Required)
}

function Read-JavaMode {
    if ($JavaHome) { return 'Path' }
    if ($JavaMode) {
        if ($JavaMode -notin @('Download', 'Path', 'Browse')) { throw "Gecersiz -JavaMode: $JavaMode (Download, Path veya Browse)." }
        return $JavaMode
    }
    if ($NonInteractive) { return 'Download' }
    Write-Info "1) Temurin $JavaVersion indir (onerilen)"
    Write-Info '2) Java klasor yolunu yaz'
    Write-Info '3) Java klasorunu pencereden sec'
    $choice = Read-Value 'Secim' '1'
    switch ($choice) {
        '2' { return 'Path' }
        '3' { return 'Browse' }
        default { return 'Download' }
    }
}

function Get-JavaExe([string] $JavaRoot, $Identity) {
    $mode = Read-JavaMode
    $path = $JavaHome
    while ($true) {
        try {
            if (-not $path) { $path = Get-JavaCandidatePath -Mode $mode -JavaRoot $JavaRoot -Identity $Identity }
            $javaExe = Resolve-JavaExe $path
            if (-not $javaExe) { throw "java.exe bulunamadi: $path" }
            $major = Test-JavaExe $javaExe
            Write-Ok "Java $major bulundu: $javaExe"
            return $javaExe
        } catch {
            if ($NonInteractive -or $mode -eq 'Download') { throw }
            Write-Warn $_.Exception.Message
            $path = $null
        }
    }
}

$LogonHelperSource = @'
using System;
using System.Runtime.InteropServices;

public static class JenkinsAgentLogon {
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LogonUser(string user, string domain, IntPtr password, int logonType, int provider, out IntPtr token);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);

    // Gorevin kullandigi oturum turu (batch = 4). 0 basari, aksi halde Win32 hata kodu.
    public static int Check(string user, string domain, IntPtr password) {
        IntPtr token;
        if (!LogonUser(user, domain, password, 4, 0, out token)) return Marshal.GetLastWin32Error();
        CloseHandle(token);
        return 0;
    }
}
'@

# Hesap parolasi, node adi ve secret icin deneme siniri.
$MaxInputAttempts = 3

function Resolve-AccountName([string] $Account) {
    # ".\ad" yerel hesaptir; on eksiz ad icin Windows once yerel hesaplara, sonra domain'e bakar ve sonuc DOMAIN\ad olur.
    $name = "$Account".Trim()
    if ($name -match '^\.\\') { return $env:COMPUTERNAME + $name.Substring(1) }
    if ($name -match '[\\@]') { return $name }
    try {
        $sid = (New-Object Security.Principal.NTAccount($name)).Translate([Security.Principal.SecurityIdentifier])
        return $sid.Translate([Security.Principal.NTAccount]).Value
    } catch {
        throw "Hesap bulunamadi: '$name'. DOMAIN\kullanici ya da yerel hesap icin .\kullanici olarak yazin."
    }
}

function Get-LogonError([pscredential] $Credential) {
    # UPN (kullanici@domain) domain'siz verilir. Parola sadece LogonUser'a gider, yazilmaz.
    $user = $Credential.UserName
    $domain = $null
    if ($user -match '^([^\\]+)\\(.+)$') { $domain = $Matches[1]; $user = $Matches[2] }
    if (-not ('JenkinsAgentLogon' -as [type])) { Add-Type -TypeDefinition $LogonHelperSource }
    if ([JenkinsAgentLogon].GetMethod('Check').GetParameters()[2].ParameterType -ne [IntPtr]) {
        throw 'Bu PowerShell oturumunda scriptin eski bir surumu yuklu. Yeni bir PowerShell penceresinde tekrar calistirin.'
    }
    # Parola duz metin string'e cevrilmez; yonetilmeyen bellek is bitince sifirlanir.
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Credential.Password)
    try { return [JenkinsAgentLogon]::Check($user, $domain, $ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr) }
}

function Get-BatchRightHint {
    return "Hesabin 'Log on as a batch job' (Toplu is olarak oturum ac) hakki yok. Yerel guvenlik ilkesinde (secpol.msc) ya da Grup Ilkesi'nde bu hakki verin."
}

function Test-AccountCredential([pscredential] $Credential) {
    # Yanlis parola $false doner; parola dogru ama oturum acilamiyorsa (kilitli, devre disi vb.) hata verir.
    $code = Get-LogonError $Credential
    if ($code -eq 0) {
        Write-Ok 'Hesap parolasi dogrulandi.'
        return $true
    }
    if ($code -eq 1385) {
        Write-Warn "Parola dogru. $(Get-BatchRightHint) Gorev Zamanlayici kayitta bu hakki vermeyi dener; ilke engelliyorsa gorev calismaz."
        return $true
    }
    if ($code -eq 1326) {
        Write-Warn "Kullanici adi veya parola yanlis: $($Credential.UserName)"
        return $false
    }
    throw "Hesapla oturum acilamadi ($($Credential.UserName)): $((New-Object ComponentModel.Win32Exception($code)).Message)"
}

function Get-AccountIdentity([string] $Account) {
    if (Test-IsSystemAccount $Account) { return New-Object Security.Principal.SecurityIdentifier('S-1-5-18') }
    $name = $Account -replace '^\.\\', "$env:COMPUTERNAME\"
    $identity = New-Object Security.Principal.NTAccount($name)
    $identity.Translate([Security.Principal.SecurityIdentifier]) | Out-Null
    return $identity
}

function Set-RestrictedAcl {
    # Mirasi kapatir; sadece SYSTEM, Administrators (tam yetki) ve gorev hesabi erisebilir.
    param([string] $Path, $Identity, [string] $Rights)
    $item = Get-Item -LiteralPath $Path
    if ($item.PSIsContainer) {
        $acl = New-Object Security.AccessControl.DirectorySecurity
        $inherit = [Security.AccessControl.InheritanceFlags] 'ContainerInherit, ObjectInherit'
    } else {
        $acl = New-Object Security.AccessControl.FileSecurity
        $inherit = [Security.AccessControl.InheritanceFlags] 'None'
    }
    $acl.SetAccessRuleProtection($true, $false)
    $entries = @(
        @((New-Object Security.Principal.SecurityIdentifier('S-1-5-18')), 'FullControl'),
        @((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')), 'FullControl'),
        @($Identity, $Rights)
    )
    foreach ($entry in $entries) {
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($entry[0], $entry[1], $inherit, 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    $item.SetAccessControl($acl)
}

function ConvertTo-PlainText([securestring] $Value) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function New-LockedFile([string] $Path, $Identity, [string] $Rights) {
    # Once bos dosya + ACL, sonra icerik: icerik hic genis yetkili bir dosyada durmaz.
    # Var olan dosyanin ustune yazmak ACL'i korur.
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType File -Path $Path | Out-Null }
    Set-RestrictedAcl -Path $Path -Identity $Identity -Rights $Rights
}

function Write-SecretFile([string] $Path, [string] $Value, $Identity) {
    New-LockedFile -Path $Path -Identity $Identity -Rights 'Read'
    [IO.File]::WriteAllText($Path, $Value.Trim(), (New-Object Text.UTF8Encoding($false)))
}

function Get-AgentNamePattern([string] $Name) {
    # "-name build-01" veya "-name \"build-01\"" eslesir, "-name build-010" eslesmez.
    return ('-name\s+(["'']?){0}\1(\s|$)' -f [regex]::Escape($Name))
}

function Get-AgentProcess([string] $Name) {
    $pattern = Get-AgentNamePattern $Name
    return @(
        Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe'" |
            Where-Object { $_.CommandLine -and $_.CommandLine -match 'agent\.jar' -and $_.CommandLine -match $pattern }
    )
}

function Stop-AgentProcess([string] $Name) {
    foreach ($process in @(Get-AgentProcess $Name)) {
        Write-Info "Agent java sureci durduruluyor (PID $($process.ProcessId))"
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    }
}

function Hide-Secret([string] $CommandLine) {
    # Komut satirindaki secret'i maskeler: "-secret x" ve 64 haneli hex (eski konumsal kullanim).
    $text = $CommandLine -replace '(?i)(-secret\s+)("[^"]*"|\S+)', '$1***'
    return ($text -replace '\b[0-9a-fA-F]{64}\b', '***')
}

function Test-IsNodeAgentCommandLine([string] $CommandLine, [string] $Name) {
    # -name ile ya da eski yontemle (-jnlpUrl .../computer/<ad>/...) bu node icin baslatilmis agent.jar.
    if ("$CommandLine" -notmatch 'agent\.jar') { return $false }
    return (($CommandLine -match (Get-AgentNamePattern $Name)) -or ($CommandLine -match ('/computer/{0}/' -f [regex]::Escape($Name))))
}

function Test-IsOwnAgentCommandLine([string] $CommandLine, [string] $Name, [string] $AgentJar) {
    # Bu kurulumun agent.jar'i ve -name ile calisan surec; yeniden kurulumda sormadan durdurulur.
    return (("$CommandLine".IndexOf($AgentJar, [StringComparison]::OrdinalIgnoreCase) -ge 0) -and ($CommandLine -match (Get-AgentNamePattern $Name)))
}

function Stop-ExistingAgentProcess([string] $Name, [string] $AgentJar) {
    # Yabanci surecler (elle baslatilmis, baska klasorden) -Force ile de sormadan durdurulmaz.
    $Force = $false
    $processes = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe'" |
        Where-Object { Test-IsNodeAgentCommandLine $_.CommandLine $Name })
    foreach ($process in $processes) {
        if (Test-IsOwnAgentCommandLine $process.CommandLine $Name $AgentJar) {
            Write-Info "Agent java sureci durduruluyor (PID $($process.ProcessId))"
            Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
            continue
        }
        Write-Warn "'$Name' icin bu kurulum disinda baslatilmis bir java sureci calisiyor (PID $($process.ProcessId)):"
        Write-Warn "  $(Hide-Secret $process.CommandLine)"
        if (Confirm-Choice 'Bu surec durdurulsun mu?' $false) {
            Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
            Write-Info "Durduruldu (PID $($process.ProcessId))."
        } else {
            Write-Warn "Durdurulmadi. Ayni node icin iki agent olursa Jenkins baglantilardan birini reddeder; bu surec calistikca yeni agent baglanamayabilir (Stop-Process -Id $($process.ProcessId))."
        }
    }
}

function Limit-LogFile([string] $Path, [long] $MaxBytes) {
    # Sinir asilinca tek yedek (.1) tutulur; dosya basina en fazla yaklasik 2 x MaxBytes. Hata yazmayi engellemez.
    try {
        $file = New-Object IO.FileInfo($Path)
        if ($file.Exists -and $file.Length -gt $MaxBytes) { Move-Item -LiteralPath $Path -Destination ($Path + '.1') -Force -ErrorAction Stop }
    } catch {
        # Dosya kilitliyse bir sonraki satirda tekrar denenir.
    }
}

function ConvertTo-PsLiteral([string] $Value) {
    return "'" + $Value.Replace("'", "''") + "'"
}

function Get-TaskName([string] $Name) { return "JenkinsAgent-$Name" }

function Get-TaskArgument([string] $WrapperPath) {
    return ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $WrapperPath)
}

function Get-RelaunchArgument {
    param($Bound, [string] $ScriptPath)
    $parts = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', ('"{0}"' -f $ScriptPath))
    foreach ($key in $Bound.Keys) {
        $value = $Bound[$key]
        # Secret yeni surecin komut satirina yazilmaz, yeni pencerede tekrar sorulur.
        # Bu yuzden -NonInteractive de tasinmaz.
        if ($key -eq 'Secret') { continue }
        if ($key -eq 'NonInteractive' -and $Bound.Contains('Secret')) { continue }
        if ($value -is [System.Management.Automation.SwitchParameter]) {
            if ($value.IsPresent) { $parts += "-$key" }
            continue
        }
        # Credential komut satirindan tasinamaz, yeni pencerede tekrar sorulur.
        if ($value -is [pscredential]) { continue }
        $parts += "-$key"
        $parts += ('"{0}"' -f ([string] $value).Replace('"', '\"'))
    }
    return ($parts -join ' ')
}

$WrapperTemplate = @'
# Jenkins inbound agent baslatici. Install-JenkinsAgent.ps1 tarafindan uretildi, elle degistirmeyin.
#
# Zamanlanmis gorev bunu acilista ve dakikada bir calistirir. Bu node icin agent java.exe
# zaten calisiyorsa hicbir sey yapmadan cikar; calismiyorsa java'yi ON PLANDA calistirir,
# boylece gorev agent yasadigi surece "calisiyor" kalir. Start-Process'e cevirmeyin:
# arka planda baslayan java gorevin hemen bitmesine, bir sonraki tekrarda ayni isimle
# ikinci bir agent baslamasina yol acar; Jenkins bu durumda baglantiyi koparir ve node
# offline kalir. Gorevin MultipleInstances=IgnoreNew ayarina tek basina guvenilmez.

$ErrorActionPreference = 'Stop'

$AgentName  = __AGENT_NAME__
$JenkinsUrl = __JENKINS_URL__
$JavaExe    = __JAVA_EXE__
$AgentJar   = __AGENT_JAR__
$SecretFile = __SECRET_FILE__
$WorkDir    = __WORK_DIR__
$LogPath    = __LOG_PATH__
$JavaLogPath = __JAVA_LOG_PATH__
# Windows | Pinned (kurulumda sabitlenen sertifika, truststore) | Insecure (sertifika kontrolu yok)
$TrustMode  = __TRUST_MODE__
$TrustStore = __TRUST_STORE__
$TrustStorePassword = __TRUST_STORE_PASSWORD__

$MaxLogBytes  = 1MB
$KeepLogLines = 200
$MaxJavaLogBytes = 10MB

function Write-Log([string] $Message) {
    try {
        if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt $MaxLogBytes)) {
            $keep = @(Get-Content -LiteralPath $LogPath -Tail $KeepLogLines)
            Set-Content -LiteralPath $LogPath -Value $keep
        }
        Add-Content -LiteralPath $LogPath -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message)
    } catch {
        # Log yazilamamasi agent'in baslamasini engellememeli.
    }
}

__AGENT_FUNCTIONS__

# @() sart: tek elemanli sonuc skalere donusur ve .Count bos gelir; o zaman calisan
# agent gorulmez ve ikinci bir agent baslatilir.
$running = @(Get-AgentProcess $AgentName)

if ($running.Count -gt 1) {
    Write-Log ("WARN '{0}' icin birden fazla agent calisiyor (PID {1}); node muhtemelen offline. Hepsini durdurun, gorev tekrar baslatir." -f $AgentName, (($running | ForEach-Object { $_.ProcessId }) -join ','))
    exit 0
}
if ($running.Count -eq 1) { exit 0 }

if (-not (Test-Path -LiteralPath $JavaExe)) {
    Write-Log "ERROR java bulunamadi: $JavaExe"
    exit 1
}

function Add-JavaLog([string] $Line) {
    # Her satirda boyut kontrolu: agent uzun sure calissa da log sinirli kalir.
    Limit-LogFile $JavaLogPath $MaxJavaLogBytes
    try { [IO.File]::AppendAllText($JavaLogPath, $Line + "`r`n") } catch { }
}

Write-Log ("START '{0}' icin agent calismiyor, baslatiliyor: {1} (java ciktisi: {2})" -f $AgentName, $JavaExe, $JavaLogPath)

$trust = Get-TrustArgument $TrustMode $TrustStore $TrustStorePassword
if ($TrustMode -eq 'Insecure') {
    Write-Log ("WARN '{0}' sertifika kontrolu kapali (-noCertificateCheck); agda araya giren biri secret'i ele gecirebilir." -f $AgentName)
}

$javaArgs = @($trust.Java) + @(
    '-jar', $AgentJar,
    '-url', $JenkinsUrl,
    '-secret', ('@' + $SecretFile),
    '-name', $AgentName,
    '-webSocket',
    '-workDir', $WorkDir
) + @($trust.Agent)

$ErrorActionPreference = 'Continue'
# Boru java'yi on planda tutar; stderr satirlari "$_" ile duz metne cevrilir.
& $JavaExe @javaArgs 2>&1 | ForEach-Object { Add-JavaLog "$_" }
$code = $LASTEXITCODE

Write-Log ("EXIT '{0}' java cikis kodu {1}" -f $AgentName, $code)
if ($code -ne 0 -and $TrustMode -eq 'Pinned') {
    Write-Log ("WARN '{0}' sabitlenen sertifika kullaniliyor; remoting logunda PKIX hatasi varsa Jenkins sertifikasi degismistir, Install-JenkinsAgent.ps1'i tekrar calistirin." -f $AgentName)
}
exit $code
'@

function New-WrapperScript {
    param([string] $AgentName, [string] $JenkinsUrl, [string] $JavaExe, [string] $InstallDir, [string] $WorkDir, [string] $TrustMode = 'Windows')
    $functions = @('Get-AgentNamePattern', 'Get-AgentProcess', 'Get-TrustArgument', 'Limit-LogFile') | ForEach-Object {
        "function $_ {`r`n" + (Get-Item "function:$_").ScriptBlock.ToString().Trim() + "`r`n}"
    }
    $values = @{
        '__AGENT_NAME__'  = $AgentName
        '__JENKINS_URL__' = $JenkinsUrl
        '__JAVA_EXE__'    = $JavaExe
        '__AGENT_JAR__'   = (Join-Path $InstallDir 'agent.jar')
        '__SECRET_FILE__' = (Join-Path $InstallDir 'secret.txt')
        '__WORK_DIR__'    = $WorkDir
        '__LOG_PATH__'    = (Join-Path $InstallDir 'agent.log')
        '__JAVA_LOG_PATH__' = (Join-Path $InstallDir 'agent-java.log')
        '__TRUST_MODE__'  = $TrustMode
        '__TRUST_STORE__' = (Join-Path $InstallDir $TrustStoreFile)
        '__TRUST_STORE_PASSWORD__' = $TrustStorePassword
    }
    $text = $WrapperTemplate.Replace('__AGENT_FUNCTIONS__', ($functions -join "`r`n`r`n"))
    foreach ($key in $values.Keys) { $text = $text.Replace($key, (ConvertTo-PsLiteral $values[$key])) }
    return $text
}

function Remove-AgentTask([string] $TaskName) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) { return }
    Write-Info "Mevcut gorev kaldiriliyor: $TaskName"
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
}

function Test-IsJenkinsTask($Task) {
    $text = $Task.TaskName + ' ' + ((@($Task.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ')
    return ($text -match 'agent\.jar|jenkins|start-agent')
}

function Get-TaskCommandText($Task) {
    return (Hide-Secret ((@($Task.Actions) | ForEach-Object { ("$($_.Execute) $($_.Arguments)").Trim() }) -join ' ; '))
}

function Test-IsOwnTask($Task, [string] $TaskName) {
    return (($Task.TaskPath -eq '\') -and ($Task.TaskName -eq $TaskName))
}

function Restore-ReplacedTask($Tasks) {
    # Yeni gorev kaydedilemedi: devre disi birakilan eski gorevler geri acilir ve baslatilir.
    foreach ($task in @($Tasks)) {
        if ("$($task.State)" -eq 'Disabled') { continue }
        Write-Warn "Eski gorev geri aciliyor: $($task.TaskPath)$($task.TaskName)"
        try {
            Enable-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction Stop | Out-Null
            Start-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction Stop
        } catch {
            Write-Warn "Eski gorev geri acilamadi, Gorev Zamanlayici'dan elle etkinlestirin: $($_.Exception.Message)"
        }
    }
}

function Remove-ReplacedTask($Tasks, [string] $TaskName) {
    # Yeni gorev kaydedildikten sonra cagrilir. Kendi gorevi Register -Force ile yerinde degisti.
    foreach ($task in @($Tasks)) {
        if (Test-IsOwnTask $task $TaskName) { continue }
        Write-Info "Eski gorev kaldiriliyor: $($task.TaskPath)$($task.TaskName)"
        try {
            Unregister-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -Confirm:$false -ErrorAction Stop
        } catch {
            Write-Warn "Eski gorev kaldirilamadi, devre disi kaldi: $($_.Exception.Message)"
        }
    }
}

function Resolve-ExistingAgentTask([string] $TaskName, [string] $Name) {
    # Kendi gorevi ve komutundan bu node'a ait oldugu anlasilan gorevler degistirilebilir; diger Jenkins
    # gorevleri sadece etkilesimli modda tek tek sorulur, etkilesimsiz modda hic dokunulmaz.
    # Bu scriptin baska node'lar icin kurdugu JenkinsAgent-* gorevleri listelenmez.
    # Sadece karar verir, hicbir seyi degistirmez; degistirilecek gorevleri doner.
    $replaceOwn = [bool] $Force
    $Force = $false
    $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        $isOwn = ($_.TaskPath -eq '\') -and ($_.TaskName -eq $TaskName)
        $isOtherNode = ($_.TaskPath -eq '\') -and ($_.TaskName -like 'JenkinsAgent-*') -and -not $isOwn
        $isOwn -or ((-not $isOtherNode) -and (Test-IsJenkinsTask $_))
    })
    $replaced = @()
    foreach ($task in $tasks) {
        $isOwn = Test-IsOwnTask $task $TaskName
        $command = (@($task.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' '
        $isNodeTask = Test-IsNodeAgentCommandLine $command $Name
        Write-Info ("Mevcut gorev: {0}{1}  Durum: {2}" -f $task.TaskPath, $task.TaskName, $task.State)
        Write-Info "  Komut: $(Get-TaskCommandText $task)"
        if ($isOwn) {
            $replace = $replaceOwn -or (Confirm-Choice 'Bu gorev silinsin ve yenisi eklensin mi?' $true)
        } elseif ($isNodeTask) {
            $replace = $ReplaceExistingTask -or (Confirm-Choice "Bu gorev '$Name' icin agent baslatiyor. Silinsin ve yerine bu kurulumun gorevi eklensin mi?" $false)
        } else {
            $replace = Confirm-Choice "Bu gorevin '$Name' ile ilgisi dogrulanamadi. Yine de silinsin mi?" $false
        }
        if (-not $replace) {
            if ($isOwn) { throw "Mevcut '$TaskName' gorevi korunuyor; ayni adla yeni gorev eklenemedigi icin kurulum durduruldu." }
            Write-Warn "Gorev birakildi: $($task.TaskPath)$($task.TaskName). Ayni node icin agent baslatiyorsa Jenkins baglantilardan birini reddeder."
            continue
        }
        $replaced += $task
    }
    return $replaced
}

function Disable-ReplacedTask($Tasks) {
    # Eski gorev silinmez, devre disi kalir: yeni gorev kaydedilemezse geri acilir. Once devre disi,
    # sonra durdurma: dakikalik tetikleyici durdurulan agent'i yeniden baslatmasin.
    $done = @()
    $completed = $false
    try {
        foreach ($task in @($Tasks)) {
            Write-Info "Gorev durduruluyor; yeni gorev kaydedilince kaldirilacak: $($task.TaskPath)$($task.TaskName)"
            Disable-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction Stop | Out-Null
            $done += $task
            Stop-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction SilentlyContinue
        }
        $completed = $true
    } finally {
        if (-not $completed) { Restore-ReplacedTask $done }
    }
}

function Register-AgentTask {
    param([string] $TaskName, [string] $WrapperPath, [string] $InstallDir, [string] $Account, [pscredential] $Credential)
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (Get-TaskArgument $WrapperPath) -WorkingDirectory $InstallDir
    # RepetitionDuration verilmeyince tekrar suresiz olur (5.1 dahil).
    $triggers = @(
        (New-ScheduledTaskTrigger -AtStartup),
        (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1))
    )
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
        -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    # -Force ayni adli eski gorevi yerinde degistirir; kayit basarisizsa eski gorev oldugu gibi kalir.
    # -ErrorAction Stop sart: ScheduledTasks modulu cagiranin $ErrorActionPreference degerini gormez.
    $common = @{ TaskName = $TaskName; Action = $action; Trigger = $triggers; Settings = $settings; Description = 'Jenkins inbound agent'; Force = $true; ErrorAction = 'Stop' }
    try {
        if (Test-IsSystemAccount $Account) {
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            Register-ScheduledTask @common -Principal $principal | Out-Null
        } else {
            $password = $Credential.GetNetworkCredential().Password
            Register-ScheduledTask @common -User $Credential.UserName -Password $password -RunLevel Highest | Out-Null
        }
    } catch {
        throw "Zamanlanmis gorev kaydedilemedi: $($_.Exception.Message) $(Get-TaskErrorHint ("$($_.FullyQualifiedErrorId) $($_.Exception.Message)"))"
    }
}

function Get-TaskErrorHint([string] $Text) {
    if ($Text -match '0x8007052e') { return 'Gorev hesabinin kullanici adi veya parolasi yanlis; scripti dogru parolayla tekrar calistirin.' }
    if ($Text -match '0x80070569') { return (Get-BatchRightHint) }
    return 'Gorev hesabini ve Gorev Zamanlayici hizmetini kontrol edip scripti tekrar calistirin.'
}

# ---------------------------------------------------------------------------
# Kurulum adimlari
# ---------------------------------------------------------------------------

function Read-AgentName([string] $Default = $env:COMPUTERNAME) {
    $name = $AgentName
    for ($attempt = 1; ; $attempt++) {
        if (-not $name) { $name = Read-Value 'Agent (node) adi' $Default -Required }
        if (Test-AgentName $name) { return $name }
        $message = "Gecersiz agent adi: '$name' (harf, rakam, nokta, tire, alt cizgi)."
        if ($NonInteractive -or $attempt -ge $MaxInputAttempts) { throw $message }
        Write-Warn $message
        $name = $null
    }
}

function Read-RunAsCredential {
    # Parola gorev silinmeden ve agent durdurulmadan once, burada dogrulanir.
    $credential = $RunAsCredential
    if ($credential) {
        if (Test-IsSystemAccount $credential.UserName) { return $credential }
        $account = $credential.UserName
    } else {
        $account = $RunAs
        if (-not $account) { $account = Read-Value 'Gorevin calisacagi hesap (SYSTEM, DOMAIN\kullanici veya .\kullanici)' 'SYSTEM' }
        if (Test-IsSystemAccount $account) { return $null }
        if ($NonInteractive) { throw "-RunAs $account icin -RunAsCredential verilmeli." }
    }
    for ($attempt = 1; ; $attempt++) {
        $account = Resolve-AccountName $account
        $kind = 'domain hesabi'
        if ($account -like "$env:COMPUTERNAME\*") { $kind = 'yerel hesap' }
        Write-Info "Hesap: $account ($kind)"
        if (-not $credential) {
            $credential = Get-Credential -UserName $account -Message 'Zamanlanmis gorev hesabinin parolasi'
            if (-not $credential) { throw 'Parola girilmedi, kurulum iptal edildi.' }
            # Pencerede ad degistirilmis olabilir.
            $account = Resolve-AccountName $credential.UserName
        }
        $credential = New-Object pscredential($account, $credential.Password)
        if (Test-AccountCredential $credential) { return $credential }
        if ($NonInteractive -or $attempt -ge $MaxInputAttempts) {
            throw "Gorev hesabi dogrulanamadi ($account): kullanici adi veya parola yanlis. Hicbir gorev ya da agent degistirilmedi."
        }
        $credential = $null
    }
}

function Read-SecretValue([string] $SecretPath, [switch] $AskNew) {
    # -AskNew: Jenkins secret'i reddetti; parametre ve mevcut dosya yerine yenisi sorulur.
    if ($Secret -and -not $AskNew) { return $Secret }
    if ((-not $AskNew) -and (Test-Path -LiteralPath $SecretPath) -and (Confirm-Choice 'Mevcut secret dosyasi kullanilsin mi?' $true)) { return $null }
    if ($NonInteractive) { throw '-Secret verilmedi ve mevcut secret dosyasi yok.' }
    Write-Info 'Secret, Jenkins > Nodes > <agent> sayfasindaki komutta yer alir.'
    while ($true) {
        $plain = ConvertTo-PlainText (Read-Host '  Secret' -AsSecureString)
        if (-not [string]::IsNullOrWhiteSpace($plain)) { return $plain }
    }
}

function Read-CheckedNodeSecret([string] $Url, [string] $Name, [string] $SecretPath, $Trust) {
    # Secret alininca WebSocket on kontrolu yapilir. Secret yanlis (403) ya da node yoksa ad ve secret
    # tekrar sorulur; proxy kaynakli hatalar kurulumu durdurmaz. Donus: @{ Name; Secret } (Secret $null: mevcut dosya).
    $askNew = $false
    for ($attempt = 1; ; $attempt++) {
        $secretValue = Read-SecretValue $SecretPath -AskNew:$askNew
        $secretText = $secretValue
        if (-not $secretText) { $secretText = [IO.File]::ReadAllText($SecretPath).Trim() }
        $result = Test-AgentWebSocket -Url $Url -Name $Name -SecretText $secretText -Trust $Trust
        $value = @{ Name = $Name; Secret = $secretValue }
        if ($result.Ok) {
            Write-Ok $result.Message
            return $value
        }
        if ($result.Kind -notin 'Secret', 'Node') {
            Write-Warn "UYARI: $($result.Message)"
            if (-not (Confirm-Choice 'Yine de devam edilsin mi?' $true)) { throw 'Kurulum iptal edildi. Hicbir gorev ya da agent degistirilmedi.' }
            return $value
        }
        if ($result.Kind -eq 'Secret' -and (Test-IsNodeAgentRunning $Name)) {
            Write-Warn "Jenkins 403 dondu ama bu node'un agent'i bu makinede calisiyor; agent su an bagli olabilir, secret bu durumda dogrulanamaz. Kurulum devam ediyor."
            return $value
        }
        Write-Warn $result.Message
        if ($NonInteractive -or $attempt -ge $MaxInputAttempts) {
            throw "$($result.Message) Hicbir gorev ya da agent degistirilmedi."
        }
        if (-not (Confirm-Choice 'Node adi ve secret yeniden girilsin mi? (Hayir: yine de devam et)' $true)) {
            Write-Warn 'Secret dogrulanamadan devam ediliyor.'
            return $value
        }
        $AgentName = $null
        $Name = Read-AgentName $Name
        $askNew = $true
    }
}

function Initialize-Directory([string] $Path, $Identity) {
    # Klasorun yetkileri sadece bu script olusturduysa kisitlanir; var olan bir klasorun
    # yetkilerine dokunulmaz, onun yerine icine yazilan dosyalar tek tek kisitlanir.
    if (Test-Path -LiteralPath $Path) { return }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    Set-RestrictedAcl -Path $Path -Identity $Identity -Rights 'Modify'
}

function Save-AgentJar([string] $Url, [string] $Path, $Identity, $Trust, [bool] $Update) {
    New-LockedFile -Path $Path -Identity $Identity -Rights 'ReadAndExecute'
    if (-not $Update) {
        Write-Info 'Mevcut agent.jar kullaniliyor.'
        return
    }
    Write-Info "Indiriliyor: $Url"
    try {
        if ($Trust.Mode -eq 'Pinned') {
            [JenkinsAgentTls]::Download($Url, $Path, [JenkinsAgentTls]::GetSha256($Trust.Certificate))
        } elseif ($Trust.Mode -eq 'Insecure') {
            [JenkinsAgentTls]::Download($Url, $Path, '')
        } else {
            Save-Download $Url $Path
        }
    } catch [IO.IOException] {
        # Farkli adla veya eski yontemle (-jnlpUrl) baslatilmis bir agent jar'i tutuyor olabilir.
        $holders = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe'" |
            Where-Object { $_.CommandLine -match 'agent\.jar' } | ForEach-Object { $_.ProcessId })
        throw ("agent.jar kullanimda, guncellenemedi. agent.jar calistiran java surecleri: PID {0}. Bunlari durdurup (Stop-Process -Id <PID>) tekrar deneyin." -f ($holders -join ', '))
    }
    Write-Ok 'agent.jar indirildi.'
}

function Show-TaskStatus([string] $TaskName, [string] $Name) {
    Start-Sleep -Seconds 5
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    $info = $task | Get-ScheduledTaskInfo -ErrorAction Stop
    Write-Info ("Gorev: {0}  Durum: {1}  Son sonuc: 0x{2:X}" -f $TaskName, $task.State, $info.LastTaskResult)
    $count = @(Get-AgentProcess $Name).Count
    if ($count -eq 1) { Write-Ok 'Agent java sureci calisiyor.' } else { Write-Warn "Calisan agent java sureci sayisi: $count" }
}

function Read-JenkinsUrl {
    # Adres alininca erisim ve sertifika kontrol edilir; hata varsa tekrar sorulur.
    $url = $JenkinsUrl
    for ($attempt = 1; ; $attempt++) {
        if (-not $url) { $url = Read-Value 'Jenkins URL (ornek: https://jenkins.example.com/)' '' -Required }
        try {
            $url = Get-NormalizedJenkinsUrl $url
            return @{ Url = $url; Tls = (Get-JenkinsTls $url) }
        } catch {
            if ($NonInteractive -or $attempt -ge $MaxInputAttempts) { throw }
            Write-Warn $_.Exception.Message
            $url = $null
        }
    }
}

function Confirm-InstallPlan {
    param($Plan)
    # Gorev, agent, sertifika ve surec degisikliklerinden once tek onay (klasor ve Java hazirligi daha once
    # yapilmis olabilir). -NonInteractive ve -Force sormadan devam eder.
    Write-Info "Jenkins      : $($Plan.Url)"
    Write-Info "Agent        : $($Plan.Name)"
    Write-Info "Klasorler    : $($Plan.InstallPath) (workDir: $($Plan.WorkPath))"
    Write-Info "Hesap        : $($Plan.Account)"
    Write-Info "Java         : $($Plan.JavaExe)"
    $trustText = 'Windows sertifika deposu'
    if ($Plan.TrustMode -eq 'Pinned') { $trustText = "sabitlenmis sertifika ($TrustStoreFile yazilir)" }
    if ($Plan.TrustMode -eq 'Insecure') { $trustText = 'KONTROL KAPALI (guvensiz)' }
    Write-Info "Sertifika    : $trustText"
    $jarText = 'mevcut dosya kullanilacak'
    if ($Plan.UpdateJar) { $jarText = 'indirilecek' }
    Write-Info "agent.jar    : $jarText"
    $secretText = 'mevcut dosya kullanilacak'
    if ($Plan.NewSecret) { $secretText = 'yeni secret yazilacak' }
    Write-Info "Secret       : $secretText"
    $own = @($Plan.ReplacedTasks | Where-Object { Test-IsOwnTask $_ $Plan.TaskName })
    if ($own.Count -gt 0) { Write-Info "Gorev        : $($Plan.TaskName) yerinde degistirilecek" } else { Write-Info "Gorev        : $($Plan.TaskName) eklenecek" }
    foreach ($task in @($Plan.ReplacedTasks | Where-Object { -not (Test-IsOwnTask $_ $Plan.TaskName) })) {
        Write-Info "Kaldirilacak : $($task.TaskPath)$($task.TaskName)"
    }
    Write-Info "Bu node icin calisan agent java sureci varsa durdurulacak."
    if (-not (Confirm-Choice 'Bu degisiklikler yapilsin mi?' $true)) { throw 'Kurulum iptal edildi. Hicbir gorev ya da agent degistirilmedi.' }
}

function Invoke-Install {
    Write-Step 1 'Jenkins adresi'
    $target = Read-JenkinsUrl
    $url = $target.Url

    Write-Step 2 'Agent adi'
    $name = Read-AgentName

    Write-Step 3 'Klasorler'
    $installPath = $InstallDir
    if (-not $installPath) { $installPath = Read-Value 'Kurulum klasoru' $DefaultInstallDir -Required }
    $workPath = $WorkDir
    if (-not $workPath) { $workPath = Read-Value 'Calisma klasoru (workDir)' $DefaultWorkDir -Required }
    Assert-LocalPath $installPath
    Assert-LocalPath $workPath
    # Sertifika karari burada: mevcut truststore'u gormek icin kurulum klasoru gerekli.
    $trustStorePath = Join-Path $installPath $TrustStoreFile
    $trust = Resolve-TrustMode -Probe $target.Tls -TrustStorePath $trustStorePath

    Write-Step 4 'Gorev hesabi'
    $credential = Read-RunAsCredential
    $account = 'SYSTEM'
    if ($credential) { $account = $credential.UserName }
    $identity = Get-AccountIdentity $account
    # Klasorler ve Java onaydan once hazirlanir; tekrar calistirmada mevcut olanlar kullanilir.
    Initialize-Directory -Path $installPath -Identity $identity
    Initialize-Directory -Path $workPath -Identity $identity
    Open-InstallLog (Join-Path $installPath 'install.log')
    Write-Ok "Hesap: $account"

    Write-Step 5 'Java'
    $javaExe = Get-JavaExe -JavaRoot (Join-Path $installPath 'java') -Identity $identity

    Write-Step 6 'Secret ve Jenkins baglanti kontrolu'
    $secretPath = Join-Path $installPath 'secret.txt'
    $node = Read-CheckedNodeSecret -Url $url -Name $name -SecretPath $secretPath -Trust $trust
    $name = $node.Name

    Write-Step 7 'Ozet'
    $taskName = Get-TaskName $name
    $agentJar = Join-Path $installPath 'agent.jar'
    $replacedTasks = @(Resolve-ExistingAgentTask -TaskName $taskName -Name $name)
    $updateJar = (-not (Test-Path -LiteralPath $agentJar)) -or (Confirm-Choice 'agent.jar zaten var, guncellensin mi?' $true)
    Confirm-InstallPlan @{ Url = $url; Name = $name; InstallPath = $installPath; WorkPath = $workPath; Account = $account; JavaExe = $javaExe
        TrustMode = $trust.Mode; UpdateJar = $updateJar; NewSecret = [bool] $node.Secret; TaskName = $taskName; ReplacedTasks = $replacedTasks }

    Write-Step 8 'Kurulum'
    # Calisan agent agent.jar'i kilitler; eski gorev ve java jar guncellenmeden once durdurulur. Eski
    # ayarlarla calisan java kalirsa wrapper yenisini de baslatmaz. Eski gorev silinmez, devre disi kalir:
    # yeni gorev kaydedilemezse geri acilip baslatilir.
    Disable-ReplacedTask $replacedTasks
    # catch yerine finally: Ctrl+C'de de eski gorevler geri acilir.
    $registered = $false
    try {
        Stop-ExistingAgentProcess -Name $name -AgentJar $agentJar
        Set-TrustStore -Trust $trust -JavaExe $javaExe -Path $trustStorePath -Identity $identity
        Save-AgentJar -Url (Get-AgentJarUrl $url) -Path $agentJar -Identity $identity -Trust $trust -Update $updateJar
        if ($node.Secret) {
            Write-SecretFile -Path $secretPath -Value $node.Secret -Identity $identity
        } else {
            # Hesap degismis olabilir, mevcut dosyanin yetkileri de guncellenir.
            Set-RestrictedAcl -Path $secretPath -Identity $identity -Rights 'Read'
        }
        Write-Ok "Secret dosyasi: $secretPath"
        $wrapperPath = Join-Path $installPath 'start-agent.ps1'
        $wrapper = New-WrapperScript -AgentName $name -JenkinsUrl $url -JavaExe $javaExe -InstallDir $installPath -WorkDir $workPath -TrustMode $trust.Mode
        New-LockedFile -Path $wrapperPath -Identity $identity -Rights 'ReadAndExecute'
        [IO.File]::WriteAllText($wrapperPath, $wrapper, (New-Object Text.UTF8Encoding($true)))
        Register-AgentTask -TaskName $taskName -WrapperPath $wrapperPath -InstallDir $installPath -Account $account -Credential $credential
        $registered = $true
    } finally {
        if (-not $registered) { Restore-ReplacedTask $replacedTasks }
    }
    Remove-ReplacedTask $replacedTasks $taskName
    try {
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
    } catch {
        throw "Gorev kaydedildi ama baslatilamadi: $($_.Exception.Message) Gorev Zamanlayici'da '$taskName' gorevini ve agent.log dosyasini kontrol edin."
    }
    Show-TaskStatus -TaskName $taskName -Name $name

    Write-Host ''
    Write-Ok 'Kurulum tamamlandi.'
    Write-Info "Kurulum logu : $(Join-Path $installPath 'install.log')"
    Write-Info "Wrapper logu : $(Join-Path $installPath 'agent.log')"
    Write-Info "Java ciktisi : $(Join-Path $installPath 'agent-java.log')"
    Write-Info "Remoting logu: $(Join-Path $workPath 'remoting\logs')"
}

function Invoke-Uninstall {
    $name = Read-AgentName
    $installPath = $InstallDir
    if (-not $installPath) { $installPath = Read-Value 'Kurulum klasoru' $DefaultInstallDir -Required }
    Remove-AgentTask (Get-TaskName $name)
    Stop-AgentProcess $name
    if ((Test-Path -LiteralPath $installPath) -and (Confirm-Choice "$installPath silinsin mi?" $false)) {
        Remove-Item -LiteralPath $installPath -Recurse -Force
        Write-Info "$installPath silindi."
    }
    Write-Ok "Agent '$name' kaldirildi. Calisma klasoru (workDir) silinmedi."
}

function Restart-Elevated {
    $path = $PSCommandPath
    if (-not $path) {
        # irm | iex ile calisiyor: dosya yok, kendini indirip yonetici olarak ac.
        # Sabit isimli dosya yerine her seferinde yeni, rastgele isimli bir klasor kullanilir.
        $folder = Join-Path $env:TEMP ('jenkins-agent-' + [IO.Path]::GetRandomFileName())
        $path = Join-Path $folder 'Install-JenkinsAgent.ps1'
        try {
            New-Item -ItemType Directory -Path $folder | Out-Null
            Save-Download $ScriptUrl $path
        } catch {
            Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
            throw "Yonetici yetkisi gerekiyor. PowerShell'i 'Yonetici olarak calistir' ile acip komutu tekrar calistirin."
        }
    }
    Write-Warn 'Yonetici yetkisi gerekiyor, script yonetici olarak yeni pencerede aciliyor...'
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList (Get-RelaunchArgument -Bound $BoundArgs -ScriptPath $path)
}

function Main {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    if (-not (Test-IsAdmin)) {
        Restart-Elevated
        return
    }
    if ($Uninstall) { Invoke-Uninstall } else { Invoke-Install }
}

# Testler dot-source ettiginde (". .\Install-JenkinsAgent.ps1") calismaz; -File, & ve irm | iex ile calisir.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        Main
    } catch {
        Write-Host ''
        Write-Host ("HATA: {0}" -f $_.Exception.Message) -ForegroundColor Red
        Write-InstallLog ("HATA: {0}" -f $_.Exception.Message)
        # iex altinda exit kullanicinin penceresini kapatir.
        if ($PSCommandPath) { exit 1 }
    }
}
