$ErrorActionPreference = 'Stop'
$null = [Reflection.Assembly]::LoadWithPartialName('System.Security')
$hex = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'token.dpapi')).Trim()
$bytes = [byte[]]::new($hex.Length / 2)
for ($offset = 0; $offset -lt $bytes.Length; $offset++) {
    $bytes[$offset] = [Convert]::ToByte($hex.Substring($offset * 2, 2), 16)
}
$clear = [Security.Cryptography.ProtectedData]::Unprotect(
    $bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
try {
    $token = [Text.Encoding]::Unicode.GetString($clear)
    if ($token -notmatch '^sk-rtx-[0-9a-f]{64}$') { throw 'Invalid provider credential.' }
    [Console]::WriteLine($token)
} finally {
    [Array]::Clear($clear, 0, $clear.Length)
}
