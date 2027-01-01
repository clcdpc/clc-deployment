# GitHub orchestration stays outside the host engine. These functions
# accept a narrow API boundary so qualification uses deterministic offline data.
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../../src/Clc.Deployment/Private/Contracts.ps1')
. (Join-Path $PSScriptRoot '../../src/Clc.Deployment/Private/ReleaseTag.ps1')
. (Join-Path $PSScriptRoot '../../src/Clc.Deployment/Private/Paths.ps1')
. (Join-Path $PSScriptRoot '../SharedReleasePublisher.Common.ps1')
. (Join-Path $PSScriptRoot '../Distribution.Common.ps1')
. (Join-Path $PSScriptRoot 'CompanionVerification.ps1')
. (Join-Path $PSScriptRoot '../Application.Metadata.ps1')
. (Join-Path $PSScriptRoot '../PrivateRepository.ps1')

function Assert-ClcCompiledApplicationIdentity {
    param($Metadata,[string] $ApplicationId,[string] $ReleaseId,[string] $SourceCommit)
    if (-not [string]::Equals($Metadata['Clc.ApplicationId'], $ApplicationId, [StringComparison]::Ordinal) -or
        -not [string]::Equals($Metadata['Clc.ReleaseId'], $ReleaseId, [StringComparison]::Ordinal) -or
        -not [string]::Equals($Metadata['Clc.SourceCommit'], $SourceCommit, [StringComparison]::Ordinal) -or
        $SourceCommit -ceq ('0' * 40) -or
        -not [string]::Equals($Metadata['Clc.IdentityKind'], 'Release', [StringComparison]::Ordinal)) {
        throw 'Compiled application identity differs from the tagged release.'
    }
    if ($Metadata.ContainsKey('Clc.ReleaseTag') -or $Metadata.ContainsKey('Clc.TargetId')) {
        $tag=[Clc.Deployment.Contracts.ReleaseTag]::Parse($Metadata['Clc.ReleaseTag'])
        if ($tag.ReleaseId -cne $ReleaseId -or -not $Metadata.ContainsKey('Clc.TargetId') -or
            $tag.Target($ApplicationId) -cne $Metadata['Clc.TargetId']) {
            throw 'Compiled application tag or target differs from the release.'
        }
    }
}

function Read-ClcConsumerConfiguration {
    [CmdletBinding(DefaultParameterSetName='Path')]
    param([Parameter(Mandatory,Position=0,ParameterSetName='Path')][string] $Path,
        [Parameter(Mandatory,ParameterSetName='Bytes')][byte[]] $Bytes)
    if ($PSCmdlet.ParameterSetName -ceq 'Path') {
        if ((Get-Item -LiteralPath $Path).Length -gt 65536) { throw 'Consumer configuration exceeds its bound.' }
        $Bytes=[IO.File]::ReadAllBytes($Path)
    }
    if ($bytes.Length -gt 65536) { throw 'Consumer configuration exceeds its bound.' }
    $document=[Text.Json.JsonDocument]::Parse([ReadOnlyMemory[byte]]$bytes)
    try { $c=ConvertFrom-ClcJsonElement $document.RootElement } finally { $document.Dispose() }
    if ($c -isnot [Collections.IDictionary]) { Stop-ClcError Clc.InvalidContract }
    if (-not $c.Contains('integrationBranch')) { $c['integrationBranch']='master' }
    if (-not $c.Contains('requiredToolkitContractVersion')) { $c['requiredToolkitContractVersion']=4L }
    if ($c.Contains('project') -and -not $c.Contains('producer')) {
        $c['producer']=@{workflowPath='.github/workflows/release.yml';job='build';jobName='package / build'}
    }
    $keys=@('contractVersion','applicationId','repository','integrationBranch','devRuntimeEnvironment','producer','requiredToolkitContractVersion')
    if ($c.Contains('project')) { $keys+='project' }
    foreach ($optional in @('testProject','testProjects','orchestration','commissioning','validateConfiguration')) { if ($c.Contains($optional)) { $keys+=$optional } }
    Assert-ClcObject $c $keys
    Assert-ClcInteger $c.contractVersion 4 4
    Assert-ClcId $c.applicationId; Assert-ClcRepository $c.repository
    Assert-ClcEnum $c.integrationBranch @('master')
    Assert-ClcEnum $c.devRuntimeEnvironment @('Production','Staging')
    # Both conventional routes must fit the existing host identifier contract.
    Assert-ClcId ($c.applicationId+'-dev'); Assert-ClcId ($c.applicationId+'-production')
    $producerKeys=@('workflowPath','job'); if ($c.producer.Contains('jobName')) {$producerKeys+='jobName'}
    Assert-ClcObject $c.producer $producerKeys
    Assert-ClcWorkflow $c.producer.workflowPath; Assert-ClcCode $c.producer.job
    if ($c.producer.Contains('jobName')) { Assert-ClcText $c.producer.jobName 128 '^[A-Za-z0-9][A-Za-z0-9 /_,.-]*$' }
    Assert-ClcInteger $c.requiredToolkitContractVersion 4 4
    if ($c.Contains('validateConfiguration')) { Assert-ClcBoolean $c.validateConfiguration }
    if ($c.Contains('testProjects') -and ($c.testProjects -isnot [array] -or $c.Contains('testProject'))) {
        throw 'Specify testProject or a testProjects array, never both.'
    }
    $projects=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $paths=@()
    if ($c.Contains('project')) { $paths+=,$c.project }
    if ($c.Contains('testProject')) { $paths+=,$c.testProject }
    if ($c.Contains('testProjects')) { $paths+=$c.testProjects }
    foreach ($pathValue in $paths) {
        Assert-ClcText $pathValue 240 '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*\.csproj$'
        if ($pathValue.Split('/') -contains '..' -or $pathValue.Split('/') -contains '.' -or -not $projects.Add($pathValue)) {
            throw 'Project paths must be distinct and relative to the consumer root.'
        }
    }
    if ($c.Contains('orchestration')) {
        Assert-ClcObject $c.orchestration @('sharedRevision')
        Assert-ClcCommit $c.orchestration.sharedRevision
    }
    if ($c.Contains('commissioning')) {
        $settings=$c.commissioning
        if ($settings -isnot [Collections.IDictionary]) {
            Stop-ClcError Clc.InvalidContract 'The commissioning setting in .clc/release.json must be a JSON object. Omit the setting to use the defaults.'
        }
        $allowed=@('anonymousAuthentication','ancmShutdownSeconds','lockAncmShutdown','poolShutdownSeconds','poolIdleSeconds',
            'poolStartMode','preloadEnabled','applicationInitializationEnabled')
        Assert-ClcObject $settings @($allowed | Where-Object { $_ -cin $settings.Keys })
        foreach ($name in @('anonymousAuthentication','lockAncmShutdown','preloadEnabled','applicationInitializationEnabled')) {
            if ($settings.Contains($name)) { Assert-ClcBoolean $settings[$name] }
        }
        if ($settings.Contains('ancmShutdownSeconds')) { Assert-ClcInteger $settings.ancmShutdownSeconds 0 600 }
        if ($settings.Contains('poolShutdownSeconds')) { Assert-ClcInteger $settings.poolShutdownSeconds 1 600 }
        if ($settings.Contains('poolIdleSeconds')) { Assert-ClcInteger $settings.poolIdleSeconds 0 86400 }
        if ($settings.Contains('poolStartMode')) { Assert-ClcEnum $settings.poolStartMode @('OnDemand','AlwaysRunning') }
        if (($settings['lockAncmShutdown'] -and -not $settings.Contains('ancmShutdownSeconds')) -or
            ($settings['preloadEnabled'] -and $settings['poolStartMode'] -cne 'AlwaysRunning')) {
            Stop-ClcError Clc.InvalidContract 'Commissioning requires a timeout to lock ANCM and AlwaysRunning to enable preload.'
        }
    }
    return $c
}

function Get-ClcApplicationTag {
    param([string] $Tag)
    $tagIdentity=Get-ClcDeploymentTag $Tag
    return @{tag=$tagIdentity.tag;releaseId=$tagIdentity.releaseId;channel=$tagIdentity.channel;sequence=$tagIdentity.releaseSequence}
}
function Get-ClcGitHubCollection {
    param([scriptblock] $Api,[string] $Path,[string] $Property)
    $items=[Collections.Generic.List[object]]::new()
    for ($page=1;$page -le 10;$page++) {
        $separator=if ($Path.Contains('?')) {'&'} else {'?'}
        $response=& $Api GET ($Path+$separator+'per_page=100&page='+$page) $null
        $values=$response
        if ($Property) {
            if ($response -isnot [Collections.IDictionary]) { throw 'Expected a GitHub collection object.' }
            $values=$response[$Property]
        }
        if ($values -isnot [array] -or $values.Count -gt 100) { throw 'Expected a bounded GitHub collection array.' }
        foreach ($value in $values) {
            if ($value -isnot [Collections.IDictionary]) { throw 'Expected a GitHub collection item.' }
            $items.Add($value)
        }
        if ($values.Count -lt 100) { return ,$items.ToArray() }
    }
    throw 'GitHub collection exceeded its page bound.'
}

function Get-ClcVerifiedSource {
    param($Configuration,[string] $Reference,[string] $SourceCommit,[long] $ProducerRunId,[scriptblock] $Api,
        $Context=[Environment]::GetEnvironmentVariables())
    Assert-ClcCommit $SourceCommit; Assert-ClcInteger $ProducerRunId 1
    $c=$Configuration; $base='/repos/'+$c.repository
    $branch=& $Api GET ($base+'/branches/'+[Uri]::EscapeDataString($c.integrationBranch)) $null
    if ($branch -isnot [Collections.IDictionary] -or $branch['protected'] -isnot [bool] -or
        (-not $branch.protected -and -not (Test-ClcPrivateRefExemption $c.repository $Context $Api))) {
        throw 'The integration branch must be protected. Check GitHub protection or the private repository opt-in.'
    }
    $integration=$branch.commit.sha; Assert-ClcCommit $integration
    $identity=Get-ClcApplicationTag $Reference
    $tag=$identity.tag; $releaseId=$identity.releaseId; $channel=$identity.channel
    $ref=& $Api GET ($base+'/git/ref/tags/'+[Uri]::EscapeDataString($tag)) $null
    for ($depth=0;$ref.object.type -ceq 'tag' -and $depth -lt 5;$depth++) { $ref=& $Api GET ($base+'/git/tags/'+$ref.object.sha) $null }
    if ($ref.object.type -cne 'commit' -or $ref.object.sha -cne $SourceCommit) { throw 'The tag moved or names another source commit.' }
    $comparison=& $Api GET ($base+'/compare/'+$SourceCommit+'...'+$integration) $null
    # GitHub returns 404 for comparisons without a common ancestor. The peeled
    # tag already proves repository membership; DEV needs no ancestry gate.
    $integrated=$false
    if ($null -ne $comparison) {
        $witness=$comparison.merge_base_commit.sha; Assert-ClcCommit $witness
        if ($comparison.status -cnotin @('ahead','identical','behind','diverged')) { throw 'Source ancestry is unavailable.' }
        $integrated=$comparison.status -cin @('ahead','identical') -and $witness -ceq $SourceCommit
    }
    if ($channel -ceq 'Production' -and -not $integrated) { throw 'Source is outside the protected integration history.' }
    return @{identity=[ordered]@{repository=$c.repository;sourceCommit=$SourceCommit;tag=$tag;releaseId=$releaseId;channel=$channel}}
}

function Get-ClcVerifiedProducer {
    param($Configuration,$Source,[long] $RunId,[long] $RunAttempt,[long] $ArtifactId,[scriptblock] $Api)
    $c=$Configuration; $s=$Source.identity; $base='/repos/'+$c.repository
    foreach ($number in @($RunId,$RunAttempt,$ArtifactId)) { Assert-ClcInteger $number 1 }
    $run=& $Api GET ($base+'/actions/runs/'+$RunId+'/attempts/'+$RunAttempt) $null
    if ($run.id -ne $RunId -or $run.run_attempt -ne $RunAttempt -or $run.status -cnotin @('in_progress','completed') -or
        ($run.status -ceq 'completed' -and $run.conclusion -cnotin @('success','failure')) -or ($run.status -ceq 'in_progress' -and $null -ne $run.conclusion) -or
        $run.head_sha -cne $s.sourceCommit -or $run.repository.full_name -cne $c.repository -or $run.head_repository.full_name -cne $c.repository -or $run.path -cne $c.producer.workflowPath -or $run.event -cne 'push') { throw 'Producer run identity or qualification does not match.' }
    if ($run.head_branch -cne $s.tag) { throw 'Producer run reference does not match.' }
    $jobs=Get-ClcGitHubCollection $Api ($base+'/actions/runs/'+$RunId+'/attempts/'+$RunAttempt+'/jobs') jobs
    $jobName=if ($c.producer.Contains('jobName')) {$c.producer.jobName} else {$c.producer.job}
    $producerJobs=@($jobs | Where-Object {$_.name -ceq $jobName})
    if ($producerJobs.Count -ne 1 -or $producerJobs[0].status -cne 'completed' -or $producerJobs[0].conclusion -cne 'success' -or $producerJobs[0].run_id -ne $RunId -or
        $producerJobs[0].head_sha -cne $s.sourceCommit) { throw 'Exact successful producer job is missing.' }
    $artifact=& $Api GET ($base+'/actions/artifacts/'+$ArtifactId) $null
    $expectedName='clc-package-'+$s.sourceCommit+'-'+$RunId+'-'+$RunAttempt
    if ($artifact.id -ne $ArtifactId -or $artifact.expired -isnot [bool] -or $artifact.expired -or $artifact.name -cne $expectedName -or
        $artifact.workflow_run.id -ne $RunId -or $artifact.workflow_run.head_sha -cne $s.sourceCommit -or $artifact.digest -cnotmatch '^sha256:[a-f0-9]{64}$' -or $artifact.size_in_bytes -le 0 -or $artifact.size_in_bytes -gt 1073741824) { throw 'Artifact ownership, attempt, digest or size does not match.' }
    # Artifacts are run-scoped; the attempt-suffixed name plus timestamp window
    # prevents a stale attempt from being substituted for the qualified attempt.
    $created=[DateTimeOffset]::Parse($artifact.created_at)
    $started=[DateTimeOffset]::Parse($producerJobs[0].started_at); $completed=[DateTimeOffset]::Parse($producerJobs[0].completed_at)
    if ($started -lt [DateTimeOffset]::Parse($run.run_started_at) -or $completed -lt $started -or $created -lt $started -or $created -gt $completed) { throw 'Artifact was not produced during the selected producer job attempt.' }
    return @{workflowPath=$c.producer.workflowPath;runId=$RunId;runAttempt=$RunAttempt;buildJob=$c.producer.job;artifactId=$ArtifactId;transportSha256=$artifact.digest.Substring(7);transportSize=$artifact.size_in_bytes;artifactName=$expectedName}
}

function Invoke-ClcReleaseApi {
    param([string] $Repository,[string] $Method,[string] $Path,$Body=$null,[IO.FileStream] $ArtifactStream,[long] $ExpectedSize,
        [Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None,[hashtable] $PageInfo)
    $metadata=$Method -ceq 'GET' -and $Path -ceq "/repos/$Repository"
    if (-not $metadata -and -not $Path.StartsWith('/repos/'+$Repository+'/',[StringComparison]::Ordinal)) {
        throw 'API path is outside the selected repository.'
    }
    $actionsDownload=$Path -cmatch ('\A/repos/'+[regex]::Escape($Repository)+'/actions/artifacts/[1-9][0-9]*/zip\z')
    $releaseDownload=$Path -cmatch ('\A/repos/'+[regex]::Escape($Repository)+'/releases/assets/[1-9][0-9]*\z') -and $null -ne $ArtifactStream
    $download=$actionsDownload -or $releaseDownload
    if ($download -ne ($null -ne $ArtifactStream)) { throw 'Binary download requires a stream and the exact GitHub asset endpoint.' }
    $client=New-SharedReleaseHttpClient
    $client.Timeout=[TimeSpan]::FromSeconds(60); $client.DefaultRequestHeaders.UserAgent.ParseAdd('clc-application-release/1')
    $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method),'https://api.github.com'+$Path)
    $request.Headers.Accept.ParseAdd($(if ($releaseDownload) { 'application/octet-stream' } else { 'application/vnd.github+json' }))
    $request.Headers.Add('X-GitHub-Api-Version','2022-11-28')
    try {
        if ($null -ne $Body) { $request.Content=[Net.Http.StringContent]::new(($Body | ConvertTo-Json -Depth 20 -Compress),[Text.Encoding]::UTF8,'application/json') }
        $redirectHosts=@('api.github.com','release-assets.githubusercontent.com','objects.githubusercontent.com','results-receiver.actions.githubusercontent.com')
        if ($metadata) { $redirectHosts=@() }
        $response=Send-SharedReleaseHttpRequest -Client $client -Request $request -Repository $Repository -GitHubToken $env:GH_TOKEN -GitHubAuthorization -AllowActionsStorageRedirect:$actionsDownload -AllowedRedirectHosts $redirectHosts -CancellationToken $CancellationToken
        try {
            if ([int]$response.StatusCode -eq 404) { return $null }
            if (-not $response.IsSuccessStatusCode -or ($Method -ceq 'GET' -and -not $download -and [int]$response.StatusCode -ne 200)) {
                throw "GitHub request refused: $Method $($request.RequestUri.AbsolutePath); status $([int]$response.StatusCode)."
            }
            if ($download) { return Copy-SharedReleaseArtifactResponse $response.Content $ArtifactStream $ExpectedSize }
            if ($null -ne $PageInfo -and $response.Headers.Contains('Link')) { $PageInfo.link=$response.Headers.GetValues('Link') -join ', ' }
            $responseBytes=Read-SharedReleaseBoundedResponseBytes $response.Content 4194304 $CancellationToken
            $json=[Text.UTF8Encoding]::new($false,$true).GetString($responseBytes) | ConvertFrom-Json -AsHashtable -DateKind String -NoEnumerate
            if ($null -eq $json -and $Path.StartsWith('/repos/'+$Repository+'/releases/tags/',[StringComparison]::Ordinal)) {
                throw 'GitHub returned an empty JSON response for the requested release tag.'
            }
            return ,$json
        } finally { $response.Dispose() }
    } finally { $request.Dispose(); $client.Dispose() }
}

function Save-ClcVerifiedArtifact {
    param([string] $Repository,$Provenance,[string] $DestinationDirectory,[scriptblock] $Api)
    Assert-ClcStoragePath ([IO.Path]::GetDirectoryName($DestinationDirectory)) -Directory
    if (Test-ClcStorageEntry $DestinationDirectory) { throw 'Artifact destination must be new.' }
    $transport=Join-Path ([IO.Path]::GetDirectoryName($DestinationDirectory)) ([IO.Path]::GetRandomFileName())
    $stream=[IO.FileStream]::new($transport,'CreateNew','ReadWrite','None',65536,[IO.FileOptions]::DeleteOnClose)
    $path=Join-Path $DestinationDirectory 'release.zip'
    try {
        $digest=& $Api GET ('/repos/'+$Repository+'/actions/artifacts/'+$Provenance.artifactId+'/zip') $null -ArtifactStream $stream -ExpectedSize $Provenance.transportSize
        if ($digest -cne $Provenance.transportSha256) { throw 'Downloaded Actions artifact digest differs from GitHub provenance.' }
        $stream.Position=0
        $zip=[IO.Compression.ZipArchive]::new($stream,'Read',$true)
        try {
            if ($zip.Entries.Count -ne 1 -or $zip.Entries[0].FullName -cne 'release.zip' -or
                $zip.Entries[0].Length -le 0 -or $zip.Entries[0].Length -gt 1073741824 -or
                $zip.Entries[0].ExternalAttributes -band 0x410) { throw 'Qualified artifact must contain only a bounded release.zip.' }
            $entry=$zip.Entries[0]
            $null=[IO.Directory]::CreateDirectory($DestinationDirectory)
            $input=[Net.Http.StreamContent]::new($entry.Open())
            try {
                $output=[IO.File]::Open($path,'CreateNew','Write','None')
                try {
                    $null=Copy-SharedReleaseArtifactResponse $input $output $entry.Length
                } finally { $output.Dispose() }
            } finally { $input.Dispose() }
        } finally { $zip.Dispose() }
    } catch {
        try { [IO.File]::Delete($path) } catch { }
        throw
    } finally { $stream.Dispose() }
    return $path
}

function Get-ClcVerifiedPackage {
    param($Configuration,$Source,$Provenance,[string] $ArchivePath)
    $stream=[IO.File]::Open($ArchivePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    $zip=$null
    try {
        $inspection=Test-ClcRelease -ArchivePath $ArchivePath
        if ($inspection.packageContractVersion -ne 4) { throw 'Shared releases require package contract version 4.' }
        $zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Read,$true)
        $input=$zip.GetEntry('manifest.json').Open(); $reader=[IO.StreamReader]::new($input,[Text.UTF8Encoding]::new($false,$true))
        try { $manifest=$reader.ReadToEnd() | ConvertFrom-Json -AsHashtable -DateKind String } finally { $reader.Dispose() }
        $entry=$zip.GetEntry('application/'+$manifest.entryPoint)
        if ($null -eq $entry -or $entry.Length -gt 268435456) { throw 'Compiled application identity is unavailable or exceeds its bound.' }
        $input=$entry.Open(); $assembly=[IO.MemoryStream]::new()
        try {
            $input.CopyTo($assembly); $assembly.Position=0
            $embedded=[Clc.Release.Metadata]::Read($assembly)
            Assert-ClcCompiledApplicationIdentity $embedded $Configuration.applicationId $Source.identity.releaseId $Source.identity.sourceCommit
        } finally { $input.Dispose(); $assembly.Dispose() }
        if (-not $Configuration.Contains('orchestration') -or $manifest.builder.sourceCommit -cne $Configuration.orchestration.sharedRevision) { throw 'Package builder revision differs from protected orchestration.sharedRevision.' }
        $published=@{entryPoint=$manifest.entryPoint;lockHash=$manifest.build.dependencyLockSha256}
        Assert-ClcArchiveDependencies $ArchivePath $published $Configuration.orchestration.sharedRevision
    } finally { if ($null -ne $zip) { $zip.Dispose() }; $stream.Dispose() }
    $s=$Source.identity; $p=$Provenance
    $route=Get-ClcDeploymentRoute $Configuration $Source
    if ($inspection.targetId -cne $route.targetId -or $inspection.applicationId -cne $Configuration.applicationId -or $inspection.releaseId -cne $s.releaseId -or $inspection.sourceCommit -cne $s.sourceCommit -or
        $manifest.source.repository -cne $s.repository -or $manifest.build.workflowPath -cne $p.workflowPath -or $manifest.build.runId -ne $p.runId -or $manifest.build.runAttempt -ne $p.runAttempt -or $manifest.build.job -cne $p.buildJob) { throw 'Package bytes do not bind the qualified source and producer.' }
    $validateConfiguration=$false
    if ($Configuration.Contains('validateConfiguration')) {
        $validateConfiguration=$Configuration.validateConfiguration
        Assert-ClcBoolean $validateConfiguration
    }
    if ($manifest.validateConfiguration -cne $validateConfiguration) {
        throw 'Package validateConfiguration differs from the protected consumer configuration.'
    }
    return $inspection
}

function Get-ClcPublishedAsset {
    param($Source,[string] $ExpectedSha256,[scriptblock] $Api)
    $tag=$Source.identity.tag
    $release=& $Api GET ('/repos/'+$Source.identity.repository+'/releases/tags/'+[Uri]::EscapeDataString($tag)) $null
    if ($null -eq $release -or -not [string]::Equals($release.tag_name,$tag,[StringComparison]::Ordinal) -or $release.draft -isnot [bool] -or $release.draft -or
        $release.immutable -isnot [bool] -or -not $release.immutable -or $release.prerelease -isnot [bool] -or
        $release.prerelease -ne ($Source.identity.channel -cne 'Production')) {
        throw 'The selected tag needs an immutable published GitHub release.'
    }
    $assets=$release.assets
    if ($assets -isnot [array] -or $assets.Count -ne 1 -or -not [string]::Equals($assets[0].name,'release.zip',[StringComparison]::Ordinal)) {
        throw 'The immutable release must contain exactly one asset named release.zip. Inspect the published release.'
    }
    $asset=$assets[0]
    if ($asset.state -cne 'uploaded' -or $asset.digest -cne ('sha256:'+$ExpectedSha256) -or
        $asset.id -lt 1 -or $asset.size -lt 1 -or $asset.size -gt 1073741824) {
        throw 'The immutable release asset does not match the size or digest verified by the publication job.'
    }
    return $asset
}

function Save-ClcPublishedPackage {
    param([string] $Repository,$Asset,[string] $ExpectedSha256,[string] $Path,[scriptblock] $Api)
    $output=[IO.File]::Open($Path,'CreateNew','Write','None')
    try {
        $digest=& $Api GET ('/repos/'+$Repository+'/releases/assets/'+$Asset.id) $null -ArtifactStream $output -ExpectedSize $Asset.size
        if ($digest -cne $ExpectedSha256) { throw 'Downloaded release.zip does not match the qualified SHA-256.' }
    } finally { $output.Dispose() }
}

function Invoke-ClcApplicationPublication {
    param($Identity,$Assets,[scriptblock] $Api,[scriptblock] $AssetHash,[scriptblock] $Upload)
    $tag=Get-ClcApplicationTag $Identity.tag
    if ($tag.releaseId -cne $Identity.releaseId -or $tag.channel -cne $Identity.channel) { throw 'Publication identity is inconsistent.' }
    $sharedIdentity=@{repository=$Identity.repository;tag=$Identity.tag;sourceCommit=$Identity.sourceCommit;prerelease=($Identity.channel -cne 'Production')}
    return Invoke-SharedReleaseGitHubPublication $sharedIdentity $Assets $Api $AssetHash $Upload -RequireImmutable
}
function Send-ClcApplicationReleaseAsset {
    param([string] $Repository,$Release,$Asset)
    $expected='https://uploads.github.com/repos/'+$Repository+'/releases/'+$Release.id+'/assets{?name,label}'
    if ($Release.upload_url -cne $expected) { throw 'Release upload endpoint conflicts with repository identity.' }
    $uri=$expected.Substring(0,$expected.IndexOf('{'))+'?name='+[Uri]::EscapeDataString($Asset.name)
    $client=New-SharedReleaseHttpClient; $client.Timeout=[TimeSpan]::FromMinutes(10); $client.DefaultRequestHeaders.UserAgent.ParseAdd('clc-application-release/1')
    $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,$uri)
    try {
        $input=[IO.File]::Open($Asset.path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        $request.Content=[Net.Http.StreamContent]::new($input)
        if ($input.Length -ne $Asset.length -or [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($input)).ToLowerInvariant() -cne $Asset.sha256) { throw 'Asset changed before upload.' }
        $input.Position=0; $request.Content.Headers.ContentType=[Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
        $response=Send-SharedReleaseHttpRequest -Client $client -Request $request -Repository $Repository -GitHubToken $env:GH_TOKEN -GitHubAuthorization -AllowedRedirectHosts @('uploads.github.com')
        try { if (-not $response.IsSuccessStatusCode) { throw 'Asset upload refused.' } } finally { $response.Dispose() }
    } finally { $request.Dispose(); $client.Dispose() }
}

function Assert-ClcCommissioningOptions {
    param($Target,$Operation,[bool] $AdoptExisting,$SiteName,$PoolName,$Bindings)
    Assert-ClcEnum $Target @('DEV','Production')
    Assert-ClcEnum $Operation @('Preview','Initialize','ConfigureHttps','Validate')
    if ($Operation -cin 'Validate','ConfigureHttps' -and ($AdoptExisting -or $SiteName -or $PoolName -or $Bindings)) {
        Stop-ClcError Clc.InvalidContract "$Operation uses the recorded host. Clear adoption and all overrides."
    }
    if ($AdoptExisting -and $Bindings) {
        Stop-ClcError Clc.InvalidContract 'Adoption preserves HTTPS bindings. Clear the binding override.'
    }
}

function ConvertFrom-ClcWorkflowBindings {
    param([string] $Json)
    if (-not $Json) { return ,@() }
    try {
        if ($Json.Length -gt 8192) { throw 'Binding input exceeds its bound.' }
        $document=[Text.Json.JsonDocument]::Parse($Json)
        try {
            if ($document.RootElement.ValueKind -ne 'Array') { throw 'Binding input must be an array.' }
            return ConvertFrom-ClcJsonElement $document.RootElement
        } finally { $document.Dispose() }
    } catch { Stop-ClcError Clc.HttpsBinding 'Supply a JSON array of HTTPS binding objects.' }
}

function Assert-ClcWorkflowHostname {
    param([string] $Override)
    if (-not $env:CLC_HOSTNAME) { return }
    # A dispatch override must not conceal a conflicting environment setting.
    foreach ($json in $env:CLC_HTTPS_BINDINGS,$Override) {
        if ($json -and (ConvertFrom-ClcWorkflowBindings $json).Count) {
            Stop-ClcError Clc.HttpsBinding 'Choose CLC_HOSTNAME or CLC_HTTPS_BINDINGS (including dispatch overrides), never both.'
        }
    }
}

function Format-ClcHttpsSummary {
    param($Https)
    # Only canonical DNS names, normalized certificate data and toolkit constants.
    $certificate=if ($Https.validation -eq 'Deferred') { 'Certificate unassigned. Manual provisioning required.' }
        else { "LocalMachine\$($Https.certificateStore) $($Https.certificateThumbprint) expires $($Https.expiresUtc)" }
    return "HTTPS mode $($Https.mode) · $($Https.action) $($Https.address):$($Https.port):$($Https.hostname) (SNI $($Https.sni)) · expected $($Https.expectedHostname) · hostname and certificate validation $($Https.validation) · $certificate · $($Https.readinessUrl)"
}
