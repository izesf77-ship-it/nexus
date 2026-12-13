# Nexus MLS end-to-end harness runner (Windows host).
#
# Reproduces the full Stage-3 style proof: two or more *independent* Rust clients
# (nexus-crypto-cli, one OS process per MLS operation, separate encrypted state
# files) talk to the Go delivery server over real HTTP + WebSocket with
# PostgreSQL behind it.
#
# Covered by the Go tests this script runs:
#   TestE2E_Go_Postgres_WS_MLS              full two-client flow: group create, add,
#                                           epoch agreement, encrypt/decrypt through
#                                           HTTP+WS, idempotent resend, ACK +
#                                           delivery receipts, server restart, WS
#                                           reconnect with sync recovery, second
#                                           device of the same user, revocation.
#   TestE2E_MLS_DuplicateCommit             replayed commit / replayed ciphertext are
#                                           rejected by MLS without epoch corruption.
#   TestE2E_MLS_ConflictingCommits          two commits from one epoch are rejected and
#                                           the forked group is detected (no silent merge).
#   TestE2E_RealPocServerProcess            same proof against the real cmd/poc-delivery
#                                           binary, including a real OS process restart.
#   TestE2E_MLS_WSACKDeliveryReceipt        regression test for the socket ACK
#                                           receipt contract: an ACK over
#                                           /poc/v1/ws must write delivery_state
#                                           and fan out chat.delivered to the
#                                           sender (fixed in api.go handleWS).
#
# Usage:
#   .\scripts\e2e-mls.ps1                 # full suite; all tests must PASS
#   .\scripts\e2e-mls.ps1 -RecreateDb     # drop and re-create the dedicated database
#   .\scripts\e2e-mls.ps1 -Run 'TestE2E_Go_Postgres_WS_MLS' -Verbose
#   .\scripts\e2e-mls.ps1 -Dsn 'postgres://postgres@127.0.0.1:55432/nexus_e2e?sslmode=disable'
#                                         # use an already-migrated exclusive database
#                                         # (tests TRUNCATE it!)
#
# Requirements: .tools/go (Go 1.26+), .tools/pg (PostgreSQL 17 binaries), cargo,
# and a Rust toolchain able to build crates/nexus-crypto.

[CmdletBinding()]
param(
    [string]$Dsn = '',
    [int]$Port = 55432,
    [string]$Database = 'nexus_e2e',
    [string]$PgUser = 'postgres',
    [string]$Run = 'TestE2E',
    [string]$CliPath = '',
    [switch]$ExcludeKnownProductBug,
    [switch]$RecreateDb,
    [switch]$SkipCargoBuild,
    [switch]$SkipServerBuild
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root

function Write-Step([string]$text) {
    Write-Host ''
    Write-Host "=== $text ===" -ForegroundColor Cyan
}

function Invoke-Checked([string]$file, [string[]]$arguments, [string]$what) {
    Write-Host "> $file $($arguments -join ' ')" -ForegroundColor DarkGray
    & $file @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$what failed (exit $LASTEXITCODE)"
    }
}

try {
    # ------------------------------------------------------------------
    # Tool paths and Go environment (everything stays inside .tools/).
    # ------------------------------------------------------------------
    $goBin = Join-Path $root '.tools/go/bin/go.exe'
    $cargo = 'cargo'
    $pgHome = Join-Path $root '.tools/pg/dist/pgsql'
    $psql = Join-Path $pgHome 'bin/psql.exe'
    $pgIsReady = Join-Path $pgHome 'bin/pg_isready.exe'
    $pgCtl = Join-Path $pgHome 'bin/pg_ctl.exe'
    $pgData = Join-Path $root '.tools/pg/data'
    $pgLog = Join-Path $root '.tools/pg/pg.log'
    $tmp = Join-Path $root '.tools/tmp'
    $gocache = Join-Path $root '.tools/gocache'
    $gopath = Join-Path $root '.tools/gopath'
    $logDir = Join-Path $root '.tools'
    $testLog = Join-Path $logDir 'e2e-mls.log'

    foreach ($p in @($goBin, $psql)) {
        if (-not (Test-Path $p)) { throw "missing required tool: $p" }
    }
    New-Item -ItemType Directory -Force -Path $tmp, $gocache, $gopath | Out-Null

    $env:GOPATH = $gopath
    $env:GOCACHE = $gocache
    $env:GOTMPDIR = $tmp
    $env:TMP = $tmp
    $env:TEMP = $tmp
    $env:GOFLAGS = ''

    # ------------------------------------------------------------------
    # 1. PostgreSQL 17 on 127.0.0.1:$Port (from .tools/pg).
    # ------------------------------------------------------------------
    if (-not $Dsn) {
        Write-Step "PostgreSQL on 127.0.0.1:$Port"
        & $pgIsReady -h 127.0.0.1 -p $Port -q
        if ($LASTEXITCODE -ne 0) {
            Write-Host 'PostgreSQL not reachable, starting .tools/pg cluster...'
            $ctlOut = Join-Path $logDir 'pg-ctl.out.log'
            $ctlErr = Join-Path $logDir 'pg-ctl.err.log'
            $pgArgs = @('-D', $pgData, '-l', $pgLog, '-o', "-p $Port", '-w', '-t', '60', 'start')
            Start-Process -FilePath $pgCtl -ArgumentList $pgArgs -NoNewWindow -Wait -RedirectStandardOutput $ctlOut -RedirectStandardError $ctlErr | Out-Null
            $ready = $false
            for ($i = 0; $i -lt 120; $i++) {
                & $pgIsReady -h 127.0.0.1 -p $Port -q
                if ($LASTEXITCODE -eq 0) { $ready = $true; break }
                Start-Sleep -Milliseconds 250
            }
            if (-not $ready) {
                throw "PostgreSQL did not become ready on port $Port; see $pgLog"
            }
            Write-Host 'PostgreSQL started.'
        } else {
            Write-Host 'PostgreSQL already running.'
        }

        # ------------------------------------------------------------------
        # 2. Dedicated database with all migrations applied. The Go tests
        #    TRUNCATE their tables, so this database must not be shared with a
        #    live server or another test binary.
        # ------------------------------------------------------------------
        Write-Step "Database '$Database'"
        $env:PGCLIENTENCODING = 'UTF8'
        if ($RecreateDb) {
            Write-Host "Dropping and recreating $Database..."
            Invoke-Checked $psql @('-h', '127.0.0.1', '-p', "$Port", '-U', $PgUser, '-d', 'postgres',
                '-v', 'ON_ERROR_STOP=1', '-c', "DROP DATABASE IF EXISTS `"$Database`" WITH (FORCE)") 'drop database'
        }
        $exists = (& $psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -Atc "SELECT count(*) FROM pg_database WHERE datname='$Database'").Trim()
        if ($exists -eq '0') {
            Invoke-Checked $psql @('-h', '127.0.0.1', '-p', "$Port", '-U', $PgUser, '-d', 'postgres',
                '-v', 'ON_ERROR_STOP=1', '-c', "CREATE DATABASE `"$Database`"") "create database $Database"
        }
        $migrated = (& $psql -h 127.0.0.1 -p $Port -U $PgUser -d $Database -Atc "SELECT count(*) FROM pg_tables WHERE schemaname='public' AND tablename='users'").Trim()
        if ($migrated -ne '1') {
            Write-Host 'Applying migrations (goose Up sections) in order...'
            $files = Get-ChildItem (Join-Path $root 'migrations') -Filter '*.sql' | Sort-Object Name
            foreach ($file in $files) {
                $lines = [System.IO.File]::ReadAllLines($file.FullName, [System.Text.Encoding]::UTF8)
                $downAt = -1
                for ($i = 0; $i -lt $lines.Count; $i++) {
                    if ($lines[$i] -match '^-- \+goose Down') { $downAt = $i; break }
                }
                if ($downAt -ge 0) { $up = $lines[0..($downAt - 1)] } else { $up = $lines }
                $up | & $psql -h 127.0.0.1 -p $Port -U $PgUser -d $Database -v ON_ERROR_STOP=1 -q -f -
                if ($LASTEXITCODE -ne 0) {
                    throw "migration $($file.Name) failed; re-run with -RecreateDb"
                }
                Write-Host "  applied $($file.Name)"
            }
        } else {
            Write-Host "Database $Database already migrated."
        }
        # `${Database}` needs braces: PowerShell would otherwise parse the '?'
        # that follows it as part of the variable name.
        $Dsn = "postgres://$PgUser@127.0.0.1:$Port/${Database}?sslmode=disable"
    } else {
        Write-Host "Using caller-provided DSN (tests truncate this database): $Dsn"
    }
    $env:NEXUS_TEST_DATABASE_URL = $Dsn

    # ------------------------------------------------------------------
    # 3. Rust CLI + Go server binaries.
    # ------------------------------------------------------------------
    Write-Step 'Build Rust clients'
    if ($SkipCargoBuild) {
        Write-Host 'skipped (-SkipCargoBuild)'
    } else {
        Invoke-Checked $cargo @('build', '-p', 'nexus-crypto', '--bin', 'nexus-crypto-cli') 'cargo build'
    }
    $cliName = 'nexus-crypto-cli'
    if ($env:OS -eq 'Windows_NT') { $cliName = 'nexus-crypto-cli.exe' }
    # A caller that builds the CLI into an isolated target dir (e.g. the stage-15
    # orchestrator with CARGO_TARGET_DIR=.tools/stage15/cargo-target) passes the
    # exact binary here; the default remains the historical target/debug path.
    if ($CliPath) {
        if (-not (Test-Path $CliPath)) { throw "nexus-crypto-cli not found at the provided -CliPath: $CliPath" }
        $cliPath = (Resolve-Path $CliPath).Path
    } else {
        $cliPath = Join-Path $root "target/debug/$cliName"
    }
    if (-not (Test-Path $cliPath)) { throw "nexus-crypto-cli not found at $cliPath" }
    $env:NEXUS_CRYPTO_CLI = $cliPath
    Write-Host "NEXUS_CRYPTO_CLI=$cliPath"

    Write-Step 'Build real POC server (cmd/poc-delivery)'
    if ($SkipServerBuild) {
        Write-Host 'skipped (-SkipServerBuild)'
    } else {
        $serverName = 'poc-delivery'
        if ($env:OS -eq 'Windows_NT') { $serverName = 'poc-delivery.exe' }
        $serverPath = Join-Path $root "bin/$serverName"
        New-Item -ItemType Directory -Force -Path (Join-Path $root 'bin') | Out-Null
        Invoke-Checked $goBin @('build', '-o', $serverPath, './cmd/poc-delivery') 'go build poc-delivery'
        $env:NEXUS_E2E_SERVER_BIN = $serverPath
        Write-Host "NEXUS_E2E_SERVER_BIN=$serverPath"
    }

    # ------------------------------------------------------------------
    # 4. Run the Go end-to-end tests.
    # ------------------------------------------------------------------
    Write-Step 'Run Go E2E tests'
    if ($ExcludeKnownProductBug) {
        Write-Host 'NOTE: -ExcludeKnownProductBug is obsolete (the socket ACK receipt bug is fixed); running everything.' -ForegroundColor Yellow
    }
    $testArgs = @('test', './internal/poc/delivery', '-run', $Run, '-count=1', '-v')
    Write-Host "> $goBin $($testArgs -join ' ')" -ForegroundColor DarkGray
    # Native stderr (test log lines go to os.Stderr) must not turn into
    # terminating NativeCommandError records under ErrorActionPreference=Stop.
    $previousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $goBin @testArgs 2>&1 | Tee-Object -FilePath $testLog
    $code = $LASTEXITCODE
    $ErrorActionPreference = $previousEap

    Write-Host ''
    Write-Host "E2E log: $testLog"
    if ($code -eq 0) {
        Write-Host 'ALL EXECUTED E2E TESTS PASSED' -ForegroundColor Green
    } else {
        Write-Host 'E2E FAILED -- see the failing assertion above.' -ForegroundColor Red
    }
    exit $code
}
finally {
    Pop-Location
}
