# Use a new directory on local NTFS owned by the disposable runner.
. (Join-Path $PSScriptRoot '../src/Clc.Deployment/Private/Contracts.ps1')
. (Join-Path $PSScriptRoot '../src/Clc.Deployment/Private/Paths.ps1')

function New-ClcHostedScratchDirectory {
    [CmdletBinding()]
    param([string] $RunnerTemp=$env:RUNNER_TEMP)

    $localAppData=[Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    foreach ($candidate in @($RunnerTemp,$localAppData)) {
        if (-not $candidate) { continue }
        try {
            $parent=[IO.Path]::TrimEndingDirectorySeparator($candidate)
            Assert-ClcStoragePath $parent -Directory
            $path=Join-Path $parent ('clc-'+[guid]::NewGuid().ToString('N').Substring(0,16))
            $null=[IO.Directory]::CreateDirectory($path)
            $probe=[IO.FileStream]::new((Join-Path $path 'write-probe'),'CreateNew','Write','None',1,[IO.FileOptions]::DeleteOnClose)
            $probe.Dispose()
            return $path
        } catch {
            Write-Verbose "Hosted scratch is unavailable at '$candidate'."
        }
    }
    throw 'Hosted release work requires writable NTFS in RUNNER_TEMP or Windows LocalApplicationData.'
}
