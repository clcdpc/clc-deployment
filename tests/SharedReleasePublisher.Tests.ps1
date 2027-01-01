BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    . "$script:RepositoryRoot/tools/Distribution.Common.ps1"
    . "$script:RepositoryRoot/tools/SharedReleasePublisher.Common.ps1"

    . "$PSScriptRoot/Fixtures/ReleaseHttp.ps1"
}

Describe 'Shared release publisher behavior' {
BeforeEach {
    $script:workspace = New-TestWorkspace
    $script:packagePath = Join-Path $script:workspace 'Clc.Deployment.AspNetCore.0.1.0-beta.1.nupkg'
    $script:signedPackagePath = Join-Path $script:workspace 'signed.nupkg'
    $script:mismatchPackagePath = Join-Path $script:workspace 'mismatch.nupkg'
    $script:packageId = 'Clc.Deployment.AspNetCore'
    $script:sourceCommit = '0123456789abcdef0123456789abcdef01234567'
    $script:version = '0.1.0-beta.1'

    function New-ReleaseNuGetFixture {
        param([string] $Path,[string] $Version,[string] $Payload,[switch] $RepositorySignature)
        $nuspec = @"
<package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"><metadata><id>Clc.Deployment.AspNetCore</id><version>$Version</version><license type="expression">MIT</license><repository type="git" url="https://github.com/clcdpc/clc-deployment" commit="$script:sourceCommit" /></metadata></package>
"@
        $entries = @(
            @{ name='Clc.Deployment.AspNetCore.nuspec'; bytes=[Text.Encoding]::UTF8.GetBytes($nuspec) },
            @{ name='lib/net10.0/Clc.Deployment.AspNetCore.dll'; bytes=[Text.Encoding]::UTF8.GetBytes($Payload) }
        )
        if ($RepositorySignature) { $entries += @{ name='.signature.p7s'; bytes=[Text.Encoding]::UTF8.GetBytes('simulated NuGet repository signature') } }
        New-TestZip -Path $Path -Entries $entries
    }

    New-ReleaseNuGetFixture -Path $script:packagePath -Version $script:version -Payload 'package payload bytes'
    New-ReleaseNuGetFixture -Path $script:signedPackagePath -Version $script:version -Payload 'package payload bytes' -RepositorySignature
    New-ReleaseNuGetFixture -Path $script:mismatchPackagePath -Version $script:version -Payload 'different package payload' -RepositorySignature
}

AfterEach {
    Remove-TestWorkspace -Path $script:workspace
}

Context 'Restored package identity' {
    It 'requires the exact <_> even with a matching digest' -ForEach @('id','commit','repository','version') {
        . "$script:RepositoryRoot/tools/release/CompanionVerification.ps1"
        $expected=@{version=$script:version;sourceCommit=$script:sourceCommit;githubSha256=(Get-FileHash $script:packagePath).Hash.ToLowerInvariant();nugetSha256='a'*64}
        Assert-ClcCompanionPackage $script:packagePath $expected
        $entries=Get-TestZipEntries $script:packagePath
        $value=switch ($_) {
            id { $script:packageId }
            commit { $script:sourceCommit }
            repository { 'https://github.com/clcdpc/clc-deployment' }
            version { $script:version }
        }
        $spec=[Text.Encoding]::UTF8.GetString($entries[0].bytes)
        $entries[0].bytes=[Text.Encoding]::UTF8.GetBytes($spec.Replace($value,'different'))
        $file=Join-Path $script:workspace 'different.nupkg'
        New-TestZip $file $entries
        $expected.githubSha256=(Get-FileHash $file).Hash.ToLowerInvariant()
        { Assert-ClcCompanionPackage $file $expected } | Should -Throw '*identity or package bytes*'
    }
}

Context 'Signing-aware package verification' {
    It 'accepts an unsigned local package after NuGet adds its repository signature for a prerelease version' {
        $published = [IO.File]::ReadAllBytes($script:signedPackagePath)
        Test-SharedReleaseNuGetPackage -ExpectedPackagePath $script:packagePath -PublishedPackageBytes $published -ExpectedPackageId $script:packageId -ExpectedVersion $script:version -ExpectedSourceCommit $script:sourceCommit | Should -BeTrue
    }

    It 'accepts a stable version with the same package contents and a repository signature' {
        $stableVersion = '1.2.3'
        $stablePath = Join-Path $script:workspace 'stable.nupkg'
        $stableSignedPath = Join-Path $script:workspace 'stable-signed.nupkg'
        New-ReleaseNuGetFixture -Path $stablePath -Version $stableVersion -Payload 'stable package contents'
        New-ReleaseNuGetFixture -Path $stableSignedPath -Version $stableVersion -Payload 'stable package contents' -RepositorySignature
        $published = [IO.File]::ReadAllBytes($stableSignedPath)
        Test-SharedReleaseNuGetPackage -ExpectedPackagePath $stablePath -PublishedPackageBytes $published -ExpectedPackageId $script:packageId -ExpectedVersion $stableVersion -ExpectedSourceCommit $script:sourceCommit | Should -BeTrue
    }

    It 'rejects a real package content difference' {
        $published = [IO.File]::ReadAllBytes($script:mismatchPackagePath)
        Test-SharedReleaseNuGetPackage -ExpectedPackagePath $script:packagePath -PublishedPackageBytes $published -ExpectedPackageId $script:packageId -ExpectedVersion $script:version -ExpectedSourceCommit $script:sourceCommit | Should -BeFalse
    }

    It 'rejects a different package identity even when the payload is the same' {
        $otherIdentityPath = Join-Path $script:workspace 'other-version.nupkg'
        New-ReleaseNuGetFixture -Path $otherIdentityPath -Version '0.1.0-beta.2' -Payload 'package payload bytes' -RepositorySignature
        $published = [IO.File]::ReadAllBytes($otherIdentityPath)
        Test-SharedReleaseNuGetPackage -ExpectedPackagePath $script:packagePath -PublishedPackageBytes $published -ExpectedPackageId $script:packageId -ExpectedVersion $script:version -ExpectedSourceCommit $script:sourceCommit | Should -BeFalse
    }
}

Context 'NuGet publish and retry behavior' {
    It 'returns after an accepted submission without waiting for NuGet processing' {
        $script:pushCount = 0
        $script:publishedPackage = [IO.File]::ReadAllBytes($script:signedPackagePath)
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(404,$null,[byte[]]::new(0))
        $client = New-SharedReleaseHttpClient -Handler $handler
        $pushPackage = { param($Path,$ApiKey,$DotnetPath) $script:pushCount++; return 0 }
        try {
            $result = Invoke-SharedReleaseNuGetPublication -PackagePath $script:packagePath -PackageId $script:packageId -Version $script:version -SourceCommit $script:sourceCommit -NuGetClient $client -PushPackage $pushPackage -ApiKey 'fixture-key' -DotnetPath 'fixture-dotnet'

            $result | Should -BeExactly 'submitted-processing'
            $script:pushCount | Should -Be 1
            $handler.RequestUris.Count | Should -Be 1
            $handler.RequestUris[0] | Should -BeExactly 'https://api.nuget.org/v3-flatcontainer/clc.deployment.aspnetcore/0.1.0-beta.1/clc.deployment.aspnetcore.0.1.0-beta.1.nupkg'
            $handler.AuthorizationValues[0] | Should -BeNullOrEmpty
        } finally { $client.Dispose(); $handler.Dispose() }
    }

    It 'treats an already-published matching version as an idempotent retry without pushing again' {
        $script:pushCount = 0
        $script:publishedPackage = [IO.File]::ReadAllBytes($script:signedPackagePath)
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(200,$null,$script:publishedPackage)
        $client = New-SharedReleaseHttpClient -Handler $handler
        $pushPackage = { param($Path,$ApiKey,$DotnetPath) $script:pushCount++; return 0 }
        try {
            $result = Invoke-SharedReleaseNuGetPublication -PackagePath $script:packagePath -PackageId $script:packageId -Version $script:version -SourceCommit $script:sourceCommit -NuGetClient $client -PushPackage $pushPackage -ApiKey 'fixture-key' -DotnetPath 'fixture-dotnet'

            $result | Should -BeExactly 'already-published-identical'
            $script:pushCount | Should -Be 0
            $handler.RequestUris.Count | Should -Be 1
            $handler.AuthorizationValues[0] | Should -BeNullOrEmpty
        } finally { $client.Dispose(); $handler.Dispose() }
    }

    It 'rejects a conflicting already-published version without trying to overwrite it' {
        $script:pushCount = 0
        $script:publishedPackage = [IO.File]::ReadAllBytes($script:mismatchPackagePath)
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(200,$null,$script:publishedPackage)
        $client = New-SharedReleaseHttpClient -Handler $handler
        $pushPackage = { param($Path,$ApiKey,$DotnetPath) $script:pushCount++; return 0 }
        try {
            {
                Invoke-SharedReleaseNuGetPublication -PackagePath $script:packagePath -PackageId $script:packageId -Version $script:version -SourceCommit $script:sourceCommit -NuGetClient $client -PushPackage $pushPackage -ApiKey 'fixture-key' -DotnetPath 'fixture-dotnet'
            } | Should -Throw '*different identity or package contents*'
            $script:pushCount | Should -Be 0
            $handler.RequestUris.Count | Should -Be 1
            $handler.AuthorizationValues[0] | Should -BeNullOrEmpty
        } finally { $client.Dispose(); $handler.Dispose() }
    }
    It 'does not claim success when a rejected push is still unavailable' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(404,$null,[byte[]]::new(0))
        $handler.Enqueue(404,$null,[byte[]]::new(0))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            { Invoke-SharedReleaseNuGetPublication -PackagePath $script:packagePath -PackageId $script:packageId -Version $script:version -SourceCommit $script:sourceCommit -NuGetClient $client -PushPackage { return 1 } } | Should -Throw '*not downloadable for verification*'
            $handler.RequestUris.Count | Should -Be 2
        } finally { $client.Dispose(); $handler.Dispose() }
    }

    It 'accepts a failed push only when a concurrent publication matches' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(404,$null,[byte[]]::new(0))
        $handler.Enqueue(200,$null,[IO.File]::ReadAllBytes($script:signedPackagePath))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            Invoke-SharedReleaseNuGetPublication -PackagePath $script:packagePath -PackageId $script:packageId -Version $script:version -SourceCommit $script:sourceCommit -NuGetClient $client -PushPackage { return 1 } | Should -BeExactly 'already-published-identical'
        } finally { $client.Dispose(); $handler.Dispose() }
    }

    It 'rejects conflicting contents discovered after a failed push' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(404,$null,[byte[]]::new(0))
        $handler.Enqueue(200,$null,[IO.File]::ReadAllBytes($script:mismatchPackagePath))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            { Invoke-SharedReleaseNuGetPublication -PackagePath $script:packagePath -PackageId $script:packageId -Version $script:version -SourceCommit $script:sourceCommit -NuGetClient $client -PushPackage { return 1 } } | Should -Throw '*different identity or package contents*'
        } finally { $client.Dispose(); $handler.Dispose() }
    }

}

Context 'Draft GitHub release lookup and refresh' {
    It 'finds an existing draft when the tag endpoint returns no release' {
        $script:paths=[Collections.Generic.List[string]]::new()
        $getJson={
            param($Path)
            $script:paths.Add($Path)
            if ($Path.Contains('/tags/')) { return $null }
            return ,@(@{id=42L;tag_name='v0.1.0-beta.1';draft=$true})
        }
        $release=Get-SharedReleaseByTag -Repository 'clcdpc/clc-deployment' -Tag 'v0.1.0-beta.1' -GetJson $getJson
        $release.id | Should -Be 42
        $release.draft | Should -BeTrue
        $script:paths.Count | Should -Be 2
        $script:paths[1] | Should -BeExactly '/repos/clcdpc/clc-deployment/releases?per_page=100&page=1'
    }
    It 'refreshes a newly created draft by ID after an asset upload' {
        $getJson={
            param($Path)
            if ($Path -cne '/repos/clcdpc/clc-deployment/releases/42') { throw 'Draft must be refreshed by ID, not hidden tag endpoint.' }
            return @{id=42L;tag_name='v0.1.0-beta.1';draft=$true;assets=@(@{name='release-manifest.json'})}
        }
        $release=Get-SharedReleaseById -Repository 'clcdpc/clc-deployment' -ReleaseId 42 -GetJson $getJson
        $release.assets[0].name | Should -BeExactly 'release-manifest.json'
        $release.draft | Should -BeTrue
    }
    It 'uses the published release directly without listing drafts' {
        $getJson={
            param($Path)
            if (-not $Path.Contains('/tags/')) { throw 'Unexpected collection lookup.' }
            return @{id=42L;tag_name='v0.1.0-beta.1';draft=$false}
        }
        (Get-SharedReleaseByTag -Repository 'clcdpc/clc-deployment' -Tag 'v0.1.0-beta.1' -GetJson $getJson).draft | Should -BeFalse
    }
    It 'rejects a refresh that returns a different release ID' {
        { Get-SharedReleaseById example/app 42 { @{id=43} } } | Should -Throw '*release ID changed*'
    }
    It 'returns absent only after checking the draft collection' {
        $getJson={ param($Path) if ($Path.Contains('/tags/')) { return $null }; return ,@(@{tag_name='v9.0.0';id=9L;draft=$true}) }
        Get-SharedReleaseByTag -Repository 'clcdpc/clc-deployment' -Tag 'v0.1.0-beta.1' -GetJson $getJson | Should -BeNullOrEmpty
    }
    It 'scans <Total> releases with the requested draft at <MatchId>' -ForEach @(
        @{Total=0;MatchId=0;Pages=1}, @{Total=100;MatchId=0;Pages=2},
        @{Total=1000;MatchId=0;Pages=11}, @{Total=1234;MatchId=1175;Pages=12}, @{Total=1234;MatchId=0;Pages=13}
    ) {
        $script:pages=0
        $getJson={
            param($Path,$token)
            if ($Path.Contains('/tags/')) { return $null }
            $script:pages++
            $Path | Should -BeExactly ("/repos/example/app/releases?per_page=100&page="+$script:pages)
            $token.CanBeCanceled | Should -BeTrue
            return ,@(for ($id=1+100*($script:pages-1); $id -le [Math]::Min($Total,100*$script:pages); $id++) {
                $name=if ($id -eq $MatchId) {'v1'} else {'V1'}
                @{id=$id;tag_name=$name;draft=$true}
            })
        }
        $result=Get-SharedReleaseByTag example/app v1 $getJson
        if ($MatchId) { $result.id | Should -Be $MatchId; $result.draft | Should -BeTrue }
        else { $result | Should -BeNullOrEmpty }
        $script:pages | Should -Be $Pages
    }
    It 'fails closed on <Case> during release enumeration' -ForEach @(
        @{Case='missing page';Message='*bounded GitHub releases array*'},
        @{Case='object';Message='*bounded GitHub releases array*'}, @{Case='oversized';Message='*bounded GitHub releases array*'},
        @{Case='invalid item';Message='*Malformed GitHub release*'}, @{Case='missing tag';Message='*Malformed GitHub release*'},
        @{Case='invalid ID';Message='*Malformed GitHub release*'}, @{Case='duplicate tag';Message='*Multiple GitHub releases*'},
        @{Case='duplicate ID';Message='*pagination repeated*'}, @{Case='overlap';Message='*pagination repeated*'},
        @{Case='repeated page';Message='*pagination repeated*'}, @{Case='cycle';Message='*pagination repeated*'},
        @{Case='API error';Message='*fixture API failure*'}
    ) {
        $first=@(1..100 | ForEach-Object { @{id=$_;tag_name="other-$_"} })
        $getJson={
            param($Path)
            if ($Path.Contains('/tags/')) { return $null }
            if ($Path.EndsWith('page=1')) { return ,$first }
            switch ($Case) {
                'missing page' {return $null}
                object {return @{}}
                oversized {return ,(@($first[0])*101)}
                'invalid item' {return ,@(42)}
                'missing tag' {return ,@(@{id=101})}
                'invalid ID' {return ,@(@{id='101';tag_name='v1'})}
                'duplicate tag' {return ,@(@{id=101;tag_name='v1'},@{id=102;tag_name='v1'})}
                'duplicate ID' {return ,@(@{id=101;tag_name='v1'},@{id=101;tag_name='v2'})}
                overlap {return ,@($first[75],@{id=101;tag_name='v1'})}
                'repeated page' {return ,$first}
                cycle {
                    if ($Path.EndsWith('page=2')) {return ,@(101..200 | ForEach-Object { @{id=$_;tag_name="other-$_"} })}
                    return ,$first
                }
                'API error' {throw 'fixture API failure'}
            }
        }
        { Get-SharedReleaseByTag example/app v1 $getJson } | Should -Throw $Message
    }
    It 'rejects an empty page observed after the lookup deadline' {
        $getJson={
            param($path,$token)
            if ($path.Contains('/tags/')) { return $null }
            $null=$token.WaitHandle.WaitOne(3000)
            return ,@()
        }
        { Get-SharedReleaseByTag example/app v1 $getJson -Timeout ([TimeSpan]::FromMilliseconds(100)) } | Should -Throw '*lookup deadline exceeded*'
    }
}

Context 'Canonical toolkit release asset names' {
    BeforeEach {
        $identity=@{tag='v1.0.0';sourceCommit=$script:sourceCommit;prerelease=$false}
        $expected=@('Clc.Deployment-1.0.0.zip','Clc.Deployment.AspNetCore.1.0.0.nupkg','release-manifest.json') | ForEach-Object {
            @{name=$_;length=8;sha256=('a'*64)}
        }
        $release=@{tag_name=$identity.tag;target_commitish=$identity.sourceCommit;draft=$false;prerelease=$false
            assets=@($expected | ForEach-Object { @{name=$_.name;size=$_.length} })}
        $hash={ 'a'*64 }
    }
    It 'accepts all three canonical names and identifies only the missing draft asset' {
        @(Assert-SharedReleaseGitHubAssets $release $identity $expected $hash).Count | Should -Be 0
        $release.draft=$true
        $release.assets=$release.assets[1..2]
        (Assert-SharedReleaseGitHubAssets $release $identity $expected $hash -AllowMissing).name | Should -BeExactly 'Clc.Deployment-1.0.0.zip'
    }
    It 'rejects <Case> with matching toolkit bytes' -ForEach @(
        @{Case='miscased expected ZIP'}, @{Case='miscased observed package'}, @{Case='unexpected manifest'},
        @{Case='duplicate expected'}, @{Case='duplicate observed'}
    ) {
        switch ($Case) {
            'miscased expected ZIP' {$expected[0].name=$expected[0].name.ToLowerInvariant()}
            'miscased observed package' {$release.assets[1].name=$expected[1].name.ToLowerInvariant()}
            'unexpected manifest' {$release.assets[2].name='manifest.json'}
            'duplicate expected' {$extra=$expected[0].Clone(); $extra.name=$extra.name.ToLowerInvariant(); $expected+=@($extra)}
            'duplicate observed' {$extra=$release.assets[0].Clone(); $extra.name=$extra.name.ToLowerInvariant(); $release.assets+=@($extra)}
        }
        $unexpectedHash={ throw 'Unexpected download.' }
        { Assert-SharedReleaseGitHubAssets $release $identity $expected $unexpectedHash -AllowMissing } | Should -Throw '*asset name*'
    }
}

Context 'HTTP credential boundaries' {
    It 'downloads Actions artifacts from changing Azure storage hosts without forwarding the bearer token' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(302,'https://productionresultssa14.blob.core.windows.net/actions-results/artifact.zip?signature=fixture',[byte[]]::new(0))
        $handler.Enqueue(200,$null,[byte[]]::new(0))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,'https://api.github.com/repos/clcdpc/ssrs-web/actions/artifacts/42/zip')
            $response = Send-SharedReleaseHttpRequest -Client $client -Request $request -Repository clcdpc/ssrs-web -GitHubToken 'github-fixture-token' -GitHubAuthorization -AllowActionsStorageRedirect
            $response.Dispose()
            $handler.RequestUris.Count | Should -Be 2
            $handler.AuthorizationValues[0] | Should -BeExactly 'Bearer github-fixture-token'
            $handler.AuthorizationValues[1] | Should -BeNullOrEmpty
        } finally { $client.Dispose(); $handler.Dispose() }
    }
    It 'rejects a deceptive storage suffix before redirecting an artifact request' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(302,'https://productionresultssa14.blob.core.windows.net.example.invalid/artifact.zip',[byte[]]::new(0))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,'https://api.github.com/repos/clcdpc/ssrs-web/actions/artifacts/42/zip')
            { Send-SharedReleaseHttpRequest -Client $client -Request $request -Repository clcdpc/ssrs-web -GitHubToken 'github-fixture-token' -GitHubAuthorization -AllowActionsStorageRedirect } | Should -Throw '*not allowlisted*'
            $handler.RequestUris.Count | Should -Be 1
        } finally { $client.Dispose(); $handler.Dispose() }
    }
    It 'sends the GitHub token to the API request and omits it from an approved asset redirect' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(302,'https://release-assets.githubusercontent.com/release/asset',[byte[]]::new(0))
        $handler.Enqueue(200,$null,[byte[]]::new(0))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,'https://api.github.com/repos/clcdpc/clc-deployment/releases/assets/42')
            $response = Send-SharedReleaseHttpRequest -Client $client -Request $request -GitHubToken 'github-fixture-token' -GitHubAuthorization -AllowedRedirectHosts @('api.github.com','release-assets.githubusercontent.com')
            $response.Dispose()

            $handler.RequestUris.Count | Should -Be 2
            $handler.RequestUris[0] | Should -BeExactly 'https://api.github.com/repos/clcdpc/clc-deployment/releases/assets/42'
            $handler.AuthorizationValues[0] | Should -BeExactly 'Bearer github-fixture-token'
            $handler.RequestUris[1] | Should -BeExactly 'https://release-assets.githubusercontent.com/release/asset'
            $handler.AuthorizationValues[1] | Should -BeNullOrEmpty
        } finally { $client.Dispose(); $handler.Dispose() }
    }

    It 'sends no GitHub token to NuGet or its CDN redirect' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(302,'https://globalcdn.nuget.org/packages/package.nupkg',[byte[]]::new(0))
        $handler.Enqueue(200,$null,[byte[]]::new(0))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,'https://api.nuget.org/v3-flatcontainer/example/1.0.0/example.1.0.0.nupkg')
            $response = Send-SharedReleaseHttpRequest -Client $client -Request $request -AllowedRedirectHosts @('api.nuget.org','globalcdn.nuget.org')
            $response.Dispose()

            $handler.RequestUris.Count | Should -Be 2
            $handler.AuthorizationValues[0] | Should -BeNullOrEmpty
            $handler.RequestUris[1] | Should -BeExactly 'https://globalcdn.nuget.org/packages/package.nupkg'
            $handler.AuthorizationValues[1] | Should -BeNullOrEmpty
        } finally { $client.Dispose(); $handler.Dispose() }
    }

    It 'blocks a GitHub API redirect to NuGet before sending any redirected request' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $handler.Enqueue(302,'https://api.nuget.org/v3-flatcontainer/private/package.nupkg',[byte[]]::new(0))
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,'https://api.github.com/repos/clcdpc/clc-deployment/releases/assets/42')
            { Send-SharedReleaseHttpRequest -Client $client -Request $request -GitHubToken 'github-fixture-token' -GitHubAuthorization -AllowedRedirectHosts @('api.github.com','release-assets.githubusercontent.com') } | Should -Throw '*redirect destination is not allowlisted*'
            $handler.RequestUris.Count | Should -Be 1
            $handler.AuthorizationValues[0] | Should -BeExactly 'Bearer github-fixture-token'
        } finally { $client.Dispose(); $handler.Dispose() }
    }

    It 'refuses to attach GitHub authorization to an unrelated initial host' {
        $handler = [ClcReleaseTests.RecordingHandler]::new()
        $client = New-SharedReleaseHttpClient -Handler $handler
        try {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,'https://api.nuget.org/v3/index.json')
            { Send-SharedReleaseHttpRequest -Client $client -Request $request -GitHubToken 'github-fixture-token' -GitHubAuthorization -AllowedRedirectHosts @('api.nuget.org') } | Should -Throw '*GitHub authorization is restricted*'
            $handler.RequestUris.Count | Should -Be 0
        } finally { $client.Dispose(); $handler.Dispose() }
    }
}
}
