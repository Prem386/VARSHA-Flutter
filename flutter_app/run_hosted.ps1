# Plain $args avoids PowerShell [CmdletBinding()]/[Parameter()] colliding with Flutter flags like -d and -v.
$flutterArgs = @($args)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ponytail: duplicate small loader in both scripts to avoid creating an extra helper file
$envFile = Join-Path $PSScriptRoot '.env.local'
$requiredKeys = @('SUPABASE_URL', 'SUPABASE_PUBLISHABLE_KEY', 'HOSTED_API_BASE_URL')

function Write-ScriptError {
    param([string]$Message)
    [Console]::Error.WriteLine($Message)
}

function Test-ValidHttpsUrl {
    param([string]$RawUrl)
    $cleaned = $RawUrl.Trim().TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($cleaned)) {
        return $false
    }
    $uri = $null
    if (-not [System.Uri]::TryCreate($cleaned, [System.UriKind]::Absolute, [ref]$uri)) {
        return $false
    }
    return (
        $uri.Scheme -eq 'https' -and
        -not [string]::IsNullOrWhiteSpace($uri.Host) -and
        [string]::IsNullOrEmpty($uri.UserInfo) -and
        [string]::IsNullOrEmpty($uri.Query) -and
        [string]::IsNullOrEmpty($uri.Fragment)
    )
}

function Test-IsForbiddenSupabaseKey {
    param([string]$Key)
    $trimmed = $Key.Trim()
    if ($trimmed -match '^sb_secret_' -or $trimmed -match 'service_role') {
        return $true
    }
    $jwtParts = $trimmed -split '\.'
    if ($jwtParts.Count -eq 3) {
        try {
            $payload = $jwtParts[1].Replace('-', '+').Replace('_', '/')
            switch ($payload.Length % 4) {
                2 { $payload += '==' }
                3 { $payload += '=' }
            }
            $json = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payload))
            $obj = $json | ConvertFrom-Json
            if ($null -ne $obj -and $obj.PSObject.Properties['role'] -and $obj.role -eq 'service_role') {
                return $true
            }
        } catch {
            # Non-JWT or unreadable payload; not rejected by JWT role inspection.
        }
    }
    return $false
}

if (-not (Test-Path -LiteralPath $envFile -PathType Leaf)) {
    Write-ScriptError "Missing configuration file: $envFile"
    exit 1
}

$config = @{}
$lineNumber = 0
foreach ($rawLine in (Get-Content -LiteralPath $envFile -Encoding UTF8)) {
    $lineNumber++
    $line = $rawLine.Trim()
    if (-not $line -or $line.StartsWith('#')) {
        continue
    }
    $parts = $line -split '=', 2
    if ($parts.Count -ne 2) {
        Write-ScriptError "Malformed entry in .env.local at line $lineNumber (expected KEY=VALUE)."
        exit 1
    }
    $key = $parts[0].Trim()
    $val = $parts[1].Trim()
    if (-not $key) {
        Write-ScriptError "Empty key in .env.local at line $lineNumber."
        exit 1
    }
    if ($val.Length -ge 2 -and (
        ($val.StartsWith('"') -and $val.EndsWith('"')) -or
        ($val.StartsWith("'") -and $val.EndsWith("'"))
    )) {
        $val = $val.Substring(1, $val.Length - 2).Trim()
    }
    $config[$key] = $val
}

$missing = @($requiredKeys | Where-Object { -not $config.ContainsKey($_) -or [string]::IsNullOrWhiteSpace($config[$_]) })
if ($missing.Count -gt 0) {
    Write-ScriptError "Missing or empty required key(s) in .env.local: $($missing -join ', ')"
    exit 1
}

foreach ($urlKey in @('SUPABASE_URL', 'HOSTED_API_BASE_URL')) {
    if (-not (Test-ValidHttpsUrl $config[$urlKey])) {
        Write-ScriptError "Invalid $urlKey in .env.local: must be an absolute https:// URL with no userinfo, query, or fragment."
        exit 1
    }
}

if (Test-IsForbiddenSupabaseKey $config['SUPABASE_PUBLISHABLE_KEY']) {
    Write-ScriptError 'Rejected SUPABASE_PUBLISHABLE_KEY: secret/service_role keys must never be embedded in the Flutter client.'
    exit 1
}

if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
    Write-ScriptError 'Flutter CLI not found on PATH.'
    exit 1
}

$hostedUrl = $config['HOSTED_API_BASE_URL']
$dartDefines = @(
    "--dart-define=SUPABASE_URL=$($config['SUPABASE_URL'])",
    "--dart-define=SUPABASE_PUBLISHABLE_KEY=$($config['SUPABASE_PUBLISHABLE_KEY'])",
    "--dart-define=HOSTED_API_BASE_URL=$hostedUrl",
    "--dart-define=API_BASE_URL=$hostedUrl"
)

Write-Host "Loaded $($requiredKeys -join ', ') from .env.local (API_BASE_URL set to HOSTED_API_BASE_URL)."
Write-Host 'Note: Saved backend preferences in SharedPreferences override compile-time defaults; existing installs may still need to switch to Hosted in Settings.'
Write-Host 'Starting flutter run...'

Push-Location -LiteralPath $PSScriptRoot
try {
    & flutter run @dartDefines @flutterArgs
    $exitCode = $LASTEXITCODE
} finally {
    Pop-Location
}

if ($exitCode -ne 0) {
    Write-ScriptError "flutter run failed with exit code $exitCode."
    exit $exitCode
}
