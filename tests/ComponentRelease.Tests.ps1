BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    . "$PSScriptRoot/Fixtures/ReleaseHttp.ps1"
    . "$script:RepositoryRoot/tools/SharedRelease.Common.ps1"

    function New-ComponentFixture($Tag,$Name) {
        $commit=Get-DistGit $repo @('rev-parse','HEAD')
        $null=Get-DistGit $repo @('tag',$Tag)
        $params=@{Tag=$Tag;SourceCommit=$commit;RepositoryRoot=$repo;BundleRoot=(Join-Path $TestDrive $Name)
            ArtifactName="clc-release-$commit-2";ProducerRunId=456;ProducerRunAttempt=2}
        $originalOutput=$env:GITHUB_OUTPUT
        $output=Join-Path $TestDrive "$Name-output.txt"
        try {
            $env:GITHUB_OUTPUT=$output
            $null=& "$repo/tools/New-SharedReleaseArtifacts.ps1" @params -ProducerJob foundation -DotnetPath unused -ToolsRoot unused
        } finally { $env:GITHUB_OUTPUT=$originalOutput }
        $params.ExpectedManifestSha256=(Get-FileHash (Join-Path $params.BundleRoot 'release-manifest.json')).Hash.ToLowerInvariant()
        (Get-Content -LiteralPath $output) | Should -BeExactly "manifest_sha256=$($params.ExpectedManifestSha256)"
        return $params
    }
    function Add-ReleaseResponse($Release,$Bundle=$toolkit.BundleRoot) {
        $http.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes(($Release | ConvertTo-Json -Depth 6)))
        foreach ($asset in $Release.assets) {
            $http.Enqueue(200,$null,[IO.File]::ReadAllBytes((Join-Path $Bundle $asset.name)))
        }
    }
}

Describe 'Protected single-component release entry points' {
    BeforeAll {
        $repo=Join-Path $TestDrive 'release'
        $null=& "$PSScriptRoot/Fixtures/New-ReleaseTestCheckout.ps1" $script:RepositoryRoot $repo
        # Isolate online qualification and compiler effects. Exercise the actual
        # plan, tag, inventory, bundle, verifier and publisher with recorded HTTP.
        [IO.File]::WriteAllText("$repo/tools/Test-PublishedCompanions.ps1",@'
param($SourceCommit,$DotnetPath,$ToolsRoot,$OutputRoot)
. "$PSScriptRoot/Distribution.Common.ps1"
Get-DistCompatibility (Split-Path $PSScriptRoot) $SourceCommit
'@)
        [IO.File]::WriteAllText("$repo/tools/Test-ClcDeploymentAspNetCore.ps1",@'
param($DotnetPath,$OutputRoot,$SourceCommit,$ReleaseVersion)
if ($ReleaseVersion -cne '3.2.1') { throw 'Unexpected companion pack.' }
$name="Clc.Deployment.AspNetCore.$ReleaseVersion.nupkg"
$spec="<package xmlns='http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd'><metadata><id>Clc.Deployment.AspNetCore</id><version>$ReleaseVersion</version><license type='expression'>MIT</license><repository type='git' url='https://github.com/clcdpc/clc-deployment' commit='$SourceCommit' /></metadata></package>"
$path=Join-Path $OutputRoot $name
New-TestZip $path @(@{name='Clc.Deployment.AspNetCore.nuspec';bytes=[Text.Encoding]::UTF8.GetBytes($spec)})
@{package=$name;packageFeed=$OutputRoot;packageSha256=(Get-FileHash $path).Hash.ToLowerInvariant()}
'@)
        $null=[IO.Directory]::CreateDirectory("$repo/tests")
        [IO.File]::WriteAllText("$repo/tests/Test-ConsumerMetadata.ps1",'param($DotnetPath,$Feed,$Version,$Work)')
        # Simulate the SDK service boundary for the synthetic signed ZIP.
        [IO.File]::AppendAllText("$repo/tools/Distribution.Common.ps1",@'

function Get-DistNuGetContentHash { return $scriptedContentHash }
'@)
        $null=Get-DistGit $repo @('add','.')
        $null=Get-DistGit $repo @('commit','-m','Isolated release inputs')
        $publish="$repo/tools/Publish-SharedRelease.ps1"
        $verify="$repo/tools/Test-SharedReleaseArtifacts.ps1"
        $repository='clcdpc/clc-deployment'
        $originalToken=$env:GH_TOKEN
        $originalKey=$env:CLC_NUGET_API_KEY
        $env:GH_TOKEN='fixture-token'
        $env:CLC_NUGET_API_KEY=$null
        $toolkit=New-ComponentFixture 'v1.2.3' 'toolkit'
    }
    AfterAll {
        $env:GH_TOKEN=$originalToken
        $env:CLC_NUGET_API_KEY=$originalKey
    }
    BeforeEach {
        $http=[ClcReleaseTests.RecordingHandler]::new()
        $global:ClcReleaseFixtureHttp=$http
    }
    AfterEach { $http.Dispose(); Remove-Variable ClcReleaseFixtureHttp -Scope Global }
    It 'publishes a toolkit without package, SDK, NuGet requests or key and preserves its immutable retry' {
        $verified=& $verify @toolkit
        $verified.manifest.component | Should -BeExactly 'toolkit'
        $verified.manifest.Contains('companion') | Should -BeFalse
        $verified.manifest.compatibility.packages.Count | Should -BeGreaterThan 0
        $release=@{id=100;target_commitish=$toolkit.SourceCommit;tag_name=$toolkit.Tag;prerelease=$false
            draft=$true;immutable=$false;assets=@();upload_url='https://uploads.github.com/repos/clcdpc/clc-deployment/releases/100/assets{?name,label}'}
        foreach ($lookup in 1,2) {
            $http.Enqueue(404,$null,$null)
            $http.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes('[]'))
        }
        Add-ReleaseResponse $release
        foreach ($name in 'release-manifest.json','Clc.Deployment-1.2.3.zip') {
            $http.Enqueue(201,$null,$null)
            $release.assets+=@{id=10+$release.assets.Count;name=$name;size=(Get-Item (Join-Path $toolkit.BundleRoot $name)).Length}
            Add-ReleaseResponse $release
        }
        $release.draft=$false
        $release.immutable=$true
        $http.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes('{}'))
        Add-ReleaseResponse $release
        $result=& $publish @toolkit -Repository $repository
        $result.nuGet | Should -BeExactly 'intentionally-omitted'
        $result.githubRelease | Should -BeExactly 'Published'
        Add-ReleaseResponse $release
        Add-ReleaseResponse $release
        (& $publish @toolkit -Repository $repository).githubRelease | Should -BeExactly 'Preserved'
        $http.Responses.Count | Should -Be 0
        $http.RequestUris -match 'nuget.org' | Should -BeNullOrEmpty
        @($http.RequestMethods -eq 'PATCH').Count | Should -Be 1
        $release.immutable=$false
        Add-ReleaseResponse $release
        { & $publish @toolkit -Repository $repository } | Should -Throw '*immutable=true*'
    }
    It 'refuses mixed artifacts, different manifest or producer attempt before publication' {
        $path=Join-Path $toolkit.BundleRoot 'release-manifest.json'
        $text=[IO.File]::ReadAllText($path)
        foreach ($word in 'toolkit','sourceCommit','compatibility') {
            [IO.File]::WriteAllText($path,$text.Replace($word,'wrong'))
            { & $publish @toolkit -Repository $repository } | Should -Throw '*manifest differs*'
        }
        [IO.File]::WriteAllText($path,$text)
        $wrong=$toolkit.Clone()
        $wrong.ExpectedManifestSha256='a'*64
        { & $verify @wrong } | Should -Throw '*manifest differs*'
        $wrong=$toolkit.Clone()
        $wrong.ProducerRunAttempt=3
        { & $verify @wrong } | Should -Throw '*producer attempt*'
        [IO.File]::WriteAllText((Join-Path $toolkit.BundleRoot 'undeclared.nupkg'),'invalid')
        { & $publish @toolkit -Repository $repository } | Should -Throw '*unexpected files*'
        $http.RequestUris.Count | Should -Be 0
    }
    It 'stages the declared package, verifies the signed download and refuses substitution on retry' {
        [IO.File]::WriteAllText("$repo/tools/release-plan.json",'{"component":"companion","version":"3.2.1"}')
        $null=Get-DistGit $repo @('commit','-am','Approve companion')
        $companion=New-ComponentFixture 'v-companion-3.2.1' 'companion'
        $manifest=(& $verify @companion).manifest
        $manifest.component | Should -BeExactly 'companion'
        $manifest.Contains('toolkit') | Should -BeFalse
        $manifest.companion.packageVersion | Should -BeExactly '3.2.1'
        $manifest.companion.sourceCommit | Should -BeExactly $companion.SourceCommit
        $path=Join-Path $companion.BundleRoot $manifest.companion.file
        $http.Enqueue(404,$null,$null)
        $http.Enqueue(404,$null,$null)
        $http.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes('[]'))
        (& $publish @companion -Repository $repository -PreflightOnly).nuGet | Should -BeExactly 'version-not-downloadable'
        @($http.RequestMethods -ne 'GET').Count | Should -Be 0
        $signed=Join-Path $TestDrive 'signed.nupkg'
        New-TestZip $signed (@(Get-TestZipEntries $path)+@(@{name='.signature.p7s';bytes=[byte[]]@(1)}))
        $release=@{id=200;target_commitish=$companion.SourceCommit;tag_name=$companion.Tag;prerelease=$false
            draft=$true;immutable=$false;assets=@()}
        foreach ($name in 'release-manifest.json',$manifest.companion.file) {
            $release.assets+=@{id=11+$release.assets.Count;name=$name;size=(Get-Item (Join-Path $companion.BundleRoot $name)).Length}
        }
        $priorSdk=$env:CLC_RELEASE_DOTNET
        $env:CLC_RELEASE_DOTNET=Join-Path $TestDrive 'fake-dotnet.ps1'
        $env:CLC_NUGET_API_KEY='fixture-only'
        $scriptedContentHash=$manifest.companion.nuGetContentHashSha512
        $calls=[Collections.Generic.List[string]]::new()
        [IO.File]::WriteAllText($env:CLC_RELEASE_DOTNET,@'
if ($args[0] -cne 'nuget') { throw 'Unexpected SDK command.' }
$calls.Add($args[1])
if ($args[1] -ceq 'push' -and (Get-FileHash $args[2]).Hash -ine $component.sha256) { throw 'Wrong package pushed.' }
exit 0
'@)
        try {
            $http.Enqueue(404,$null,$null)
            foreach ($i in 1..3) { Add-ReleaseResponse $release $companion.BundleRoot }
            $http.Enqueue(404,$null,$null)
            $http.Enqueue(200,$null,[IO.File]::ReadAllBytes($signed))
            foreach ($i in 1..2) { Add-ReleaseResponse $release $companion.BundleRoot }
            $release.draft=$false
            $release.immutable=$true
            $http.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes('{}'))
            Add-ReleaseResponse $release $companion.BundleRoot
            (& $publish @companion -Repository $repository).nuGet | Should -BeExactly 'published-and-verified'
            ($calls -join ',') | Should -BeExactly 'push,verify'
            $http.Responses.Count | Should -Be 0
            @($http.RequestMethods -eq 'PATCH').Count | Should -Be 1
        } finally {
            $env:CLC_RELEASE_DOTNET=$priorSdk
            $env:CLC_NUGET_API_KEY=$null
        }
        $before=$http.RequestUris.Count
        $zip=[IO.Compression.ZipFile]::Open($path,'Update')
        try { $null=$zip.CreateEntry('extra') } finally { $zip.Dispose() }
        { & $publish @companion -Repository $repository } | Should -Throw '*manifest differs*'
        $http.RequestUris.Count | Should -Be $before
    }
}
