$ErrorActionPreference='Stop'
function Save-Pem([string]$Label,[byte[]]$Bytes,[string]$Path) {
    $data=[Convert]::ToBase64String($Bytes,[Base64FormattingOptions]::InsertLineBreaks)
    [IO.File]::WriteAllText($Path,"-----BEGIN $Label-----"+[char]10+$data+[char]10+"-----END $Label-----"+[char]10,[Text.Encoding]::ASCII)
}
$dir=$PSScriptRoot
if (!(Test-Path -LiteralPath (Join-Path $dir 'local-token.dpapi'))) {
    $random=[byte[]]::new(32)
    $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($random)
    $secret=([BitConverter]::ToString($random)).Replace('-','').ToLowerInvariant()
    $null=[Reflection.Assembly]::LoadWithPartialName('System.Security')
    $blob=[Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::Unicode.GetBytes($secret),$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
    $hex=([BitConverter]::ToString($blob)).Replace('-','').ToLowerInvariant()
    [IO.File]::WriteAllText((Join-Path $dir 'local-token.dpapi'),$hex,[Text.Encoding]::ASCII)
    [Array]::Clear($random,0,$random.Length)
}
if (!(Test-Path -LiteralPath (Join-Path $dir 'loopback-ca.crt'))) {
    $caKey=[Security.Cryptography.RSA]::Create(3072)
    $serverKey=[Security.Cryptography.RSA]::Create(2048)
    $sha=[Security.Cryptography.HashAlgorithmName]::SHA256
    $pad=[Security.Cryptography.RSASignaturePadding]::Pkcs1
    $request=[Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Codex Local Gateway CA',$caKey,$sha,$pad)
    $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true,$true,0,$true))
    $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new([Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign,$true))
    $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension]::new($request.PublicKey,$false))
    $now=[DateTimeOffset]::UtcNow
    $ca=$request.CreateSelfSigned($now.AddMinutes(-10),$now.AddYears(5))
    $server=[Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=localhost',$serverKey,$sha,$pad)
    $names=[Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
    $names.AddIpAddress([Net.IPAddress]::Loopback)
    $names.AddDnsName('localhost')
    $server.CertificateExtensions.Add($names.Build())
    $server.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false,$false,0,$true))
    $usages=[Security.Cryptography.OidCollection]::new()
    $null=$usages.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
    $server.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($usages,$true))
    $serial=[byte[]]::new(16)
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($serial)
    $leaf=$server.Create($ca,$now.AddMinutes(-5),$now.AddYears(4),$serial)
    Save-Pem 'PRIVATE KEY' ($serverKey.ExportPkcs8PrivateKey()) (Join-Path $dir 'loopback.key')
    Save-Pem 'CERTIFICATE' ($leaf.Export('Cert')) (Join-Path $dir 'loopback.crt')
    Save-Pem 'CERTIFICATE' ($ca.Export('Cert')) (Join-Path $dir 'loopback-ca.crt')
    $caKey.Dispose()
    $serverKey.Dispose()
}
$rtx=Join-Path (Split-Path (Split-Path $dir)) 'outputs\rtx-host-root-ca.crt'
$loopCa=[IO.File]::ReadAllText((Join-Path $dir 'loopback-ca.crt')).Trim()+[char]10
if (Test-Path -LiteralPath $rtx) {
    $bundle=[IO.File]::ReadAllText($rtx).Trim()+[char]10+$loopCa
} else {
    $bundle=$loopCa
}
[IO.File]::WriteAllText((Join-Path $dir 'codex-ca-bundle.pem'),$bundle,[Text.Encoding]::ASCII)
Write-Output 'GATEWAY_TLS_READY'
