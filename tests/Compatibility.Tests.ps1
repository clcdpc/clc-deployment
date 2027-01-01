BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    . "$script:RepositoryRoot/tools/release/Release.Common.ps1"
    $policyPath=Join-Path $script:RepositoryRoot 'src/Clc.Deployment/compatibility.json'
    function Test-Policy($Value) {
        Read-DistCompatibility ([Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Compress -Depth 10)))
    }
}
Describe 'Toolkit-owned companion policy' {
    BeforeEach { $policy=Read-DistCompatibility (Read-DistFileBytes $policyPath) }
    It 'rejects undeclared <_>' -ForEach @('0.1.0-beta.24','0.1.0-beta.9999','0.1.0','0.1.*') {
        $version=$_
        { Get-ClcSupportedCompanion $policy $version } | Should -Throw '*unsupported*'
    }
    It 'rejects an unsupported <_> contract' -ForEach @('readinessContractVersion','validationContractVersion','applicationSchemaVersion','formatVersion') {
        $policy[$_]=3
        { Test-Policy $policy } | Should -Throw '*Unsupported compatibility*'
    }
    It 'rejects invalid, duplicate, ambiguous and missing entries' {
        $item=$policy.packages[0]
        $policy.packages=@($item,$item)
        { Test-Policy $policy } | Should -Throw '*duplicate*'
        $policy.packages[1]=$item.Clone()
        $policy.packages[1].version='2.0.0'
        $policy.packages[1].releaseTag='v-companion-2.0.0'
        { Test-Policy $policy } | Should -Throw '*ambiguous*'
        $policy.packages=@($item)
        $item.version='0.1.*'
        { Test-Policy $policy } | Should -Throw '*version*'
        $policy.packages=@()
        { Test-Policy $policy } | Should -Throw
        { Read-DistCompatibility ([Text.Encoding]::UTF8.GetBytes('{"formatVersion":1,"formatVersion":2}')) } | Should -Throw '*Duplicate*'
        { Read-DistCompatibility ([byte[]]@(123)) } | Should -Throw
    }
    It 'rejects malformed or missing <_>' -ForEach @('githubSha256','nugetSha256','nuGetContentHashSha512','dllSha256','sourceCommit','releaseTag') {
        $field=$_
        $policy.packages[0][$field]='invalid'
        { Test-Policy $policy } | Should -Throw
        $policy.packages[0].Remove($field)
        { Test-Policy $policy } | Should -Throw
    }
    It 'rejects a consumer-controlled compatibility field' {
        $config=Get-Content "$script:RepositoryRoot/docs/examples/shared-release.json" -Raw | ConvertFrom-Json -AsHashtable
        $config.orchestration.compatibility=$policy
        { Read-ClcConsumerConfiguration -Bytes ([Text.Encoding]::UTF8.GetBytes(($config | ConvertTo-Json -Depth 10))) } | Should -Throw
    }
    It 'rejects a changed or missing declaration at a pinned checkout' {
        $repo=Join-Path $TestDrive 'repo'
        $pin=& "$PSScriptRoot/Fixtures/New-ReleaseTestCheckout.ps1" $script:RepositoryRoot $repo
        $path=Join-Path $repo 'src/Clc.Deployment/compatibility.json'
        $null=Get-DistCompatibility $repo $pin
        [IO.File]::AppendAllText($path,' ')
        { Get-DistCompatibility $repo $pin } | Should -Throw '*raw committed*'
        [IO.File]::Delete($path)
        { Get-DistCompatibility $repo $pin } | Should -Throw
    }
    It 'checks custom publish dependencies even without a companion or lock' {
        $qualified=@{entryPoint='Probe.dll';requireDependencies=$true}
        $runtime='.NETCoreApp,Version=v10.0/win-x64'
        $deps=@{runtimeTarget=@{name=$runtime};targets=@{$runtime=@{}};libraries=@{}} | ConvertTo-Json -Depth 5
        $archive=Join-Path $TestDrive 'custom.zip'
        New-TestZip $archive @(@{name='application/Probe.deps.json';bytes=[Text.Encoding]::UTF8.GetBytes($deps)})
        Assert-ClcArchiveDependencies $archive $qualified ('b'*40)
        $wrong=Join-Path $TestDrive 'wrong.zip'
        New-TestZip $wrong @(@{name='application/Probe.deps.json';bytes=[Text.Encoding]::UTF8.GetBytes($deps.Replace('win-x64','win-x86'))})
        { Assert-ClcArchiveDependencies $wrong $qualified ('b'*40) } | Should -Throw '*win-x64*'
        $missing=Join-Path $TestDrive 'missing.zip'
        New-TestZip $missing @(@{name='application/Probe.dll';bytes=[byte[]]@(0)})
        { Assert-ClcArchiveDependencies $missing $qualified ('b'*40) } | Should -Throw '*dependencies*'
        Assert-ClcArchiveDependencies $missing @{entryPoint='Probe.dll'} ('b'*40)
    }
    It 'rejects an unexpected DLL without companion dependencies' {
        $archive=Join-Path $TestDrive 'unexpected.zip'
        New-TestZip $archive @(@{name='application/Clc.Deployment.AspNetCore.dll';bytes=[byte[]]@(0)})
        { Assert-ClcArchiveDependencies $archive @{entryPoint='Probe.dll'} ('b'*40) } | Should -Throw '*dependencies*'
    }
}
