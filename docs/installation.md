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

On the pilot host, open a fresh, elevated x64 PowerShell 7 session with `pwsh.exe -NoLogo -NoProfile`. Use the full reviewed commit SHA from the pull request. The source ZIP is fetched over HTTPS from the public repository and extracted under the administrator's private profile. For a redirected profile, use a private administrator-controlled scratch directory outside the runner workspace.

```powershell
$candidateCommit = 'REPLACE_WITH_REVIEWED_COMMIT_SHA'
if ($candidateCommit -cnotmatch '^[a-f0-9]{40}$') { throw 'Supply the full reviewed commit SHA.' }
if ((Get-Module Clc.Deployment) -or ('Clc.Foundation.NativePaths' -as [type])) {
    throw 'Start a fresh elevated x64 PowerShell 7 process.'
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

$Error.Clear()
$preview = Initialize-ClcDeploymentHost `
    -ApplicationId 'ssrs-web' `
    -TargetId 'ssrs-web-dev' `
    -Operation Preview
$preview | ConvertTo-Json -Depth 20
if ($preview.status -eq 'Blocked') {
    $Error | Select-Object -First 5 FullyQualifiedErrorId, @{
        Name = 'ExceptionType'; Expression = { $_.Exception.GetType().FullName }
    } | Format-Table -AutoSize | Out-Host
    Write-Host 'Use the finding code and message with the blocked Preview checks in the setup guide.'
}
```

Extraction and Preview close their file and IIS handles. If Preview returns `AlreadyInitialized`, you can run the following read-only check in the same process after setting `$expectedServiceAccount` to the approved account name. Use the consumer's configured runtime environment. SSRS Web DEV uses `Production`.

```powershell
Test-ClcDeploymentHost -ApplicationId 'ssrs-web' -TargetId 'ssrs-web-dev' `
    -ExpectedRuntimeAccount $expectedServiceAccount -RuntimeEnvironment Production
```

Exit the PowerShell process after retaining the result locally. In Explorer, delete only the printed `clc-candidate-<GUID>` folder under the administrator's scratch directory. See the [blocked Preview checks](setup-guide.md#investigate-a-blocked-preview) for local follow-up.
