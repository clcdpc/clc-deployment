# Acquire a trusted toolkit version

Use a specific immutable shared toolkit commit or a versioned toolkit ZIP. The reusable deployment workflow checks out the exact shared workflow revision authenticated by GitHub. Setup workflows can likewise use an immutable checkout selected by trusted protected workflow code. Import `src/Clc.Deployment/Clc.Deployment.psd1` from that checkout.

For a published ZIP, obtain the expected version, source commit and SHA-256 from trusted release metadata. Use a protected temporary directory or runner workspace for verification and extraction. Run these utilities from a trusted checkout:

```powershell
$toolkit = ./tools/Expand-ToolkitDistribution.ps1 -ArchivePath $downloadedToolkit `
    -ExpectedSha256 $trustedToolkitSha256 -ExpectedSourceCommit $trustedToolkitCommit `
    -ExpectedVersion $version -DestinationRoot $newExtractionDirectory
Import-Module $toolkit.moduleManifestPath
```

The extractor verifies the format-4 archive and module inventory and creates a new extraction directory. ProgramData is reserved for the initialized application and its deployment state. Upgrade by selecting another reviewed version in workflow configuration. Prepare Windows, IIS and the Hosting Bundle separately as described in the [setup guide](setup-guide.md).

Use a fresh PowerShell process when switching pinned toolkit revisions. PowerShell retains loaded native helper types for the lifetime of the process. Legacy toolkits can still operate on their original single-binding schema 1 hosts. See the [local record contracts](contracts.md#local-deployment-records) before selecting an older release.

## Preview an unpublished candidate

On DEVWEB, open a fresh, elevated x64 PowerShell 7 session with `pwsh.exe -NoLogo -NoProfile`. Paste the script with the full reviewed commit SHA from the pull request. It downloads that revision over HTTPS and uses an unused application ID to exercise complete native Preview. It also checks that `ssrs-web` reports `Clc.ExistingResources` while the previous manual installation is present. For a redirected profile, set `$candidateRoot` to a unique path in administrator-controlled scratch storage outside the runner workspace.

```powershell
$candidateCommit = 'REPLACE_WITH_REVIEWED_COMMIT_SHA'
$ErrorActionPreference = 'Stop'
if ($candidateCommit -cnotmatch '^[a-f0-9]{40}$') { throw 'Supply the full reviewed commit SHA.' }
$version = $PSVersionTable.PSVersion
if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64' -or
    $version.Major -ne 7 -or $version.PreReleaseLabel -or $version -lt [semver]'7.6.6') {
    throw 'Use stable Windows x64 PowerShell 7.6.6 or later within 7.x.'
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try { $elevated = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
finally { $identity.Dispose() }
if (-not $elevated -or (Get-Module Clc.Deployment) -or ('Clc.Foundation.NativePaths' -as [type]) -or
    ('Microsoft.Web.Administration.ServerManager' -as [type])) {
    throw 'Open a fresh elevated x64 PowerShell session with pwsh.exe -NoLogo -NoProfile.'
}

$candidateRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) `
    ('Temp\clc-candidate-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $candidateRoot -ItemType Directory -ErrorAction Stop
Write-Host "Candidate directory $candidateRoot"
$archive = Join-Path $candidateRoot 'source.zip'
$extract = Join-Path $candidateRoot 'source'
Invoke-WebRequest -Uri "https://github.com/clcdpc/clc-deployment/archive/$candidateCommit.zip" `
    -OutFile $archive -TimeoutSec 120 -ErrorAction Stop
[IO.Compression.ZipFile]::ExtractToDirectory($archive, $extract)

$moduleDir = Join-Path $extract "clc-deployment-$candidateCommit\src\Clc.Deployment"
$module = Import-Module (Join-Path $moduleDir 'Clc.Deployment.psd1') -PassThru -ErrorAction Stop
$expectedModule = Join-Path $moduleDir 'Clc.Deployment.psm1'
if ($module.Path -cne $expectedModule) { throw 'The candidate module loaded from an unexpected path.' }
Write-Host "Loaded $($module.Path)"

function Get-CandidatePreview($ApplicationId, $TargetId) {
    $results = @(Initialize-ClcDeploymentHost -Operation Preview -ApplicationId $ApplicationId -TargetId $TargetId)
    if ($results.Count -ne 1 -or $results[0] -isnot [pscustomobject] -or -not $results[0].PSObject.Properties['status']) {
        throw "Preview for $ApplicationId must return one structured result. Received $($results.Count) output items."
    }
    return $results[0]
}

$probeId = 'ssrs-web-probe-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$probeRoot = & $module { param($Id) (Get-ClcHostLayout $Id).root } $probeId
if (Test-Path -LiteralPath $probeRoot) { throw 'The generated probe namespace already exists. Start a fresh session and retry.' }
$iisConfig = Join-Path ([Environment]::SystemDirectory) 'inetsrv\config\applicationHost.config'
$before = (Get-FileHash -LiteralPath $iisConfig -Algorithm SHA256).Hash

try {
    $probe = Get-CandidatePreview $probeId "$probeId-dev"
    ConvertTo-Json -InputObject $probe -Depth 8
    $manual = Get-CandidatePreview 'ssrs-web' 'ssrs-web-dev'
    ConvertTo-Json -InputObject $manual -Depth 8

    if ($probe.status -cne 'Preview' -or $probe.planned.Count -ne 11 -or $probe.findings.Count -ne 0 -or
        $probe.created.Count -ne 0 -or $probe.present.Count -ne 0) {
        throw 'The unused namespace did not pass Preview. Check the finding code and message against the blocked Preview checks in the setup guide.'
    }
    if ($manual.status -cne 'Blocked' -or $manual.findings.Count -ne 1 -or $manual.findings[0].code -cne 'Clc.ExistingResources') {
        throw 'The manual ssrs-web namespace did not return the expected Clc.ExistingResources finding. Inspect the result and preserve the existing installation.'
    }
} finally {
    if ((Get-FileHash -LiteralPath $iisConfig -Algorithm SHA256).Hash -cne $before) {
        throw 'The IIS configuration bytes changed during Preview. Inspect concurrent IIS activity.'
    }
    & $module {
        param($Id, $Root)
        if (Test-ClcStorageEntry $Root) { throw "The probe directory exists at $Root." }
        $manager = Open-ClcIis
        try {
            if ($null -ne $manager.Sites[$Id] -or $null -ne $manager.ApplicationPools[$Id]) {
                throw "The probe IIS site or pool exists for $Id. Inspect IIS Manager."
            }
        } finally { $manager.Dispose() }
    } $probeId $probeRoot
}
Write-Host 'DEVWEB Preview passed. The probe namespace, IIS site and pool are absent, and IIS configuration bytes are unchanged.'
```

Retain the two results locally and exit the PowerShell process. In Explorer, verify the printed `clc-candidate-<GUID>` path is inside your scratch directory and delete only that folder. Use the [blocked Preview checks](setup-guide.md#investigate-a-blocked-preview) for local follow-up.
