<#
.SYNOPSIS
    Creates the throwaway certificates the curl probes use: a trusted test CA, an untrusted CA, server
    certificates signed by each, and a client certificate.

.DESCRIPTION
    Everything is generated with .NET, so no OpenSSL is needed. The files are for tests only: the keys are
    written unencrypted (the client PFX uses the password in -PfxPassword), and nothing here should be
    trusted outside a disposable container.

    Writes to -OutputDirectory:
      ca.pem / ca.cer                  the test CA, which the probes install in the container's Root store
      untrusted-ca.pem                 a CA that is never installed
      server.pem / server.key          *.curl.test, signed by the test CA
      untrusted.pem / untrusted.key    *.curl.test, signed by the untrusted CA
      client.pem / client.key / client.p12   a client-authentication certificate signed by the test CA

    No certificate has a CRL or OCSP URL, so the probes show how Schannel's revocation check treats a
    private CA with no revocation endpoints.

.PARAMETER OutputDirectory
    Where to write the files. Created if missing.

.PARAMETER PfxPassword
    The password of client.p12.

.EXAMPLE
    ./tests/curl/New-CurlTestPki.ps1 -OutputDirectory $env:TEMP/curl-pki
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PfxPassword', Justification = 'A throwaway password for the test client PFX, which is written to a disposable test directory')]
param(
    [Parameter(Mandatory)]
    [string] $OutputDirectory,

    [string] $PfxPassword = 'probe'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$null = New-Item -ItemType Directory -Force -Path $OutputDirectory
$out = (Resolve-Path -LiteralPath $OutputDirectory).ProviderPath

$hash = [System.Security.Cryptography.HashAlgorithmName]::SHA256
$padding = [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
$now = [DateTimeOffset]::UtcNow.AddMinutes(-10)

function Get-TestCa {
    param([string] $Name)
    $key = [System.Security.Cryptography.RSA]::Create(2048)
    $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$Name, O=windows-nano-baseimages tests", $key, $hash, $padding)
    $req.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
    $req.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
            [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]'KeyCertSign, CrlSign', $true))
    $req.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension]::new($req.PublicKey, $false))
    $req.CreateSelfSigned($now, $now.AddDays(30))
}

function Get-TestLeaf {
    param(
        [System.Security.Cryptography.X509Certificates.X509Certificate2] $Issuer,
        [string] $Name,
        [string[]] $DnsNames,
        [string] $Eku
    )
    $key = [System.Security.Cryptography.RSA]::Create(2048)
    $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$Name", $key, $hash, $padding)
    $req.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false, $false, 0, $true))
    $req.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
            [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]'DigitalSignature, KeyEncipherment', $true))
    $oids = [System.Security.Cryptography.OidCollection]::new()
    $null = $oids.Add([System.Security.Cryptography.Oid]::new($Eku))
    $req.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids, $false))
    if ($DnsNames) {
        $san = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
        foreach ($d in $DnsNames) { $san.AddDnsName($d) }
        $req.CertificateExtensions.Add($san.Build())
    }
    $serial = [byte[]]::new(16)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($serial)
    $serial[0] = $serial[0] -band 0x7f
    $cert = $req.Create($Issuer, $now, $now.AddDays(30), $serial)
    [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::CopyWithPrivateKey($cert, $key)
}

function Write-Pem {
    param($Cert, [string] $Base)
    Set-Content -LiteralPath (Join-Path $out "$Base.pem") -Value $Cert.ExportCertificatePem() -NoNewline
    if ($Cert.HasPrivateKey) {
        $pem = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Cert).ExportPkcs8PrivateKeyPem()
        Set-Content -LiteralPath (Join-Path $out "$Base.key") -Value $pem -NoNewline
    }
}

$serverNames = @('server.curl.test', 'proxy.curl.test', 'mtls.curl.test', 'xn--bcher-kva.curl.test')
$clientAuth = '1.3.6.1.5.5.7.3.2'
$serverAuth = '1.3.6.1.5.5.7.3.1'

$ca = Get-TestCa -Name 'curl probe test CA'
$untrustedCa = Get-TestCa -Name 'curl probe untrusted CA'
Write-Pem $ca 'ca'
[IO.File]::WriteAllBytes((Join-Path $out 'ca.cer'), $ca.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
Write-Pem $untrustedCa 'untrusted-ca'

Write-Pem (Get-TestLeaf -Issuer $ca -Name 'server.curl.test' -DnsNames $serverNames -Eku $serverAuth) 'server'
Write-Pem (Get-TestLeaf -Issuer $untrustedCa -Name 'server.curl.test' -DnsNames $serverNames -Eku $serverAuth) 'untrusted'
$client = Get-TestLeaf -Issuer $ca -Name 'curl probe client' -Eku $clientAuth
Write-Pem $client 'client'
[IO.File]::WriteAllBytes((Join-Path $out 'client.p12'),
    # 3DES and SHA-1, the PKCS#12 encryption every Windows version can import (ltsc2019 included)
    $client.ExportPkcs12([System.Security.Cryptography.X509Certificates.Pkcs12ExportPbeParameters]::Pkcs12TripleDesSha1, $PfxPassword))

Get-ChildItem -LiteralPath $out | Select-Object Name, Length
