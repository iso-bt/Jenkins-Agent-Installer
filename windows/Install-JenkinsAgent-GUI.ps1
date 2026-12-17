<#
.SYNOPSIS
    Jenkins inbound (webSocket) agent kurulumu - Windows, form arayuzu.

.DESCRIPTION
    Install-JenkinsAgent.ps1 ile ayni kurulumu bir pencereden yapar: ayni klasorler (C:\jenkins-agent,
    workDir C:\jenkins), ayni "JenkinsAgent-<node>" gorevi, ayni start-agent.ps1, truststore.p12 ve
    secret.txt. Iki script birbirinin kurulumunu gunceller.

    Kur dugmesi URL/sertifika, hesap ve WebSocket testleri gectikten sonra acilir. Testler ve kurulum
    arka planda (ayri runspace) calisir, pencere donmaz. Log alttaki kutuda ve %TEMP%\install-gui.log
    dosyasindadir; kurulumdan sonra kurulum klasorune de kopyalanir. Secret ve parola loga yazilmaz.

    Windows PowerShell 5.1, yonetici yetkisi ve STA gerekir; eksikse script kendini uygun sekilde yeniden acar.

.EXAMPLE
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; irm https://raw.githubusercontent.com/iso-bt/Jenkins-Agent-Installer/master/windows/Install-JenkinsAgent-GUI.ps1 | iex

.EXAMPLE
    . .\Install-JenkinsAgent-GUI.ps1 -LoadOnly    # formu acmadan sadece fonksiyonlari yukler (testler)
#>
[CmdletBinding()]
param(
    [switch] $LoadOnly
)

$ScriptUrl = 'https://raw.githubusercontent.com/iso-bt/Jenkins-Agent-Installer/master/windows/Install-JenkinsAgent-GUI.ps1'

$DefaultInstallDir = 'C:\jenkins-agent'
$DefaultWorkDir = 'C:\jenkins'
$MinJavaMajor = 17
$JavaVersion = 25
$TrustStoreFile = 'truststore.p12'
# Gizli degil: truststore sadece herkese acik bir sertifika icerir, keytool bos parola kabul etmez.
$TrustStorePassword = 'changeit'

# Arka plan isleri log satirlarini bu kuyruga yazar; form zamanlayicisi kutuya ve dosyaya aktarir.
$GuiSync = [hashtable]::Synchronized(@{ Queue = New-Object 'Collections.Concurrent.ConcurrentQueue[string]' })

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------------
# Log
# ---------------------------------------------------------------------------

function Write-GuiLog([string] $Text) {
    $GuiSync.Queue.Enqueue(('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text))
}

function Write-Info([string] $Text) { Write-GuiLog $Text }
function Write-Ok([string] $Text) { Write-GuiLog "OK     $Text" }
function Write-Warn([string] $Text) { Write-GuiLog "UYARI  $Text" }

# ---------------------------------------------------------------------------
# Install-JenkinsAgent.ps1 ile ayni yardimcilar (kopya; davranis ayni kalmali)
# ---------------------------------------------------------------------------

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

# Konsol scriptindeki JenkinsAgentTls ile ayni mantik; tip adlari farkli, ayni oturumda ikisi de yuklenebilsin.
# Sertifika callback'leri C# icinde: PowerShell scriptblock'u thread pool'da "no Runspace" ile patlar.
$GuiHelperSource = @'
using System;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.RegularExpressions;

public class JenkinsAgentGuiTlsProbe {
    public bool Trusted;
    public string PolicyErrors;
    public string ChainProblems;
    public byte[] TopCertificate;
}

public static class JenkinsAgentGuiTls {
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

    public static JenkinsAgentGuiTlsProbe Probe(string url) {
        JenkinsAgentGuiTlsProbe result = new JenkinsAgentGuiTlsProbe();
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
            if (ex.Response != null) {
                ex.Response.Close();
            } else if (result.PolicyErrors == null || result.PolicyErrors == "None") {
                throw;
            }
        }
        result.Trusted = (result.PolicyErrors == null || result.PolicyErrors == "None");
        return result;
    }

    public static bool IsPinnedChainValid(X509Chain chain, SslPolicyErrors errors, string pinnedSha256) {
        if (errors == SslPolicyErrors.None) return true;
        if ((errors & ~SslPolicyErrors.RemoteCertificateChainErrors) != SslPolicyErrors.None || chain == null) return false;
        if (GetChainProblems(chain) != X509ChainStatusFlags.NoError) return false;
        foreach (X509ChainElement element in chain.ChainElements) {
            if (GetSha256(element.Certificate.RawData) == pinnedSha256) return true;
        }
        return false;
    }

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
    public static string ProbeWebSocket(string url, string nodeName, string secret, string trustMode, string pinnedSha256) {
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

public static class JenkinsAgentGuiLogon {
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out IntPtr token);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);

    // Gorevin kullandigi oturum turu (batch = 4). 0 basari, aksi halde Win32 hata kodu.
    public static int TryBatchLogon(string user, string domain, string password) {
        IntPtr token;
        if (!LogonUser(user, domain, password, 4, 0, out token)) return Marshal.GetLastWin32Error();
        CloseHandle(token);
        return 0;
    }
}
'@

function Initialize-GuiHelper {
    if (-not ('JenkinsAgentGuiTls' -as [type])) { Add-Type -TypeDefinition $GuiHelperSource -IgnoreWarnings -WarningAction SilentlyContinue }
    # Add-Type bir oturumda tipi yeniden tanimlayamaz; eski surumden kalan tipte yeni metotlar yoktur.
    if ((-not ('JenkinsAgentGuiLogon' -as [type])) -or (-not [JenkinsAgentGuiTls].GetMethod('ProbeWebSocket'))) {
        throw 'Bu PowerShell oturumunda scriptin eski bir surumu yuklu. Yeni bir PowerShell penceresinde tekrar calistirin.'
    }
}

function Test-IsSelfIssued([string] $Subject, [string] $Issuer) {
    return ($Subject -eq $Issuer)
}

function Get-TrustStoreThumbprint([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try {
        $certs = New-Object Security.Cryptography.X509Certificates.X509Certificate2Collection
        $certs.Import($Path, $TrustStorePassword, 'DefaultKeySet')
        return @($certs | ForEach-Object { [JenkinsAgentGuiTls]::GetSha256($_.RawData) })
    } catch {
        return @()
    }
}

function Get-SystemProxy([string] $Url) {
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

function Get-RootCaHint { return 'Sirket kok sertifikasini (root CA) Windows sertifika deposuna yukleyip tekrar test edin.' }

function Set-TrustStore($Trust, [string] $JavaExe, [string] $Path, $Identity) {
    # Mod tutarli kalsin: sabitleme yoksa eski truststore silinir.
    if ($Trust.Mode -ne 'Pinned') {
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Force
            Write-Info "Kullanilmayan truststore silindi: $Path"
        }
        return
    }
    if ((Get-TrustStoreThumbprint $Path) -notcontains [JenkinsAgentGuiTls]::GetSha256($Trust.Certificate)) {
        $keytool = Join-Path (Split-Path -Parent $JavaExe) 'keytool.exe'
        if (-not (Test-Path -LiteralPath $keytool)) { throw "keytool.exe bulunamadi: $keytool" }
        $cer = Join-Path $env:TEMP ('jenkins-ca-{0}.cer' -f [guid]::NewGuid())
        try {
            [IO.File]::WriteAllBytes($cer, $Trust.Certificate)
            if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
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

function Install-Temurin([int] $Version, [string] $JavaRoot, $Identity) {
    if (-not (Test-Path -LiteralPath $JavaRoot)) {
        New-Item -ItemType Directory -Path $JavaRoot | Out-Null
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

function New-LockedFile([string] $Path, $Identity, [string] $Rights) {
    # Once bos dosya + ACL, sonra icerik: icerik hic genis yetkili bir dosyada durmaz.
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

function Hide-Secret([string] $CommandLine) {
    # Komut satirindaki secret'i maskeler: "-secret x" ve 64 haneli hex (eski konumsal kullanim).
    $text = $CommandLine -replace '(?i)(-secret\s+)("[^"]*"|\S+)', '$1***'
    return ($text -replace '\b[0-9a-fA-F]{64}\b', '***')
}

function Test-IsNodeAgentCommandLine([string] $CommandLine, [string] $Name) {
    if ("$CommandLine" -notmatch 'agent\.jar') { return $false }
    return (($CommandLine -match (Get-AgentNamePattern $Name)) -or ($CommandLine -match ('/computer/{0}/' -f [regex]::Escape($Name))))
}

function Test-IsOwnAgentCommandLine([string] $CommandLine, [string] $Name, [string] $AgentJar) {
    # Bu kurulumun agent.jar'i ve -name ile calisan surec; onay sormadan durdurulabilir.
    return (("$CommandLine".IndexOf($AgentJar, [StringComparison]::OrdinalIgnoreCase) -ge 0) -and ($CommandLine -match (Get-AgentNamePattern $Name)))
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

# Konsol scriptinin urettigi wrapper ile birebir ayni olmali (testler karsilastirir).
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

function Test-IsJenkinsTask($Task) {
    $text = $Task.TaskName + ' ' + ((@($Task.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ')
    return ($text -match 'agent\.jar|jenkins|start-agent')
}

function Get-TaskCommandText($Task) {
    return (Hide-Secret ((@($Task.Actions) | ForEach-Object { ("$($_.Execute) $($_.Arguments)").Trim() }) -join ' ; '))
}

function Register-AgentTask {
    # -Force: ayni adli gorev yerinde degistirilir; kayit basarisiz olursa eski gorev oldugu gibi kalir.
    param([string] $TaskName, [string] $WrapperPath, [string] $InstallDir, [string] $Account, [pscredential] $Credential)
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (Get-TaskArgument $WrapperPath) -WorkingDirectory $InstallDir
    $triggers = @(
        (New-ScheduledTaskTrigger -AtStartup),
        (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1))
    )
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
        -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    $common = @{ TaskName = $TaskName; Action = $action; Trigger = $triggers; Settings = $settings; Description = 'Jenkins inbound agent'; Force = $true }
    if (Test-IsSystemAccount $Account) {
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask @common -Principal $principal | Out-Null
    } else {
        $password = $Credential.GetNetworkCredential().Password
        Register-ScheduledTask @common -User $Credential.UserName -Password $password -RunLevel Highest | Out-Null
    }
}

function Initialize-Directory([string] $Path, $Identity) {
    # Klasorun yetkileri sadece bu script olusturduysa kisitlanir.
    if (Test-Path -LiteralPath $Path) { return }
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    Set-RestrictedAcl -Path $Path -Identity $Identity -Rights 'Modify'
}

function Save-AgentJar([string] $Url, [string] $Path, $Identity, $Trust) {
    # Once gecici dosyaya iner: indirme yarida kalirsa mevcut agent.jar bozulmaz.
    New-LockedFile -Path $Path -Identity $Identity -Rights 'ReadAndExecute'
    $temp = Join-Path $env:TEMP ('agent-{0}.jar' -f [guid]::NewGuid())
    Write-Info "Indiriliyor: $Url"
    try {
        if ($Trust.Mode -eq 'Pinned') {
            [JenkinsAgentGuiTls]::Download($Url, $temp, [JenkinsAgentGuiTls]::GetSha256($Trust.Certificate))
        } elseif ($Trust.Mode -eq 'Insecure') {
            [JenkinsAgentGuiTls]::Download($Url, $temp, '')
        } else {
            Save-Download $Url $temp
        }
        try {
            # Var olan dosyanin ustune yazmak ACL'i korur.
            [IO.File]::WriteAllBytes($Path, [IO.File]::ReadAllBytes($temp))
        } catch [IO.IOException] {
            $holders = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe'" |
                Where-Object { $_.CommandLine -match 'agent\.jar' } | ForEach-Object { $_.ProcessId })
            throw ("agent.jar kullanimda, guncellenemedi. agent.jar calistiran java surecleri: PID {0}. Bunlari durdurup tekrar deneyin." -f ($holders -join ', '))
        }
    } finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
    Write-Ok 'agent.jar indirildi.'
}

function Show-TaskStatus([string] $TaskName, [string] $Name) {
    Start-Sleep -Seconds 5
    $info = Get-ScheduledTask -TaskName $TaskName | Get-ScheduledTaskInfo
    $state = (Get-ScheduledTask -TaskName $TaskName).State
    Write-Info ("Gorev: {0}  Durum: {1}  Son sonuc: 0x{2:X}" -f $TaskName, $state, $info.LastTaskResult)
    $count = @(Get-AgentProcess $Name).Count
    if ($count -eq 1) { Write-Ok 'Agent java sureci calisiyor.' } else { Write-Warn "Calisan agent java sureci sayisi: $count" }
}

# ---------------------------------------------------------------------------
# Form scriptine ozel saf fonksiyonlar (testler bunlari -LoadOnly ile kullanir)
# ---------------------------------------------------------------------------

function Get-CertificateInfo([byte[]] $Data) {
    $cert = New-Object Security.Cryptography.X509Certificates.X509Certificate2(, $Data)
    return @{
        Subject    = $cert.Subject
        Issuer     = $cert.Issuer
        NotBefore  = $cert.NotBefore
        NotAfter   = $cert.NotAfter
        Sha256     = [JenkinsAgentGuiTls]::GetSha256($Data)
        Sha1       = $cert.Thumbprint
        SelfIssued = (Test-IsSelfIssued $cert.Subject $cert.Issuer)
    }
}

function Format-CertificateInfo($Info) {
    $lines = @(
        "Konu       : $($Info.Subject)",
        "Veren      : $($Info.Issuer)",
        ('Gecerlilik : {0:yyyy-MM-dd} - {1:yyyy-MM-dd}' -f $Info.NotBefore, $Info.NotAfter),
        "SHA-256    : $($Info.Sha256)",
        "SHA-1      : $($Info.Sha1)"
    )
    if (-not $Info.SelfIssued) { $lines += 'Kok sertifika alinamadi; sitenin kendi sertifikasi sabitlenir. Sertifika yenilenince kurulum tekrar yapilmali.' }
    return ($lines -join "`r`n")
}

function Get-TrustDecision($Result, [string] $Mode) {
    # Level: Ok | Warn | Fail | Ask (sabitleme onayi istenecek). Mode: kurulumda kullanilacak sertifika modu.
    if (-not $Result.Https) { return @{ Level = 'Ok'; Mode = 'Windows'; Message = "Jenkins'e ulasildi (http, sertifika yok)." } }
    if ($Result.Trusted) { return @{ Level = 'Ok'; Mode = 'Windows'; Message = "Jenkins'e ulasildi, sertifika Windows tarafindan dogrulandi." } }
    $why = "Sertifika Windows tarafindan dogrulanamadi ($($Result.PolicyErrors))."
    if ($Result.Proxy) { $why += " Sistem proxy'si kullaniliyor ($($Result.Proxy)); Java bu proxy'yi kullanmaz, burada gorulen sertifika agent'in gorecegi sertifikadan farkli olabilir." }
    if ($Mode -eq 'Insecure') { return @{ Level = 'Warn'; Mode = 'Insecure'; Message = "$why Kontrol kapali: agent -noCertificateCheck ile baslar." } }
    if ($Result.PolicyErrors -match 'NameMismatch') {
        return @{ Level = 'Fail'; Mode = $Mode; Message = "$why Sertifikadaki ad Jenkins adresiyle eslesmiyor; sabitleme bunu cozmez. Dogru adresi kullanin ya da 'Kontrol yok' secin." }
    }
    if (-not $Result.Certificate) { return @{ Level = 'Fail'; Mode = $Mode; Message = "$why Sunucu sertifikasi alinamadi." } }
    if ($Result.ChainProblems -and $Result.ChainProblems -ne 'NoError') {
        return @{ Level = 'Fail'; Mode = $Mode; Message = "$why Sertifika zinciri gecersiz ($($Result.ChainProblems)); sabitlenemez. Suresi gecmis veya hatali sertifikayi Jenkins tarafinda yenileyin." }
    }
    if ($Result.AlreadyPinned) { return @{ Level = 'Ok'; Mode = 'Pinned'; Message = 'Ayni sertifika zaten sabitlenmis (truststore.p12), o kullanilacak.' } }
    return @{ Level = 'Ask'; Mode = 'Pinned'; Message = "$why $(Get-RootCaHint)" }
}

function Get-WebSocketCheckResult([string] $Response, [string] $Secret) {
    # Ham yaniti (durum satiri, basliklar, govdenin basi) yorumlar. Secret govdede yansirsa maskelenir.
    # Kind: Ok | Secret | Node | Headers | NotJenkins | Other. Level: Ok | Fail (Secret, Node) | Proxy (onayla kurulabilir).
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
    $level = 'Proxy'
    if ($kind -eq 'Ok') { $level = 'Ok' } elseif ($kind -in 'Secret', 'Node') { $level = 'Fail' }
    return @{ Level = $level; Code = $code; Kind = $kind; Message = $message }
}

function Split-AccountName([string] $Account) {
    # "DOMAIN\ad" -> Domain + User; UPN (ad@domain) ve oneksiz ad domain'siz doner. ".\" yerel makinedir.
    $name = "$Account".Trim()
    if ($name -match '^([^\\]+)\\(.+)$') {
        $domain = $Matches[1]
        if ($domain -eq '.') { $domain = $env:COMPUTERNAME }
        return @{ Domain = $domain; User = $Matches[2] }
    }
    return @{ Domain = $null; User = $name }
}

function Get-AccountCheckResult([string] $Typed, [string] $Name, [int] $Code, [string] $Note) {
    $resolved = ''
    if ($Typed.Trim() -ne $Name) { $resolved = " '$($Typed.Trim())' -> '$Name' olarak cozuldu." }
    $suffix = "$resolved $Note".TrimEnd()
    if ($Code -eq 0) { return @{ Level = 'Ok'; Message = "Parola dogru: $Name.$suffix" } }
    if ($Code -eq 1385) {
        return @{ Level = 'Warn'; Message = "Parola dogru ama hesabin 'Log on as a batch job' (Toplu is olarak oturum ac) hakki yok.$suffix Gorev Zamanlayici kayitta bu hakki vermeyi dener; Grup Ilkesi engelliyorsa gorev calismaz (secpol.msc)." }
    }
    if ($Code -eq 1326) { return @{ Level = 'Fail'; Message = "Kullanici adi veya parola yanlis: $Name.$suffix" } }
    $text = (New-Object ComponentModel.Win32Exception($Code)).Message
    return @{ Level = 'Fail'; Message = "Oturum acilamadi ($Code): $text$suffix" }
}

function Test-CanInstall($Tests) {
    return (($Tests.Url -in 'Ok', 'Warn') -and ($Tests.Account -in 'Ok', 'Warn') -and ($Tests.Ws -in 'Ok', 'Warn', 'Proxy'))
}

function Format-InstallSummary($Plan, [int[]] $StopPids = @()) {
    $lines = @('Su islemler yapilacak:', '')
    $lines += @($Plan.Steps | ForEach-Object { "- $_" })
    if ($StopPids.Count -gt 0) { $lines += "- Onaylanan diger agent surecleri durdurulacak (PID $($StopPids -join ', '))." }
    if (@($Plan.Warnings).Count -gt 0) {
        $lines += ''
        $lines += @($Plan.Warnings | ForEach-Object { "UYARI: $_" })
    }
    $lines += ''
    $lines += 'Devam edilsin mi?'
    return ($lines -join "`r`n")
}

function Read-ExistingWrapper([string] $Path) {
    # Var olan start-agent.ps1'den form alanlari icin degerleri okur (yeniden kurulum/guncelleme).
    $values = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $values }
    foreach ($line in (Get-Content -LiteralPath $Path -TotalCount 40)) {
        if ($line -match "^\`$(AgentName|JenkinsUrl|JavaExe|WorkDir|TrustMode)\s*=\s*'((?:[^']|'')*)'\s*$") {
            $values[$Matches[1]] = $Matches[2].Replace("''", "'")
        }
    }
    return $values
}

function Get-GuiRelaunchArgument([string] $ScriptPath, [string] $Url) {
    # Yerel dosya varsa o (kullanicinin sectigi dosya) acilir. irm | iex ile dosya yoktur: yeni surec scripti
    # kendisi indirir; %TEMP%'e yazilip yukseltilmis yetkiyle calistirilan bir dosya olmaz.
    $common = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Minimized'
    if ($ScriptPath) { return ('{0} -File "{1}"' -f $common, $ScriptPath) }
    $command = "[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12; irm $(ConvertTo-PsLiteral $Url) | iex"
    return ('{0} -EncodedCommand {1}' -f $common, [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command)))
}

function Get-RelaunchReason {
    if ($PSVersionTable.PSEdition -eq 'Core') { return 'Windows PowerShell 5.1 gerekiyor' }
    if (-not (Test-IsAdmin)) { return 'Yonetici yetkisi gerekiyor' }
    if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { return 'Form icin STA modu gerekiyor' }
    return $null
}

# ---------------------------------------------------------------------------
# Arka plan isleri (ayri runspace'te calisir; sadece Write-Info/Ok/Warn ile log yazar)
# ---------------------------------------------------------------------------

function Get-SecretText([string] $Secret, [string] $InstallDir) {
    if ("$Secret".Trim()) { return $Secret.Trim() }
    $path = Join-Path $InstallDir 'secret.txt'
    if (Test-Path -LiteralPath $path) { return [IO.File]::ReadAllText($path).Trim() }
    return $null
}

function Get-NodeJavaProcess([string] $Name) {
    return @(Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe'" |
        Where-Object { Test-IsNodeAgentCommandLine $_.CommandLine $Name })
}

function Invoke-UrlCheck([string] $Url, [string] $InstallDir) {
    Initialize-GuiHelper
    Write-Info "URL testi: $Url"
    try {
        $probe = [JenkinsAgentGuiTls]::Probe($Url)
    } catch {
        throw "Jenkins'e baglanilamadi ($Url): $($_.Exception.GetBaseException().Message)"
    }
    $result = @{ Https = ($Url -match '^https://'); Trusted = $probe.Trusted; PolicyErrors = $probe.PolicyErrors; ChainProblems = $probe.ChainProblems; Certificate = $probe.TopCertificate }
    if ($result.Https -and -not $probe.Trusted) {
        $result.Proxy = Get-SystemProxy $Url
        if ($probe.TopCertificate) {
            $result.Info = Get-CertificateInfo $probe.TopCertificate
            $result.AlreadyPinned = (Get-TrustStoreThumbprint (Join-Path $InstallDir $TrustStoreFile)) -contains $result.Info.Sha256
        }
    }
    return $result
}

function Resolve-AccountName([string] $Account) {
    # Oneksiz ad icin Windows once yerel hesaplara, sonra domain'e bakar; sonuc DOMAIN\ad olur.
    $parts = Split-AccountName $Account
    if ($parts.Domain -or $parts.User -match '@') {
        $name = "$Account".Trim()
        if ($parts.Domain) { $name = "$($parts.Domain)\$($parts.User)" }
        try { Get-AccountIdentity $name | Out-Null } catch { throw "Hesap bulunamadi: '$name'." }
        return @{ Name = $name; Note = '' }
    }
    try {
        $sid = (New-Object Security.Principal.NTAccount($parts.User)).Translate([Security.Principal.SecurityIdentifier])
        $name = $sid.Translate([Security.Principal.NTAccount]).Value
    } catch {
        throw "Hesap bulunamadi: '$($parts.User)'. DOMAIN\kullanici ya da yerel hesap icin .\kullanici yazin."
    }
    $note = ''
    if (($name -like "$env:COMPUTERNAME\*") -and $env:USERDOMAIN -and ($env:USERDOMAIN -ne $env:COMPUTERNAME)) {
        try {
            (New-Object Security.Principal.NTAccount($env:USERDOMAIN, $parts.User)).Translate([Security.Principal.SecurityIdentifier]) | Out-Null
            $note = "Domain'de de ayni adli hesap var; domain hesabi isteniyorsa $env:USERDOMAIN\$($parts.User) yazin."
        } catch { }
    }
    return @{ Name = $name; Note = $note }
}

function Invoke-AccountCheck([string] $Account, [string] $Password) {
    # Parola sadece LogonUser'a gider, loga yazilmaz.
    Initialize-GuiHelper
    Write-Info "Hesap testi: $Account"
    $resolved = Resolve-AccountName $Account
    $parts = Split-AccountName $resolved.Name
    $code = [JenkinsAgentGuiLogon]::TryBatchLogon($parts.User, $parts.Domain, $Password)
    $result = Get-AccountCheckResult -Typed $Account -Name $resolved.Name -Code $code -Note $resolved.Note
    $result.Name = $resolved.Name
    return $result
}

function Test-IsNodeAgentRunning([string] $Name) {
    # Node bagliyken Jenkins dogru secret'a da 403 doner; bu makinede agent calisiyorsa secret dogrulanamaz.
    if (@(Get-CimInstance -ClassName Win32_Process -Filter "Name='java.exe'" | Where-Object { Test-IsNodeAgentCommandLine $_.CommandLine $Name }).Count -gt 0) { return $true }
    $task = Get-ScheduledTask -TaskPath '\' -TaskName (Get-TaskName $Name) -ErrorAction SilentlyContinue
    return ([bool] $task -and "$($task.State)" -eq 'Running')
}

function Invoke-WebSocketCheck([string] $Url, [string] $Name, [string] $Secret, [string] $InstallDir, [string] $TrustMode, [byte[]] $PinnedCert) {
    # Gecersiz capability ile istek: Jenkins oturum acmaz, node online olmaz. Secret loga yazilmaz.
    Initialize-GuiHelper
    Write-Info "WebSocket testi: ${Url}wsagents/  node: $Name  sertifika: $TrustMode"
    $secretText = Get-SecretText $Secret $InstallDir
    if (-not $secretText) { return @{ Level = 'Fail'; Message = "Secret girilmedi ve $(Join-Path $InstallDir 'secret.txt') yok." } }
    $pin = ''
    if ($TrustMode -eq 'Pinned') { $pin = [JenkinsAgentGuiTls]::GetSha256($PinnedCert) }
    try {
        $response = [JenkinsAgentGuiTls]::ProbeWebSocket($Url + 'wsagents/', $Name, $secretText, $TrustMode, $pin)
    } catch {
        return @{ Level = 'Fail'; Message = "WebSocket istegi yapilamadi: $($_.Exception.GetBaseException().Message)" }
    }
    $result = Get-WebSocketCheckResult -Response $response -Secret $secretText
    if ($result.Kind -eq 'Secret' -and (Test-IsNodeAgentRunning $Name)) {
        $result.Level = 'Warn'
        $result.Message = "Jenkins 403 dondu ama bu node'un agent'i bu makinede calisiyor; agent su an bagli olabilir, secret bu durumda dogrulanamaz. Kurulabilir."
    }
    return $result
}

function Invoke-InstallPlan($Config) {
    # Hicbir seyi degistirmez; ozet ve onay gerektiren surecleri doner.
    $c = $Config
    $steps = New-Object Collections.Generic.List[string]
    $warnings = New-Object Collections.Generic.List[string]
    $agentJar = Join-Path $c.InstallDir 'agent.jar'
    $taskName = Get-TaskName $c.Name

    $steps.Add("Kurulum klasoru: $($c.InstallDir), calisma klasoru: $($c.WorkDir) (yoksa olusturulur).")
    if ($c.JavaMode -eq 'Path') {
        $javaExe = Resolve-JavaExe $c.JavaPath
        if (-not $javaExe) { throw "java.exe bulunamadi: $($c.JavaPath)" }
        $major = Test-JavaExe $javaExe
        $steps.Add("Java $major kullanilacak: $javaExe")
    } else {
        $steps.Add("Temurin $JavaVersion indirilecek: $(Join-Path $c.InstallDir 'java') (ayni surum varsa o kullanilir).")
    }
    $steps.Add("agent.jar indirilecek: $(Get-AgentJarUrl $c.Url)")
    switch ($c.TrustMode) {
        'Pinned' { $steps.Add('Jenkins sertifikasi truststore.p12 dosyasina sabitlenecek.') }
        'Insecure' { $steps.Add('Sertifika kontrolu KAPALI olacak (-noCertificateCheck).') }
        default { $steps.Add('Sertifika Windows deposuna gore dogrulanacak.') }
    }
    if ("$($c.Secret)".Trim()) {
        $steps.Add('secret.txt yazilacak (sadece SYSTEM, Administrators ve gorev hesabi okuyabilir).')
    } elseif (Test-Path -LiteralPath (Join-Path $c.InstallDir 'secret.txt')) {
        $steps.Add('Mevcut secret.txt kullanilacak.')
    } else {
        throw "Secret girilmedi ve $(Join-Path $c.InstallDir 'secret.txt') yok."
    }

    $account = 'SYSTEM'
    if (-not (Test-IsSystemAccount $c.Account)) { $account = $c.Account }
    if (Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue) {
        $steps.Add("Mevcut '$taskName' gorevi kurulum boyunca devre disi kalacak, sonra yerinde guncellenecek (hesap: $account). Bir adim basarisiz olursa eski gorev geri acilir.")
    } else {
        $steps.Add("'$taskName' gorevi olusturulacak (hesap: $account, acilista ve dakikada bir) ve baslatilacak.")
    }
    $otherTasks = @()
    foreach ($task in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        if (($task.TaskPath -eq '\') -and ($task.TaskName -like 'JenkinsAgent-*')) { continue }
        if (-not (Test-IsJenkinsTask $task)) { continue }
        $command = (@($task.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' '
        if (Test-IsNodeAgentCommandLine $command $c.Name) {
            $otherTasks += @{ Path = $task.TaskPath; Name = $task.TaskName; Command = (Get-TaskCommandText $task) }
        }
    }

    $foreign = @()
    foreach ($process in @(Get-NodeJavaProcess $c.Name)) {
        if (Test-IsOwnAgentCommandLine $process.CommandLine $c.Name $agentJar) {
            $steps.Add("Bu kurulumun calisan agent sureci durdurulacak (PID $($process.ProcessId)).")
        } else {
            $foreign += @{ Pid = [int] $process.ProcessId; Command = (Hide-Secret $process.CommandLine) }
        }
    }
    return @{ Steps = @($steps); Warnings = @($warnings); Foreign = $foreign; OtherTasks = $otherTasks }
}

function Stop-GuiAgentProcess([string] $Name, [string] $AgentJar, [int[]] $ConfirmedPids) {
    # Sadece bu kurulumun sureci ve kullanicinin onayladigi PID'ler; liste yeniden okunur (PID yeniden kullanimina karsi).
    foreach ($process in @(Get-NodeJavaProcess $Name)) {
        $id = [int] $process.ProcessId
        if ((Test-IsOwnAgentCommandLine $process.CommandLine $Name $AgentJar) -or ($ConfirmedPids -contains $id)) {
            Write-Info "Agent java sureci durduruluyor (PID $id)"
            Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $id -Timeout 15 -ErrorAction SilentlyContinue
        } else {
            Write-Warn "Durdurulmadi (PID $id): $(Hide-Secret $process.CommandLine). Ayni node icin iki agent olursa Jenkins birini reddeder."
        }
    }
}

function Invoke-GuiInstall($Config) {
    $c = $Config
    if (-not (Test-IsAdmin)) { throw 'Yonetici yetkisi gerekiyor.' }
    if (-not (Test-AgentName $c.Name)) { throw "Gecersiz agent adi: '$($c.Name)'." }
    Assert-LocalPath $c.InstallDir
    Assert-LocalPath $c.WorkDir
    Initialize-GuiHelper
    Write-Info "Kurulum basliyor: $($c.Url)  node: $($c.Name)"

    $credential = $null
    $account = 'SYSTEM'
    if (-not (Test-IsSystemAccount $c.Account)) {
        $credential = New-Object Management.Automation.PSCredential($c.Account, (ConvertTo-SecureString $c.Password -AsPlainText -Force))
        $account = $c.Account
    }
    $identity = Get-AccountIdentity $account
    Initialize-Directory -Path $c.InstallDir -Identity $identity
    Initialize-Directory -Path $c.WorkDir -Identity $identity
    Write-Ok "Hesap: $account"

    if ($c.JavaMode -eq 'Path') {
        $javaHome = $c.JavaPath
    } else {
        $javaHome = Install-Temurin -Version $JavaVersion -JavaRoot (Join-Path $c.InstallDir 'java') -Identity $identity
    }
    $javaExe = Resolve-JavaExe $javaHome
    if (-not $javaExe) { throw "java.exe bulunamadi: $javaHome" }
    $major = Test-JavaExe $javaExe
    Write-Ok "Java $major bulundu: $javaExe"

    $trust = @{ Mode = $c.TrustMode; Certificate = $c.PinnedCert }
    $taskName = Get-TaskName $c.Name
    $agentJar = Join-Path $c.InstallDir 'agent.jar'
    $trustStorePath = Join-Path $c.InstallDir $TrustStoreFile
    $secretPath = Join-Path $c.InstallDir 'secret.txt'
    $wrapperPath = Join-Path $c.InstallDir 'start-agent.ps1'

    # Eski gorev silinmez: devre disi kalir, yeni kayit basarisiz olursa geri acilir.
    $oldTask = Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue
    $oldEnabled = $oldTask -and ($oldTask.State -ne 'Disabled')
    $registered = $false
    $disabledTasks = @()
    try {
        if ($oldEnabled) {
            Write-Info "Mevcut gorev gecici olarak devre disi birakiliyor: $taskName"
            Disable-ScheduledTask -TaskPath '\' -TaskName $taskName | Out-Null
            Stop-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue
        }
        foreach ($task in @($c.RemoveTasks)) {
            $current = Get-ScheduledTask -TaskPath $task.Path -TaskName $task.Name -ErrorAction SilentlyContinue
            if ((-not $current) -or ($current.State -eq 'Disabled')) { continue }
            Write-Info "Gorev devre disi birakiliyor: $($task.Path)$($task.Name)"
            Disable-ScheduledTask -TaskPath $task.Path -TaskName $task.Name | Out-Null
            Stop-ScheduledTask -TaskPath $task.Path -TaskName $task.Name -ErrorAction SilentlyContinue
            $disabledTasks += $task
        }
        Stop-GuiAgentProcess -Name $c.Name -AgentJar $agentJar -ConfirmedPids $c.StopPids

        Set-TrustStore -Trust $trust -JavaExe $javaExe -Path $trustStorePath -Identity $identity
        Save-AgentJar -Url (Get-AgentJarUrl $c.Url) -Path $agentJar -Identity $identity -Trust $trust

        if ("$($c.Secret)".Trim()) {
            Write-SecretFile -Path $secretPath -Value $c.Secret -Identity $identity
        } else {
            # Hesap degismis olabilir, mevcut dosyanin yetkileri de guncellenir.
            Set-RestrictedAcl -Path $secretPath -Identity $identity -Rights 'Read'
        }
        Write-Ok "Secret dosyasi: $secretPath"

        $wrapper = New-WrapperScript -AgentName $c.Name -JenkinsUrl $c.Url -JavaExe $javaExe -InstallDir $c.InstallDir -WorkDir $c.WorkDir -TrustMode $trust.Mode
        New-LockedFile -Path $wrapperPath -Identity $identity -Rights 'ReadAndExecute'
        [IO.File]::WriteAllText($wrapperPath, $wrapper, (New-Object Text.UTF8Encoding($true)))
        Write-Ok "Wrapper yazildi: $wrapperPath"

        Register-AgentTask -TaskName $taskName -WrapperPath $wrapperPath -InstallDir $c.InstallDir -Account $account -Credential $credential
        $registered = $true
        Write-Ok "Gorev kaydedildi: $taskName"
        foreach ($task in @($c.RemoveTasks)) {
            Write-Info "Gorev kaldiriliyor: $($task.Path)$($task.Name)"
            Unregister-ScheduledTask -TaskPath $task.Path -TaskName $task.Name -Confirm:$false -ErrorAction Stop
        }
    } finally {
        if (-not $registered) {
            foreach ($task in $disabledTasks) {
                Write-Warn "Gorev yeniden etkinlestiriliyor: $($task.Path)$($task.Name)"
                Enable-ScheduledTask -TaskPath $task.Path -TaskName $task.Name -ErrorAction SilentlyContinue | Out-Null
            }
        }
        if ($oldEnabled -and -not $registered) {
            Write-Warn "Kurulum tamamlanamadi; eski '$taskName' gorevi yeniden etkinlestiriliyor."
            Enable-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null
            Start-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue
        }
    }
    Start-ScheduledTask -TaskName $taskName
    Show-TaskStatus -TaskName $taskName -Name $c.Name
    Write-Ok 'Kurulum tamamlandi.'
    Write-Info "Wrapper logu : $(Join-Path $c.InstallDir 'agent.log')"
    Write-Info "Java ciktisi : $(Join-Path $c.InstallDir 'agent-java.log')"
    Write-Info "Remoting logu: $(Join-Path $c.WorkDir 'remoting\logs')"
    return @{ InstallDir = $c.InstallDir }
}

# Runspace'e aktarilan fonksiyon ve degiskenler. Yeni bir yardimci arka planda kullanilacaksa buraya eklenmeli.
$EngineFunctions = @(
    'Write-GuiLog', 'Write-Info', 'Write-Ok', 'Write-Warn', 'Test-IsAdmin', 'Get-NormalizedJenkinsUrl', 'Get-AgentJarUrl',
    'Test-AgentName', 'Test-IsUncPath', 'Assert-LocalPath', 'Test-IsSystemAccount', 'Get-JavaMajorVersion', 'Resolve-JavaExe',
    'Get-JavaVersionText', 'Test-JavaExe', 'Get-TemurinUrl', 'Save-Download', 'Initialize-GuiHelper', 'Test-IsSelfIssued',
    'Get-TrustStoreThumbprint', 'Get-SystemProxy', 'Get-RootCaHint', 'Set-TrustStore', 'Get-TrustArgument', 'Install-Temurin',
    'Get-AccountIdentity', 'Set-RestrictedAcl', 'New-LockedFile', 'Write-SecretFile', 'Get-AgentNamePattern', 'Get-AgentProcess',
    'Hide-Secret', 'Test-IsNodeAgentCommandLine', 'Test-IsOwnAgentCommandLine', 'Limit-LogFile', 'ConvertTo-PsLiteral',
    'Get-TaskName', 'Get-TaskArgument', 'New-WrapperScript', 'Test-IsJenkinsTask', 'Get-TaskCommandText', 'Register-AgentTask',
    'Initialize-Directory', 'Save-AgentJar', 'Show-TaskStatus', 'Get-CertificateInfo', 'Get-WebSocketCheckResult',
    'Split-AccountName', 'Get-AccountCheckResult', 'Get-SecretText', 'Get-NodeJavaProcess', 'Test-IsNodeAgentRunning', 'Invoke-UrlCheck',
    'Resolve-AccountName', 'Invoke-AccountCheck', 'Invoke-WebSocketCheck', 'Invoke-InstallPlan', 'Stop-GuiAgentProcess',
    'Invoke-GuiInstall'
)
$EngineVariables = @('GuiSync', 'DefaultInstallDir', 'DefaultWorkDir', 'MinJavaMajor', 'JavaVersion', 'TrustStoreFile',
    'TrustStorePassword', 'GuiHelperSource', 'WrapperTemplate')

$JobScript = @'
param($Command, $Arguments)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try {
    @{ Ok = $true; Value = (& $Command @Arguments) }
} catch {
    Write-GuiLog ('HATA   ' + $_.Exception.Message)
    @{ Ok = $false; Error = $_.Exception.Message }
}
'@

function New-GuiJob([string] $Command, [hashtable] $Arguments) {
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $iss.ExecutionPolicy = 'Bypass'
    foreach ($name in $EngineFunctions) {
        $iss.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry($name, (Get-Item "function:$name").ScriptBlock.ToString())))
    }
    foreach ($name in $EngineVariables) {
        $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry($name, (Get-Variable -Name $name -ValueOnly), '')))
    }
    $runspace = [runspacefactory]::CreateRunspace($iss)
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void] $ps.AddScript($JobScript).AddArgument($Command).AddArgument($Arguments)
    return @{ PowerShell = $ps; Runspace = $runspace; Handle = $ps.BeginInvoke(); Command = $Command }
}

function Complete-GuiJob($Job) {
    try {
        $output = @($Job.PowerShell.EndInvoke($Job.Handle))
        if ($output.Count -gt 0) {
            $last = $output[-1].psobject.BaseObject
            if (($last -is [hashtable]) -and $last.ContainsKey('Ok')) { return $last }
        }
        return @{ Ok = $false; Error = 'Arka plan isi sonuc dondurmedi.' }
    } catch {
        return @{ Ok = $false; Error = $_.Exception.GetBaseException().Message }
    } finally {
        $Job.PowerShell.Dispose()
        $Job.Runspace.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Form
# ---------------------------------------------------------------------------

function Add-GuiControl($Parent, [string] $Type, [int] $X, [int] $Y, [int] $Width, [int] $Height, [hashtable] $Properties = @{}) {
    $control = New-Object "System.Windows.Forms.$Type"
    $control.Location = New-Object Drawing.Point($X, $Y)
    $control.Size = New-Object Drawing.Size($Width, $Height)
    foreach ($key in $Properties.Keys) { $control.$key = $Properties[$key] }
    $Parent.Controls.Add($control)
    return $control
}

function Add-GuiStatus($Ui, $Parent, [string] $Key, [int] $X, [int] $Y, [int] $Width, [int] $Height) {
    $dot = Add-GuiControl $Parent 'Panel' $X ($Y + 2) 12 12 @{ BackColor = [Drawing.Color]::Gray }
    $box = Add-GuiControl $Parent 'TextBox' ($X + 18) $Y ($Width - 18) $Height @{
        ReadOnly = $true; Multiline = $true; BorderStyle = 'None'; TabStop = $false
        BackColor = [Drawing.SystemColors]::Control; ForeColor = [Drawing.Color]::Gray; Text = 'Test edilmedi.'
    }
    $Ui.Status[$Key] = @{ Dot = $dot; Box = $box }
}

function Set-GuiStatus($Ui, [string] $Key, [string] $Level, [string] $Text) {
    $colors = @{
        Ok = [Drawing.Color]::FromArgb(0, 128, 0); Warn = [Drawing.Color]::FromArgb(200, 100, 0); Proxy = [Drawing.Color]::FromArgb(200, 100, 0)
        Fail = [Drawing.Color]::FromArgb(190, 0, 0); Run = [Drawing.Color]::SteelBlue
    }
    $color = [Drawing.Color]::Gray
    if ($Level -and $colors.ContainsKey($Level)) { $color = $colors[$Level] }
    $Ui.Status[$Key].Dot.BackColor = $color
    $Ui.Status[$Key].Box.ForeColor = $color
    $Ui.Status[$Key].Box.Text = $Text
}

function Set-GuiTest($Ui, [string] $Key, [string] $Level, [string] $Text) {
    if ($Level -in 'Ok', 'Warn', 'Proxy', 'Fail') { $Ui.Tests[$Key] = $Level } else { $Ui.Tests[$Key] = $null }
    Set-GuiStatus $Ui $Key $Level $Text
    if ($Level -in 'Ok', 'Warn', 'Proxy', 'Fail') { Write-GuiLog ("{0,-6} {1}: {2}" -f $Level.ToUpper(), $Key, $Text) }
    Update-GuiButtons $Ui
}

function Reset-GuiTest($Ui, [string[]] $Keys) {
    if ($Ui.Suppress) { return }
    foreach ($key in $Keys) {
        if ($key -eq 'Url') { $Ui.PinnedCert = $null }
        Set-GuiTest $Ui $key $null 'Test edilmedi.'
    }
}

function Update-GuiButtons($Ui) {
    $idle = -not $Ui.Job
    $Ui.C.Install.Enabled = $idle -and (Test-CanInstall $Ui.Tests)
    $Ui.C.TestWs.Enabled = $Ui.Tests.Url -in 'Ok', 'Warn'
}

function Set-GuiBusy($Ui, [bool] $Busy) {
    foreach ($group in $Ui.Groups) { $group.Enabled = -not $Busy }
    $Ui.C.Progress.Visible = $Busy
    $Ui.Form.UseWaitCursor = $Busy
    Update-GuiButtons $Ui
}

function Start-GuiJob($Ui, [string] $Command, [hashtable] $Arguments, [scriptblock] $OnDone) {
    $job = New-GuiJob -Command $Command -Arguments $Arguments
    $job.OnDone = $OnDone
    $Ui.Job = $job
    Set-GuiBusy $Ui $true
}

function Sync-GuiLog($Ui) {
    $line = $null
    $lines = New-Object Collections.Generic.List[string]
    while ($GuiSync.Queue.TryDequeue([ref] $line)) { $lines.Add($line) }
    if ($lines.Count -eq 0) { return }
    $text = ($lines -join "`r`n") + "`r`n"
    $Ui.C.Log.AppendText($text)
    try { [IO.File]::AppendAllText($Ui.LogPath, $text) } catch { }
}

function Show-GuiMessage([string] $Text, [string] $Buttons = 'OK', [string] $Icon = 'Information', [string] $Default = 'Button1') {
    return [string] [Windows.Forms.MessageBox]::Show($Text, 'Jenkins Agent Kurulumu', [Windows.Forms.MessageBoxButtons] $Buttons,
        [Windows.Forms.MessageBoxIcon] $Icon, [Windows.Forms.MessageBoxDefaultButton] $Default)
}

function Invoke-GuiAction($Ui, [scriptblock] $Action) {
    # Olay isleyicilerindeki hatalar formu dusurmesin; kirmizi mesaj ve log.
    try {
        & $Action
    } catch {
        Write-GuiLog "HATA   $($_.Exception.Message)"
        Show-GuiMessage $_.Exception.Message 'OK' 'Error' | Out-Null
    }
}

function Get-SelectedTrustMode($Ui) {
    if ($Ui.C.ModePinned.Checked) { return 'Pinned' }
    if ($Ui.C.ModeInsecure.Checked) { return 'Insecure' }
    return 'Windows'
}

function Set-SelectedTrustMode($Ui, [string] $Mode) {
    $Ui.Suppress = $true
    try {
        $Ui.C.ModeWindows.Checked = ($Mode -eq 'Windows')
        $Ui.C.ModePinned.Checked = ($Mode -eq 'Pinned')
        $Ui.C.ModeInsecure.Checked = ($Mode -eq 'Insecure')
    } finally { $Ui.Suppress = $false }
}

function Select-GuiFolder($Ui, $TextBox, [string] $Description) {
    $dialog = New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description = $Description
    if ($TextBox.Text -and (Test-Path -LiteralPath $TextBox.Text)) { $dialog.SelectedPath = $TextBox.Text }
    if ($dialog.ShowDialog($Ui.Form) -eq [Windows.Forms.DialogResult]::OK) { $TextBox.Text = $dialog.SelectedPath; return $true }
    return $false
}

function Start-UrlTest($Ui) {
    $url = Get-NormalizedJenkinsUrl $Ui.C.Url.Text
    Set-GuiStatus $Ui 'Url' 'Run' 'Kontrol ediliyor...'
    Start-GuiJob $Ui 'Invoke-UrlCheck' @{ Url = $url; InstallDir = $Ui.C.InstallDir.Text.Trim() } { param($Job) Complete-UrlTest $ui $Job }
}

function Complete-UrlTest($Ui, $Job) {
    if (-not $Job.Ok) { Set-GuiTest $Ui 'Url' 'Fail' $Job.Error; return }
    $result = $Job.Value
    $decision = Get-TrustDecision $result (Get-SelectedTrustMode $Ui)
    $info = ''
    if ($result.Info) { $info = "`r`n" + (Format-CertificateInfo $result.Info) }
    if ($decision.Level -eq 'Ask') {
        $question = "$($decision.Message)`r`n$info`r`n`r`nParmak izini Jenkins yoneticisinden dogrulayin. Bu sertifika sabitlensin mi (truststore.p12)?"
        if ((Show-GuiMessage $question 'YesNo' 'Warning' 'Button2') -eq 'Yes') {
            $decision = @{ Level = 'Ok'; Mode = 'Pinned'; Message = 'Sertifika sabitlenecek (truststore.p12).' }
        } else {
            $decision = @{ Level = 'Fail'; Mode = (Get-SelectedTrustMode $Ui); Message = "$($decision.Message) Sabitleme onaylanmadi." }
        }
    }
    $Ui.PinnedCert = $null
    if ($decision.Mode -eq 'Pinned') { $Ui.PinnedCert = $result.Certificate }
    Set-SelectedTrustMode $Ui $decision.Mode
    Set-GuiTest $Ui 'Url' $decision.Level ($decision.Message + $info)
}

function Start-AccountTest($Ui) {
    if ($Ui.C.AccountSystem.Checked) { Set-GuiTest $Ui 'Account' 'Ok' 'SYSTEM hesabi; parola gerekmez.'; return }
    $account = $Ui.C.User.Text.Trim()
    if (-not $account) { throw 'Kullanici adini yazin (DOMAIN\kullanici ya da .\kullanici).' }
    if (Test-IsSystemAccount $account) { throw "SYSTEM icin 'SYSTEM' secenegini kullanin." }
    if (-not $Ui.C.Password.Text) { throw 'Parolayi yazin.' }
    Set-GuiStatus $Ui 'Account' 'Run' 'Kontrol ediliyor...'
    Start-GuiJob $Ui 'Invoke-AccountCheck' @{ Account = $account; Password = $Ui.C.Password.Text } { param($Job) Complete-AccountTest $ui $Job }
}

function Complete-AccountTest($Ui, $Job) {
    if (-not $Job.Ok) { Set-GuiTest $Ui 'Account' 'Fail' $Job.Error; return }
    $result = $Job.Value
    if ($result.Level -ne 'Fail' -and $result.Name) {
        $Ui.Suppress = $true
        try { $Ui.C.User.Text = $result.Name } finally { $Ui.Suppress = $false }
    }
    Set-GuiTest $Ui 'Account' $result.Level $result.Message
}

function Start-WebSocketTest($Ui) {
    $name = $Ui.C.Name.Text.Trim()
    if (-not (Test-AgentName $name)) { throw "Gecersiz node adi: '$name' (harf, rakam, nokta, tire, alt cizgi)." }
    $arguments = @{
        Url = (Get-NormalizedJenkinsUrl $Ui.C.Url.Text); Name = $name; Secret = $Ui.C.Secret.Text
        InstallDir = $Ui.C.InstallDir.Text.Trim(); TrustMode = (Get-SelectedTrustMode $Ui); PinnedCert = [byte[]] $Ui.PinnedCert
    }
    Set-GuiStatus $Ui 'Ws' 'Run' 'Kontrol ediliyor...'
    Start-GuiJob $Ui 'Invoke-WebSocketCheck' $arguments { param($Job) Complete-WebSocketTest $ui $Job }
}

function Complete-WebSocketTest($Ui, $Job) {
    if (-not $Job.Ok) { Set-GuiTest $Ui 'Ws' 'Fail' $Job.Error; return }
    Set-GuiTest $Ui 'Ws' $Job.Value.Level $Job.Value.Message
}

function Get-GuiConfig($Ui) {
    $config = @{
        Url        = (Get-NormalizedJenkinsUrl $Ui.C.Url.Text)
        Name       = $Ui.C.Name.Text.Trim()
        InstallDir = $Ui.C.InstallDir.Text.Trim().TrimEnd('\')
        WorkDir    = $Ui.C.WorkDir.Text.Trim().TrimEnd('\')
        Account    = 'SYSTEM'
        Password   = $null
        JavaMode   = 'Download'
        JavaPath   = $null
        TrustMode  = (Get-SelectedTrustMode $Ui)
        PinnedCert = [byte[]] $Ui.PinnedCert
        Secret     = $Ui.C.Secret.Text
        StopPids   = @()
    }
    if (-not (Test-AgentName $config.Name)) { throw "Gecersiz node adi: '$($config.Name)'." }
    foreach ($path in @($config.InstallDir, $config.WorkDir)) {
        if (-not ($path -match '^[A-Za-z]:\\')) { throw "Klasor tam yerel yol olmali (ornek C:\jenkins): '$path'" }
        Assert-LocalPath $path
    }
    if ($Ui.C.AccountOther.Checked) { $config.Account = $Ui.C.User.Text.Trim(); $config.Password = $Ui.C.Password.Text }
    if ($Ui.C.JavaPath.Checked) {
        $config.JavaMode = 'Path'
        $config.JavaPath = $Ui.C.JavaDir.Text.Trim()
        if (-not $config.JavaPath) { throw 'Java klasorunu secin ya da "Temurin indir" secenegini kullanin.' }
    }
    if (($config.TrustMode -eq 'Pinned') -and -not $config.PinnedCert) { throw 'Sabitlenecek sertifika yok; URL testini tekrar yapin.' }
    return $config
}

function Start-Install($Ui) {
    $Ui.PendingConfig = Get-GuiConfig $Ui
    Set-GuiStatus $Ui 'Install' 'Run' 'Kurulum plani hazirlaniyor...'
    Start-GuiJob $Ui 'Invoke-InstallPlan' @{ Config = $Ui.PendingConfig } { param($Job) Complete-InstallPlan $ui $Job }
}

function Complete-InstallPlan($Ui, $Job) {
    if (-not $Job.Ok) { Set-GuiStatus $Ui 'Install' 'Fail' "Kurulum baslatilamadi: $($Job.Error)"; return }
    $plan = $Job.Value
    $config = $Ui.PendingConfig
    $stop = @()
    foreach ($process in @($plan.Foreign)) {
        $question = "'$($config.Name)' icin bu kurulum disinda baslatilmis bir java sureci calisiyor (PID $($process.Pid)):`r`n`r`n$($process.Command)`r`n`r`nBu surec durdurulsun mu? Durdurulmazsa Jenkins ayni node icin ikinci baglantiyi reddeder ve yeni agent baglanamayabilir."
        if ((Show-GuiMessage $question 'YesNo' 'Warning' 'Button2') -eq 'Yes') { $stop += $process.Pid }
    }
    $config.StopPids = [int[]] $stop
    $config.RemoveTasks = @()
    foreach ($task in @($plan.OtherTasks)) {
        $question = "'$($task.Path)$($task.Name)' gorevi de '$($config.Name)' icin agent baslatiyor:`r`n`r`n$($task.Command)`r`n`r`nBu gorev kaldirilsin mi? Kurulum boyunca devre disi kalir, yeni gorev kaydi basarili olunca silinir; kurulum basarisiz olursa geri acilir."
        if ((Show-GuiMessage $question 'YesNo' 'Warning' 'Button2') -eq 'Yes') {
            $config.RemoveTasks += $task
        } else {
            $plan.Warnings += "'$($task.Path)$($task.Name)' gorevine dokunulmayacak; ayni node icin iki agent olursa Jenkins birini reddeder."
        }
    }
    foreach ($task in $config.RemoveTasks) { $plan.Steps += "'$($task.Path)$($task.Name)' gorevi kaldirilacak (yeni gorev kaydi basarili olunca)." }
    if ($Ui.Tests.Ws -eq 'Proxy') {
        $question = "WebSocket testi uyari verdi:`r`n`r`n$($Ui.Status.Ws.Box.Text)`r`n`r`nAgent bu durumda baglanamayabilir. Yine de kurulsun mu?"
        if ((Show-GuiMessage $question 'YesNo' 'Warning' 'Button2') -ne 'Yes') { Set-GuiStatus $Ui 'Install' $null 'Kurulum iptal edildi.'; return }
    }
    if ((Show-GuiMessage (Format-InstallSummary $plan $config.StopPids) 'YesNo' 'Question' 'Button2') -ne 'Yes') {
        Set-GuiStatus $Ui 'Install' $null 'Kurulum iptal edildi.'
        return
    }
    Set-GuiStatus $Ui 'Install' 'Run' 'Kuruluyor... (Java indirmesi birkac dakika surebilir)'
    Start-GuiJob $Ui 'Invoke-GuiInstall' @{ Config = $config } { param($Job) Complete-Install $ui $Job }
}

function Complete-Install($Ui, $Job) {
    $Ui.PendingConfig = $null
    $installDir = $Ui.C.InstallDir.Text.Trim()
    if ($Job.Ok) {
        Set-GuiStatus $Ui 'Install' 'Ok' "Kurulum tamamlandi. Loglar: $installDir\agent.log, agent-java.log, install-gui.log"
    } else {
        Set-GuiStatus $Ui 'Install' 'Fail' "Kurulum basarisiz: $($Job.Error) Ayrinti alttaki logda."
    }
    Sync-GuiLog $Ui
    if (Test-Path -LiteralPath $installDir) {
        try { Copy-Item -LiteralPath $Ui.LogPath -Destination (Join-Path $installDir 'install-gui.log') -Force } catch { }
    }
}

function Import-ExistingInstall($Ui) {
    # Var olan kurulum alanlari doldurur; secret ve parola okunmaz.
    $existing = Read-ExistingWrapper (Join-Path $DefaultInstallDir 'start-agent.ps1')
    if ($existing.Count -eq 0) { return }
    if ($existing.JenkinsUrl) { $Ui.C.Url.Text = $existing.JenkinsUrl }
    if ($existing.AgentName) { $Ui.C.Name.Text = $existing.AgentName }
    if ($existing.WorkDir) { $Ui.C.WorkDir.Text = $existing.WorkDir }
    if ($existing.JavaExe -and (Test-Path -LiteralPath $existing.JavaExe)) {
        $Ui.C.JavaDir.Text = $existing.JavaExe
        $Ui.C.JavaPath.Checked = $true
    }
    if ($existing.TrustMode -in 'Pinned', 'Insecure') { Set-SelectedTrustMode $Ui $existing.TrustMode }
    $task = Get-ScheduledTask -TaskPath '\' -TaskName (Get-TaskName $existing.AgentName) -ErrorAction SilentlyContinue
    if ($task -and -not (Test-IsSystemAccount $task.Principal.UserId)) {
        $Ui.C.AccountOther.Checked = $true
        $Ui.C.User.Text = $task.Principal.UserId
    }
    Write-GuiLog "Mevcut kurulum bulundu ($DefaultInstallDir), alanlar dolduruldu. Secret bos birakilirsa mevcut secret.txt kullanilir."
}

function New-InstallerForm($Ui) {
    $form = New-Object Windows.Forms.Form
    $form.Text = 'Jenkins Agent Kurulumu'
    $form.Font = New-Object Drawing.Font('Segoe UI', 9)
    $form.StartPosition = 'CenterScreen'
    $form.AutoScroll = $true
    $form.ClientSize = New-Object Drawing.Size(790, [Math]::Min(930, [Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Height - 60))
    $form.MinimumSize = New-Object Drawing.Size(820, 400)
    $Ui.Form = $form
    $c = $Ui.C

    $g1 = Add-GuiControl $form 'GroupBox' 10 6 770 196 @{ Text = '1. Jenkins ve sertifika' }
    Add-GuiControl $g1 'Label' 12 26 110 20 @{ Text = 'Jenkins URL' } | Out-Null
    $c.Url = Add-GuiControl $g1 'TextBox' 125 23 510 23
    $c.TestUrl = Add-GuiControl $g1 'Button' 645 21 110 27 @{ Text = 'Test' }
    Add-GuiControl $g1 'Label' 12 57 110 20 @{ Text = 'Sertifika' } | Out-Null
    $c.ModeWindows = Add-GuiControl $g1 'RadioButton' 125 54 170 22 @{ Text = 'Windows deposu'; Checked = $true }
    $c.ModePinned = Add-GuiControl $g1 'RadioButton' 300 54 140 22 @{ Text = 'Sabitle' }
    $c.ModeInsecure = Add-GuiControl $g1 'RadioButton' 445 54 200 22 @{ Text = 'Kontrol yok (guvensiz)' }
    Add-GuiStatus $Ui $g1 'Url' 12 84 745 104

    $g2 = Add-GuiControl $form 'GroupBox' 10 206 770 112 @{ Text = '2. Agent' }
    Add-GuiControl $g2 'Label' 12 26 110 20 @{ Text = 'Node adi' } | Out-Null
    $c.Name = Add-GuiControl $g2 'TextBox' 125 23 250 23 @{ Text = $env:COMPUTERNAME }
    Add-GuiControl $g2 'Label' 12 55 110 20 @{ Text = 'Kurulum klasoru' } | Out-Null
    $c.InstallDir = Add-GuiControl $g2 'TextBox' 125 52 510 23 @{ Text = $DefaultInstallDir }
    $c.BrowseInstall = Add-GuiControl $g2 'Button' 645 50 110 27 @{ Text = 'Sec...' }
    Add-GuiControl $g2 'Label' 12 84 110 20 @{ Text = 'workDir' } | Out-Null
    $c.WorkDir = Add-GuiControl $g2 'TextBox' 125 81 510 23 @{ Text = $DefaultWorkDir }
    $c.BrowseWork = Add-GuiControl $g2 'Button' 645 79 110 27 @{ Text = 'Sec...' }

    $g3 = Add-GuiControl $form 'GroupBox' 10 322 770 146 @{ Text = '3. Gorev hesabi' }
    $c.AccountSystem = Add-GuiControl $g3 'RadioButton' 125 22 100 22 @{ Text = 'SYSTEM'; Checked = $true }
    $c.AccountOther = Add-GuiControl $g3 'RadioButton' 230 22 150 22 @{ Text = 'Baska hesap' }
    Add-GuiControl $g3 'Label' 12 52 110 20 @{ Text = 'Kullanici' } | Out-Null
    $c.User = Add-GuiControl $g3 'TextBox' 125 49 250 23 @{ Enabled = $false }
    Add-GuiControl $g3 'Label' 385 52 50 20 @{ Text = 'Parola' } | Out-Null
    $c.Password = Add-GuiControl $g3 'TextBox' 440 49 195 23 @{ UseSystemPasswordChar = $true; Enabled = $false }
    $c.TestAccount = Add-GuiControl $g3 'Button' 645 47 110 27 @{ Text = 'Test' }
    Add-GuiControl $g3 'Label' 125 74 520 18 @{ Text = 'DOMAIN\kullanici ya da yerel hesap icin .\kullanici'; ForeColor = [Drawing.Color]::Gray } | Out-Null
    Add-GuiStatus $Ui $g3 'Account' 12 96 745 44

    $g4 = Add-GuiControl $form 'GroupBox' 10 472 770 80 @{ Text = '4. Java' }
    $c.JavaDownload = Add-GuiControl $g4 'RadioButton' 125 20 400 22 @{ Text = "Temurin $JavaVersion indir (onerilen)"; Checked = $true }
    $c.JavaPath = Add-GuiControl $g4 'RadioButton' 12 49 110 22 @{ Text = 'Klasor' }
    $c.JavaDir = Add-GuiControl $g4 'TextBox' 125 48 510 23
    $c.BrowseJava = Add-GuiControl $g4 'Button' 645 46 110 27 @{ Text = 'Sec...' }

    $g5 = Add-GuiControl $form 'GroupBox' 10 556 770 124 @{ Text = '5. Secret ve WebSocket' }
    Add-GuiControl $g5 'Label' 12 26 110 20 @{ Text = 'Secret' } | Out-Null
    $c.Secret = Add-GuiControl $g5 'TextBox' 125 23 510 23 @{ UseSystemPasswordChar = $true }
    $c.TestWs = Add-GuiControl $g5 'Button' 645 21 110 27 @{ Text = 'Test'; Enabled = $false }
    Add-GuiControl $g5 'Label' 125 48 630 18 @{ Text = 'Jenkins > Nodes > <node> sayfasindaki -secret degeri. Bos birakilirsa mevcut secret.txt kullanilir. Once URL testi.'; ForeColor = [Drawing.Color]::Gray } | Out-Null
    Add-GuiStatus $Ui $g5 'Ws' 12 70 745 48

    $c.Progress = Add-GuiControl $form 'ProgressBar' 10 692 530 22 @{ Style = 'Marquee'; Visible = $false }
    $c.Install = Add-GuiControl $form 'Button' 550 688 110 30 @{ Text = 'Kur'; Enabled = $false }
    $c.Close = Add-GuiControl $form 'Button' 670 688 110 30 @{ Text = 'Kapat' }
    Add-GuiStatus $Ui $form 'Install' 10 726 770 36
    $Ui.Status.Install.Box.Text = 'Kur dugmesi URL, hesap ve WebSocket testleri gecince acilir.'
    Add-GuiControl $form 'Label' 10 768 770 18 @{ Text = "Log ($($Ui.LogPath))" } | Out-Null
    $c.Log = Add-GuiControl $form 'TextBox' 10 788 770 136 @{
        ReadOnly = $true; Multiline = $true; ScrollBars = 'Vertical'; Font = New-Object Drawing.Font('Consolas', 8.5)
        BackColor = [Drawing.SystemColors]::Window
    }
    $Ui.Groups = @($g1, $g2, $g3, $g4, $g5)
    return $form
}

function Register-InstallerEvents($Ui) {
    $c = $Ui.C
    $c.TestUrl.Add_Click({ Invoke-GuiAction $ui { Start-UrlTest $ui } })
    $c.TestAccount.Add_Click({ Invoke-GuiAction $ui { Start-AccountTest $ui } })
    $c.TestWs.Add_Click({ Invoke-GuiAction $ui { Start-WebSocketTest $ui } })
    $c.Install.Add_Click({ Invoke-GuiAction $ui { Start-Install $ui } })
    $c.Close.Add_Click({ $ui.Form.Close() })

    $c.Url.Add_TextChanged({ Reset-GuiTest $ui 'Url', 'Ws' })
    $c.InstallDir.Add_TextChanged({ Reset-GuiTest $ui 'Url', 'Ws' })
    $c.Name.Add_TextChanged({ Reset-GuiTest $ui 'Ws' })
    $c.Secret.Add_TextChanged({ Reset-GuiTest $ui 'Ws' })
    $c.User.Add_TextChanged({ Reset-GuiTest $ui 'Account' })
    $c.Password.Add_TextChanged({ Reset-GuiTest $ui 'Account' })
    foreach ($radio in @($c.ModeWindows, $c.ModePinned, $c.ModeInsecure)) {
        $radio.Add_CheckedChanged({
            if ($ui.Suppress -or -not $this.Checked) { return }
            if ($this -eq $ui.C.ModeInsecure) {
                $warning = "Sertifika kontrolu kapanirsa agda araya giren biri Jenkins gibi davranip secret'i ele gecirebilir ve agent'a is (kod) gonderebilir.`r`n`r`nSertifika kontrolu yine de kapatilsin mi?"
                if ((Show-GuiMessage $warning 'YesNo' 'Warning' 'Button2') -ne 'Yes') { Set-SelectedTrustMode $ui 'Windows' }
            }
            Reset-GuiTest $ui 'Url', 'Ws'
        })
    }
    $c.AccountOther.Add_CheckedChanged({
        $other = $ui.C.AccountOther.Checked
        $ui.C.User.Enabled = $other
        $ui.C.Password.Enabled = $other
        if ($other) { Reset-GuiTest $ui 'Account' } elseif (-not $ui.Suppress) { Set-GuiTest $ui 'Account' 'Ok' 'SYSTEM hesabi; parola gerekmez.' }
    })
    $c.BrowseInstall.Add_Click({ Select-GuiFolder $ui $ui.C.InstallDir 'Kurulum klasoru' | Out-Null })
    $c.BrowseWork.Add_Click({ Select-GuiFolder $ui $ui.C.WorkDir 'Calisma klasoru (workDir)' | Out-Null })
    $c.BrowseJava.Add_Click({ if (Select-GuiFolder $ui $ui.C.JavaDir 'Java klasorunu secin (JAVA_HOME veya bin)') { $ui.C.JavaPath.Checked = $true } })
    $c.JavaDir.Add_TextChanged({ if ($ui.C.JavaDir.Text) { $ui.C.JavaPath.Checked = $true } })

    $Ui.Timer.Add_Tick({
        Sync-GuiLog $ui
        $job = $ui.Job
        if ((-not $job) -or (-not $job.Handle.IsCompleted)) { return }
        $ui.Job = $null
        $result = Complete-GuiJob $job
        Sync-GuiLog $ui
        Set-GuiBusy $ui $false
        Invoke-GuiAction $ui { & $job.OnDone $result }
        Update-GuiButtons $ui
    })
    $Ui.Form.Add_FormClosing({
        if (-not $ui.Job) { return }
        if ($ui.Job.Command -eq 'Invoke-GuiInstall') {
            Show-GuiMessage 'Kurulum suruyor, bitmesini bekleyin. Yarida kesilirse kurulum eksik kalir.' 'OK' 'Warning' | Out-Null
            $_.Cancel = $true
            return
        }
        # Test ya da plan: degisiklik yapmaz; bloklamadan durdurulur, form hemen kapanir.
        [void] $ui.Job.PowerShell.BeginStop($null, $null)
        $ui.Job = $null
    })
}

function Show-InstallerForm {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
    Initialize-GuiHelper
    $ui = @{
        C = @{}; Status = @{}; Tests = @{ Url = $null; Account = $null; Ws = $null }
        PinnedCert = $null; Job = $null; Suppress = $false; PendingConfig = $null
        LogPath = (Join-Path $env:TEMP 'install-gui.log')
        Timer = (New-Object Windows.Forms.Timer)
    }
    $ui.Timer.Interval = 200
    $form = New-InstallerForm $ui
    Register-InstallerEvents $ui
    Write-GuiLog "Form acildi. Log dosyasi: $($ui.LogPath)"
    try { Import-ExistingInstall $ui } catch { Write-GuiLog "UYARI  Mevcut kurulum okunamadi: $($_.Exception.Message)" }
    Set-GuiTest $ui 'Account' 'Ok' 'SYSTEM hesabi; parola gerekmez.'
    if ($ui.C.AccountOther.Checked) { Reset-GuiTest $ui 'Account' }
    $ui.Timer.Start()
    try {
        [void] $form.ShowDialog()
    } finally {
        $ui.Timer.Stop()
        Sync-GuiLog $ui
        $form.Dispose()
    }
}

function Restart-Gui([string] $Reason) {
    Write-Host "$Reason; script yeni bir Windows PowerShell penceresinde aciliyor..." -ForegroundColor Yellow
    $start = @{ FilePath = 'powershell.exe'; ArgumentList = (Get-GuiRelaunchArgument $PSCommandPath $ScriptUrl) }
    if (-not (Test-IsAdmin)) { $start.Verb = 'RunAs' }
    try {
        Start-Process @start
    } catch {
        throw "$Reason ve script yeniden acilamadi ($($_.Exception.Message)). Windows PowerShell'i 'Yonetici olarak calistir' ile acip komutu tekrar calistirin."
    }
}
function Main {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $reason = Get-RelaunchReason
    if ($reason) {
        Restart-Gui $reason
        return
    }
    Show-InstallerForm
}

# -LoadOnly ya da dot-source ile sadece fonksiyonlar yuklenir; -File, & ve irm | iex ile form acilir.
if ((-not $LoadOnly) -and ($MyInvocation.InvocationName -ne '.')) {
    try {
        Main
    } catch {
        Write-Host ("HATA: {0}" -f $_.Exception.Message) -ForegroundColor Red
        try { [Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Jenkins Agent Kurulumu', 'OK', 'Error') | Out-Null } catch { }
        if ($PSCommandPath) { exit 1 }
    }
}
