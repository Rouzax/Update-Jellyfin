#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

<#
.SYNOPSIS
    Tests for lock ownership and rollback reporting in Update-Jellyfin.ps1.

.DESCRIPTION
    Update-Jellyfin.ps1 runs an update as soon as it is loaded, so the suite
    evaluates the functions under test from the parsed file instead of
    dot-sourcing it. The main flow, the lock and the rollback run for real.
    Windows commands and the unrelated pipeline steps are stubbed, so the suite
    has no side effects and also runs where services and robocopy do not exist.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
    Justification = 'Stubs must match the names in the production script')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
    Justification = 'Stubs must match the names in the production script')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
    Justification = 'Start-Sleep is stubbed to keep the suite fast')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'The functions under test read these variables from the calling scope')]
param()

BeforeAll {
    Set-StrictMode -Version Latest

    $scriptPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Update-Jellyfin.ps1'
    $targets = @('ExitCode', 'Enter-UpdateLock', 'Exit-UpdateLock', 'Restore-FromBackup', 'Invoke-JellyfinUpdate')

    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $scriptPath, [ref]$null, [ref]$null)

    $found = $ast.FindAll({
            param($node)
            ($node -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
            $node -is [System.Management.Automation.Language.TypeDefinitionAst]) -and
            $node.Name -in $targets
        }, $true)

    $missing = $targets | Where-Object { $_ -notin $found.Name }
    if ($missing) {
        throw "Definitions not found in Update-Jellyfin.ps1: $($missing -join ', ')"
    }

    # One script block, because functions can only resolve the ExitCode enum
    # when it is compiled together with them.
    . ([scriptblock]::Create($found.Extent.Text -join "`n"))

    function Write-UpdateLog { param([string]$Message, [string]$Level) $Script:Log += "[$Level] $Message" }
    function Send-PushoverNotification {
        param([string]$Type, [string]$Title, [string]$Message, [string]$Url, [string]$UrlTitle)
        $Script:Sent += [pscustomobject]@{ Type = $Type; Title = $Title; Message = $Message; Link = "$UrlTitle $Url" }
    }
    function Initialize-Logging { }
    function Start-Sleep { }
    function Test-PreFlightChecks { $true }
    function Get-InstalledVersion { '1.0.0' }
    function Get-LatestRelease { [pscustomobject]@{ Version = '2.0.0'; Tag = 'v2.0.0' } }
    function Compare-SemanticVersion { $true }
    function Get-PortableZip { @{ TempDir = $null; ZipPath = 'update.zip' } }
    function New-InstallationBackup { $Script:BackupDir }
    function Install-JellyfinUpdate { $Script:InstallResult }
    function Test-JellyfinHealth { $Script:HealthResult }
    function Stop-JellyfinService { if (@($Script:Log) -match 'ROLLING BACK' -and $Script:StopThrows) { throw 'stop crashed' }; $true }
    function Start-JellyfinService { $Script:StartResults.Dequeue() }
    function robocopy { $global:LASTEXITCODE = $Script:RobocopyExit }
}

Describe 'Invoke-JellyfinUpdate' {

    BeforeEach {
        $Script:Log = @()
        $Script:Sent = @()
        $Script:LogFile = Join-Path $TestDrive 'test.log'
        $Script:LockFile = Join-Path $TestDrive 'update.lock'
        $Script:BackupDir = "$TestDrive"
        $Script:InstallResult = $true
        $Script:HealthResult = $true
        $Script:StopThrows = $false
        $Script:RobocopyExit = 1
        $Script:StartResults = [System.Collections.Queue]::new(@($true, $true))
        $LogDirectory = "$TestDrive"
        $InstallPath = "$TestDrive"
        $Force = $false
        Set-Content $Script:LogFile ''
        Remove-Item $Script:LockFile -ErrorAction SilentlyContinue
    }

    Context 'lock ownership' {

        It 'leaves the lock of another run in place when it is refused' {
            Set-Content $Script:LockFile '4242' -NoNewline
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 1
            Get-Content $Script:LockFile -Raw | Should -Be '4242'
        }

        It 'logs the exit code it returns when it is refused' {
            Set-Content $Script:LockFile '4242'
            Invoke-JellyfinUpdate | Out-Null
            $Script:Log -match 'Exit code: ConcurrentRun \(1\)' | Should -HaveCount 1
            $Script:Sent | Should -HaveCount 0
        }

        It 'removes its own lock after a run' {
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 0
            Test-Path $Script:LockFile | Should -BeFalse
        }
    }

    Context 'rollback reporting' {

        It 'reports a rollback that worked' {
            $Script:InstallResult = $false
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 7
            $Script:Sent.Type | Should -Be 'Rollback'
        }

        It 'reports a failed restore after a failed install' {
            $Script:InstallResult = $false
            $Script:RobocopyExit = 8
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 9
            $Script:Sent.Type | Should -Be 'Failed'
            $Script:Sent.Title | Should -Be 'Jellyfin rollback FAILED'
        }

        It 'reports a service that stays down after a failed start' {
            $Script:StartResults = [System.Collections.Queue]::new(@($false, $false))
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 9
            $Script:Sent.Type | Should -Be 'Failed'
        }

        It 'reports a failed restore after a failed health check' {
            $Script:HealthResult = $false
            $Script:RobocopyExit = 8
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 9
            $Script:Sent.Type | Should -Be 'Failed'
        }

        It 'reports a failed restore after an unhandled exception' {
            $Script:StartResults = [System.Collections.Queue]::new()
            $Script:RobocopyExit = 8
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 9
            $Script:Sent.Type | Should -Be 'Failed'
        }

        It 'reports a rollback that crashes while stopping the service' {
            $Script:InstallResult = $false
            $Script:StopThrows = $true
            Invoke-JellyfinUpdate | Select-Object -Last 1 | Should -Be 9
            $Script:Sent.Type | Should -Be 'Failed'
        }
    }
}
