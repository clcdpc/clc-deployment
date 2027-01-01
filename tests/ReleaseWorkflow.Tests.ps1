BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    . "$script:RepositoryRoot/tools/Distribution.Common.ps1"
    function Normalize-WorkflowLineEndings([string] $Text) {
        $Text.Replace("`r`n","`n").Replace("`r","`n")
    }
    $script:workflowPath=Join-Path $script:RepositoryRoot '.github/workflows/build-test-publish.yaml'
    $script:workflow=Normalize-WorkflowLineEndings ([IO.File]::ReadAllText($script:workflowPath))
    $script:workflowHeader=$script:workflow.Substring(0,$script:workflow.IndexOf('jobs:',[StringComparison]::Ordinal))
    $script:foundation=[regex]::Match($script:workflow,'(?ms)^  foundation:\r?\n(?<body>.*?)(?=^  publish:|\z)').Groups['body'].Value
    $script:publish=[regex]::Match($script:workflow,'(?ms)^  publish:\r?\n(?<body>.*?)(?=^  publish-toolkit:)').Groups['body'].Value
    $script:toolkitPublisher=[regex]::Match($script:workflow,'(?ms)^  publish-toolkit:\n(?<body>.*)\z').Groups['body'].Value
    $script:caller=Normalize-WorkflowLineEndings (Get-Content "$script:RepositoryRoot/docs/examples/shared-host-commissioning.yml" -Raw)
    $script:commissioning=Normalize-WorkflowLineEndings ([IO.File]::ReadAllText((Join-Path $script:RepositoryRoot '.github/workflows/application-initialize.yml')))
    $script:admitJob=[regex]::Match($script:commissioning,'(?ms)^  admit:\n(.*?)(?=^  host:)').Groups[1].Value
    $script:hostJob=[regex]::Match($script:commissioning,'(?ms)^  host:\n(.*)\z').Groups[1].Value
}

Describe 'Commissioning workflow admission and routing' {
    BeforeAll {
        . "$script:RepositoryRoot/tools/release/Workflow.Common.ps1"
        $config=Get-Content "$script:RepositoryRoot/docs/examples/shared-release.json" -Raw
    }

    It 'checks broader variable presence on the hosted dispatch job' {
        $caller | Should -Match '(?m)^on:\n  workflow_dispatch:$'
        $caller | Should -Not -Match '(?m)^  (push|pull_request|pull_request_target|workflow_call|workflow_run|schedule):'
        foreach ($file in $caller,$commissioning) {
            $file | Should -Match '(?m)^permissions:\n  contents: read$'
            $file | Should -Not -Match 'id-token:|secrets|RuntimeCredential|CLC_RUNTIME_PASSWORD'
        }
        $caller | Should -Match 'application-initialize\.yml@[a-f0-9]{40}'
        $caller | Should -Not -Match 'run:|runs-on:'
        $commissioning | Should -Match '(?m)^on:\n  workflow_call:$'
        $admitJob | Should -Match '(?m)^    runs-on: windows-2022$'
        $admitJob | Should -Not -Match '(?m)^    environment:'
        $admitJob | Should -Match 'Get-ClcCommissioningTarget'
        $admitJob | Should -Match 'job\.workflow_ref'
        $admitJob | Should -Match 'job\.workflow_sha'
        $admitJob | Should -Match ('(?m)^          '+[regex]::Escape('BROAD_RUNTIME_ACCOUNT: ${{ vars.CLC_RUNTIME_ACCOUNT != '''' }}')+'$')
        $admitJob | Should -Match ('(?m)^          '+[regex]::Escape('BROAD_HTTPS_BINDINGS: ${{ vars.CLC_HTTPS_BINDINGS != '''' }}')+'$')
        $admitJob | Should -Match ([regex]::Escape('CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID: ${{ vars.CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID }}'))
        $admitJob | Should -Match ('(?m)^          '+[regex]::Escape('BROAD_HOSTNAME: ${{ vars.CLC_HOSTNAME != '''' }}')+'$')
        [regex]::Matches($admitJob,'\bvars\b').Count | Should -Be 4
    }

    It 'uses the admitted target environment and runner without creating deployment records' {
        $hostJob | Should -Match '(?m)^    needs: admit$'
        $hostJob | Should -Match '(?m)^    environment:\n      name: \$\{\{ needs\.admit\.outputs\.target-id \}\}\n      deployment: false$'
        $admitJob | Should -Match '(?m)^      runner-group: \$\{\{ steps\.route\.outputs\.runner_group \}\}$'
        $hostJob | Should -Match '(?m)^    runs-on:\n      group: \$\{\{ needs\.admit\.outputs\.runner-group \}\}$'
        $commissioning | Should -Not -Match 'self-hosted|runner.labels|inputs\.runner|vars\..*runner|labels:'
        $hostJob | Should -Match '(?m)^          CLC_TARGET_ID: \$\{\{ needs\.admit\.outputs\.target-id \}\}$'
        $hostJob | Should -Match '(?m)^          CLC_HOSTNAME: \$\{\{ vars\.CLC_HOSTNAME \}\}$'
        $hostJob | Should -Match '(?m)^          CLC_RUNTIME_ACCOUNT: \$\{\{ vars\.CLC_RUNTIME_ACCOUNT \}\}$'
        $hostJob | Should -Match '(?m)^          CLC_HTTPS_BINDINGS: \$\{\{ vars\.CLC_HTTPS_BINDINGS \}\}$'
        $hostJob | Should -Match '(?m)^          CLC_HTTPS_OVERRIDE: \$\{\{ inputs\.https-bindings \}\}$'
        $hostJob | Should -Not -Match 'path: consumer|Initialize-ClcDeploymentHost'
        $hostJob | Should -Match 'Invoke-ClcHostCommissioning\.ps1 .*?-AdoptExisting'
        $hostJob | Should -Match 'Read-ClcConfigurationAtRevision'
        $commissioning | Should -Match 'repository: clcdpc/clc-deployment\n          ref: \$\{\{ job.workflow_sha \}\}\n          persist-credentials: false'
    }

    It 'executes dispatch admission for <Case>' -ForEach @(
        @{Case='mutable toolkit'; Overrides=@{SHARED_REF='clcdpc/clc-deployment/.github/workflows/application-initialize.yml@master'}}
        @{Case='other toolkit'; Overrides=@{SHARED_SHA=('c'*40);SHARED_REF=('clcdpc/clc-deployment/.github/workflows/application-initialize.yml@'+('c'*40))}}
        @{Case='adopt'; Overrides=@{ADOPT='true'}; Route='example-dev'}
        @{Case='adopt and validate'; Overrides=@{ADOPT='true';OPERATION='Validate'}}
        @{Case='adopt and bind'; Overrides=@{ADOPT='true';CLC_HTTPS_OVERRIDE='[]'}}
        foreach ($target in 'DEV','Production') {
            foreach ($operation in 'Preview','Initialize','ConfigureHttps','Validate') {
                @{Case="$target $operation"; Overrides=@{TARGET=$target; OPERATION=$operation}; Route='example-'+$target.ToLowerInvariant()}
            }
        }
        @{Case='an invalid application in the protected configuration'; ConfigReplacement=@('"applicationId": "example"','"applicationId": "not valid"')}
        @{Case='a different repository in the protected configuration'; ConfigReplacement=@('example-org/example','other-org/example')}
        @{Case='a different repository'; Overrides=@{GITHUB_REPOSITORY='other-org/example'}}
        @{Case='a push'; Overrides=@{GITHUB_EVENT_NAME='push'}}
        @{Case='a topic branch'; Overrides=@{GITHUB_REF='refs/heads/topic'}}
        @{Case='a tag named master'; Overrides=@{GITHUB_REF='refs/tags/master'}}
        foreach ($operation in 'Preview','Initialize','ConfigureHttps','Validate') {
            @{Case="private master $operation";Overrides=@{REF_PROTECTED='false';CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123';OPERATION=$operation};Route='example-dev'}
        }
        @{Case='private feature';Overrides=@{REF_PROTECTED='false';CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123';GITHUB_REF='refs/heads/topic'}}
        @{Case='private missing protection';Overrides=@{REF_PROTECTED='';CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'}}
        @{Case='public with opt-in';Overrides=@{REF_PROTECTED='false';CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'}}
        @{Case='unprotected master'; Overrides=@{REF_PROTECTED='false'}}
        @{Case='missing ref protection evidence'; Overrides=@{REF_PROTECTED=''}}
        @{Case='a different workflow'; Overrides=@{GITHUB_WORKFLOW_REF='example-org/example/.github/workflows/other.yml@refs/heads/master'}}
        @{Case='a different workflow commit'; Overrides=@{GITHUB_WORKFLOW_SHA=('b'*40)}}
        @{Case='an invalid target'; Overrides=@{TARGET='dev'}}
        @{Case='an invalid operation'; Overrides=@{OPERATION='Deploy'}}
        @{Case='empty broader values'; Variables=@{CLC_RUNTIME_ACCOUNT=''; CLC_HTTPS_BINDINGS=''}; Route='example-dev'}
        @{Case='a binding override alone'; Overrides=@{CLC_HTTPS_OVERRIDE='[]'}; Route='example-dev'}
        @{Case='broader hostname'; Variables=@{CLC_HOSTNAME='private.example.org'}; Rejected='CLC_HOSTNAME'}
        @{Case='configure with override'; Overrides=@{OPERATION='ConfigureHttps';SITE_NAME='Other'}}
        @{Case='configure and adopt'; Overrides=@{OPERATION='ConfigureHttps';ADOPT='true'}}
        @{Case='a broader account'; Variables=@{CLC_RUNTIME_ACCOUNT='private-account'}; Rejected='CLC_RUNTIME_ACCOUNT'}
        @{Case='broader bindings'; Variables=@{CLC_HTTPS_BINDINGS='[{"hostname":"private.example.org"}]'}; Rejected='CLC_HTTPS_BINDINGS'}
        @{Case='both broader values'; Variables=@{CLC_RUNTIME_ACCOUNT='private-account'; CLC_HTTPS_BINDINGS='[{"hostname":"private.example.org"}]'};
            Rejected='CLC_RUNTIME_ACCOUNT CLC_HTTPS_BINDINGS'}
        @{Case='a whitespace-only broader account'; Variables=@{CLC_RUNTIME_ACCOUNT=" `t "}; Rejected='CLC_RUNTIME_ACCOUNT'}
        @{Case='whitespace-only broader bindings'; Variables=@{CLC_HTTPS_BINDINGS=" `t "}; Rejected='CLC_HTTPS_BINDINGS'}
        @{Case='broader bindings with a dispatch override'; Variables=@{CLC_HTTPS_BINDINGS='[{"hostname":"private.example.org"}]'};
            Overrides=@{CLC_HTTPS_OVERRIDE='[]'}; Rejected='CLC_HTTPS_BINDINGS'}
    ) {
        param([hashtable] $Overrides=@{}, [hashtable] $Variables=@{}, [string] $Route, [string] $Rejected, [string[]] $ConfigReplacement)
        $inputs=@{
            GITHUB_REPOSITORY_ID='123'
            SHARED_SHA='a'*40; SHARED_REF='clcdpc/clc-deployment/.github/workflows/application-initialize.yml@'+('a'*40); ADOPT='false'; GITHUB_REPOSITORY='example-org/example'
            GITHUB_EVENT_NAME='workflow_dispatch'; GITHUB_REF='refs/heads/master'; REF_PROTECTED='true'
            GITHUB_WORKFLOW_REF='example-org/example/.github/workflows/initialize-deployment.yml@refs/heads/master'
            GITHUB_WORKFLOW_SHA=('a'*40); GITHUB_SHA=('a'*40); TARGET='DEV'; OPERATION='Preview'
            BROAD_HOSTNAME=([string]$Variables['CLC_HOSTNAME'] -cne '').ToString().ToLowerInvariant()
            BROAD_RUNTIME_ACCOUNT=([string]$Variables['CLC_RUNTIME_ACCOUNT'] -cne '').ToString().ToLowerInvariant()
            BROAD_HTTPS_BINDINGS=([string]$Variables['CLC_HTTPS_BINDINGS'] -cne '').ToString().ToLowerInvariant()
        }
        if ($ConfigReplacement) { $config=$config.Replace($ConfigReplacement[0],$ConfigReplacement[1]) }
        foreach ($entry in $Overrides.GetEnumerator()) { $inputs[$entry.Key]=$entry.Value }
        $api={
            param($method,$path)
            if ($method -ceq 'GET' -and $path -ceq '/repos/example-org/example') {
                if ($Case -eq 'public with opt-in') { return @{id=123;full_name='example-org/example';private=$false;visibility='public'} }
                return @{id=123;full_name='example-org/example';private=$true;visibility='private'}
            }
            if ($method -cne 'GET' -or $path -cne ('/repos/example-org/example/contents/.clc/release.json?ref='+('a'*40))) { throw 'Wrong revision' }
            @{type='file';encoding='base64';sha='f'*40;size=$config.Length;content=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($config))}
        }
        if ($Route) {
            $selected=Get-ClcCommissioningTarget $inputs $TestDrive $api
            $selected.targetId | Should -BeExactly $Route
            $selected.environment | Should -BeExactly $Route
            $selected.runnerGroup | Should -BeExactly ($Route -replace '^example-', 'clc-deployment-')
        } else {
            $message=if ($Rejected) { "*$Rejected*" } else { '*' }
            { Get-ClcCommissioningTarget $inputs $TestDrive $api } | Should -Throw -ExpectedMessage $message
        }
    }
}

Describe 'Shared release workflow permissions and artifact identity' {
    It 'keeps the runtime password out of tagged release workflows and commissioning' {
        $commissioning | Should -Not -Match 'CLC_RUNTIME_PASSWORD|secrets[.\[]|RuntimeCredential'
        $wrapper=Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'tools/release/Invoke-ClcHostCommissioning.ps1') -Raw
        $wrapper | Should -Not -Match 'RuntimeCredential|SecureString|PSCredential'
        foreach ($workflowName in @('application-build.yml','application-release.yml')) {
            Get-Content -LiteralPath (Join-Path $script:RepositoryRoot ".github/workflows/$workflowName") -Raw |
                Should -Not -Match 'CLC_RUNTIME_PASSWORD'
        }
    }

    It 'queues commissioning and tagged deployment in the same serialized target group' {
        $paths=@('.github/workflows/application-release.yml','.github/workflows/application-initialize.yml')
        $sources=@('route','admit')
        for ($index=0; $index -lt $paths.Count; $index++) {
            $group='clc-application-${{ github.repository }}-${{ needs.'+$sources[$index]+'.outputs.target-id }}'
            $policy="    concurrency:`n      group: $group`n      cancel-in-progress: false`n      queue: max"
            $content=Normalize-WorkflowLineEndings ([IO.File]::ReadAllText((Join-Path $script:RepositoryRoot $paths[$index])))
            $content | Should -Match ("(?m)^"+[regex]::Escape($policy)+'$')
        }
    }

    It 'normalizes Windows and Unix workflow line endings consistently' {
        $windowsWorkflow=[regex]::Replace($workflow,'(?<!\r)\n',"`r`n")
        Normalize-WorkflowLineEndings $windowsWorkflow | Should -BeExactly $workflow
    }

    It 'keeps synthetic consumer verification on a read-only hosted runner' {
        $verify=Get-Content "$script:RepositoryRoot/.github/workflows/application-verify.yml" -Raw
        $verify | Should -Match 'runs-on: windows-2022'
        $verify | Should -Match 'contents: read'
        $verify | Should -Match 'ref: \$\{\{ job\.workflow_sha \}\}'
        $verify | Should -Not -Match 'self-hosted|environment:|secrets|id-token|: write|persist-credentials: true'
        $verify | Should -Match 'Test-ClcApplicationIntegration\.ps1'
    }

    It 'keeps pull request verification hosted and read-only' {
        $workflow | Should -Match '(?m)^  pull_request:\r?\n    branches: \[master\]$'
        $workflow | Should -Match '(?m)^permissions:\r?\n  contents: read$'
        $workflowHeader | Should -Not -Match 'pull_request_target|self-hosted|id-token:\s*write|contents:\s*write'
        $foundation | Should -Match '(?m)^    runs-on: windows-2022$'
        $foundation | Should -Not -Match 'id-token:\s*write|contents:\s*write|secrets\.'
        $publish | Should -Match "(?m)^    if: github\.event_name == 'push' && startsWith\(github\.ref, 'refs/tags/v'\) && startsWith\(github\.ref, 'refs/tags/v-companion-'\)$"
    }

    It 'keeps the toolkit route behind tag approval and outside OIDC and NuGet publishing' {
        $toolkitPublisher | Should -Match "(?m)^    if: github\.event_name == 'push' && startsWith\(github\.ref, 'refs/tags/v'\) && !startsWith\(github\.ref, 'refs/tags/v-companion-'\)$"
        $toolkitPublisher | Should -Match '(?m)^    environment: nuget-production$'
        $toolkitPublisher | Should -Match '(?ms)^    permissions:\n      contents: write\n    steps:'
        $toolkitPublisher | Should -Not -Match 'id-token|NuGet/login|NUGET_API_KEY|Initialize-PinnedSdk'
        foreach ($step in 'release-checkout','release-scratch','release-download','release-verify','release-preflight') {
            $toolkitPublisher | Should -Match ("(?m)^      - \*"+$step+"$")
            $publish | Should -Match ("(?m)^      - &"+$step+"$")
        }
        $toolkitPublisher | Should -Match 'Publish-SharedRelease\.ps1'
        $foundation | Should -Match 'Test-PublishedCompanions\.ps1'
        $foundation | Should -Match 'Pack and test Clc.Deployment.AspNetCore\n        shell: pwsh'
    }

    It 'requires native Preview and Initialize on both pull requests and release tags' {
        $native=[regex]::Match($foundation,'(?ms)^      - name: Run offline and Windows-native toolkit tests\n(?<body>.*?)(?=^      - name:|\z)').Groups['body'].Value
        $native | Should -Match "(?m)^          CLC_REQUIRE_NATIVE_PREVIEW: '1'$"
        $native | Should -Match "(?m)^          CLC_REQUIRE_NATIVE_INITIALIZE: '1'$"
        $native | Should -Match 'tools/Test-Foundation\.ps1'
        $native | Should -Not -Match '(?m)^        (if:|continue-on-error:)'
        $foundation | Should -Not -Match '(?m)^    if:'
    }

    It 'limits publication permission to protected release tags and excludes historical synthetic tags' {
        $publish | Should -Match '(?m)^    environment: nuget-production$'
        $publish | Should -Match '(?ms)^    permissions:\r?\n      contents: write\r?\n      id-token: write$'
        $workflow | Should -Match "(?m)^    tags: \['v\*', '!v9999\.9999\.9999-dev\.\*'\]$"
        $workflow | Should -Match '(?m)^      - name: Validate shared release tag$'
        $workflow | Should -Match '(?m)^\s*uses: NuGet/login@[0-9a-f]{40}'
        $workflow | Should -Match '(?m)^          user: mfields$'
        $workflow | Should -Not -Match 'NUGET_PUBLISHER_USERNAME'
    }

    It 'publishes the exact tested artifacts from the producing run without rebuilding' {
        $foundation | Should -Match 'New-SharedReleaseArtifacts\.ps1'
        $foundation | Should -Match 'actions/upload-artifact@b7c566a772e6b6bfb58ed0dc250532a479d7789f # v6\.0\.0, Node\.js 24'
        $publish | Should -Match 'actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131 # v7\.0\.0, Node\.js 24'
        $publish | Should -Match 'Test-SharedReleaseArtifacts\.ps1'
        $publish | Should -Match 'Publish-SharedRelease\.ps1'
        $publish | Should -Not -Match 'New-SharedReleaseArtifacts\.ps1|New-ToolkitDistribution\.ps1|dotnet pack'
        $publish | Should -Not -Match '--skip-duplicate|(?m)^\s+NUGET_API_KEY\s*:'
    }

    It 'binds checkout, candidate naming and both package builders to the selected source' {
        foreach ($job in @($foundation,$publish)) {
            $job | Should -Match '(?m)^          persist-credentials: false\n          fetch-depth: 0\n          ref: \$\{\{ env.CLC_SOURCE_COMMIT \}\}$'
            $job | Should -Not -Match '(?m)^ +CLC_SOURCE_COMMIT:'
        }
        $foundation | Should -Match 'env.CLC_SOURCE_COMMIT \}\}\n      - name: Verify checked-out source commit\n'
        $foundation | Should -Match 'Test-Candidate\.ps1 -ExpectedSourceCommit \$env:CLC_SOURCE_COMMIT'
        $foundation | Should -Match '(?m)^          name: clc-candidate-\$\{\{ env.CLC_SOURCE_COMMIT \}\}-\$\{\{ github.run_attempt \}\}$'
        $foundation | Should -Match ([regex]::Escape('$artifactName = ''clc-release-'' + $env:CLC_SOURCE_COMMIT + ''-'' + $env:GITHUB_RUN_ATTEMPT'))
        foreach ($job in @($foundation,$publish)) {
            $job | Should -Match 'CLC_RELEASE_TAG: \$\{\{ github.ref_name \}\}'
            $job | Should -Match 'SharedReleaseArtifacts\.ps1 .*-Tag \$env:CLC_RELEASE_TAG -SourceCommit \$env:CLC_SOURCE_COMMIT'
        }
    }

    It 'replays a push, an earlier push after master advances, a PR head and an annotated tag' {
        $repo=Join-Path $TestDrive 'repo'
        $original=& "$PSScriptRoot/Fixtures/New-ReleaseTestCheckout.ps1" $script:RepositoryRoot $repo
        $null=Get-DistGit $repo @('tag','-a','v1.2.3','-m','Original event')
        [IO.File]::WriteAllText((Join-Path $repo 'later.txt'),'later master source')
        $null=Get-DistGit $repo @('add','later.txt')
        $null=Get-DistGit $repo @('commit','-m','Advance master')
        $latest=Get-DistGit $repo @('rev-parse','HEAD')
        $pr=Get-DistGit $repo @('commit-tree',($original+'^{tree}'),'-p',$original,'-m','PR head')
        $merge=Get-DistGit $repo @('commit-tree',($latest+'^{tree}'),'-p',$latest,'-p',$pr,'-m','Synthetic PR merge')

        $selector=[regex]::Match($workflowHeader,'(?m)^  CLC_SOURCE_COMMIT: \$\{\{ (.+?) \|\| (.+?) \}\}$')
        $selector.Success | Should -BeTrue
        $guard=[regex]::Match($foundation,'Verify checked-out source commit\n        shell: pwsh\n        run: \|\n((?:          [^\n]+\n)+)')
        $guard.Success | Should -BeTrue
        $verifyHead=[scriptblock]::Create($guard.Groups[1].Value)
        $before=$env:CLC_SOURCE_COMMIT
        Push-Location -LiteralPath $repo
        try {
            foreach ($event in @(
                @{Ref='refs/heads/master'; Sha=$latest; Head=$null; Expected=$latest}
                @{Ref='refs/heads/master'; Sha=$original; Head=$null; Expected=$original}
                @{Ref='refs/pull/1/merge'; Sha=$merge; Head=$pr; Expected=$pr}
                @{Ref='refs/tags/v1.2.3'; Sha=$original; Head=$null; Expected=$original}
            )) {
                $context=@{'github.event.pull_request.head.sha'=$event.Head; 'github.sha'=$event.Sha; 'github.ref'=$event.Ref}
                $selected=$context[$selector.Groups[1].Value]
                if (-not $selected) { $selected=$context[$selector.Groups[2].Value] }
                $selected | Should -BeExactly $event.Expected
                $null=Get-DistGit $repo @('checkout','--detach',$selected)
                $env:CLC_SOURCE_COMMIT=$selected
                & $verifyHead
            }
            (& ./tools/Test-SharedReleaseTag.ps1 -RepositoryRoot $repo -Tag v1.2.3 -SourceCommit $original).sourceCommit | Should -BeExactly $original
            $output=Join-Path $TestDrive 'candidate'
            $null=Get-DistGit $repo @('switch','master')
            { & $verifyHead } | Should -Throw '*HEAD differs*'
            { & ./tools/Test-Candidate.ps1 -OutputRoot $output -ExpectedSourceCommit $original } | Should -Throw '*HEAD differs*'
            Test-Path -LiteralPath $output | Should -BeFalse

            $null=Get-DistGit $repo @('checkout','--detach',$original)
            $pwsh=Join-Path $PSHOME 'pwsh.exe'
            $candidateJson=& $pwsh -NoProfile -NonInteractive -CommandWithArgs '
                & $args[0] -OutputRoot $args[1] -ExpectedSourceCommit $args[2] | ConvertTo-Json -Depth 8 -Compress
            ' './tools/Test-Candidate.ps1' $output $original
            $LASTEXITCODE | Should -Be 0
            $candidate=$candidateJson | ConvertFrom-Json
            $candidate.sourceCommit | Should -BeExactly $original
            $zip=[IO.Compression.ZipFile]::OpenRead((Join-Path $output 'toolkit.zip'))
            try { $record=Read-DistJson (Read-DistEntry $zip.GetEntry('distribution.json')) }
            finally { $zip.Dispose() }
            $record.sourceCommit | Should -BeExactly $original
            $record.sourceFiles.path | Should -Not -Contain 'later.txt'
        } finally {
            Pop-Location
            $env:CLC_SOURCE_COMMIT=$before
        }
    }
}

Describe 'Tag-authoritative consumer release chain' {
    It 'qualifies the exact producer before invoking the shared release workflow in <Example>' -ForEach @(
        @{Example='shared-conventional-build.yml'},@{Example='shared-prequalified-build.yml'},@{Example='shared-application-deploy.yml'}
    ) {
        $text=Normalize-WorkflowLineEndings ([IO.File]::ReadAllText((Join-Path $script:RepositoryRoot ('docs/examples/'+$Example))))
        $text | Should -Match "(?m)^    tags: \['v\*'\]$"
        $text | Should -Not -Match '(?m)^  (workflow_run|workflow_dispatch):|^    branches:'
        $publication=[regex]::Match($text,'(?ms)^  publication:\n(?<body>.*)\z').Groups['body'].Value
        $publication | Should -Match '(?m)^    needs: package$'
        $publication | Should -Match 'reference: \$\{\{ github.ref_name \}\}'
        $publication | Should -Match 'source-commit: \$\{\{ github.sha \}\}'
        $publication | Should -Match 'artifact-id: \$\{\{ fromJSON\(needs.package.outputs.artifact-id\) \}\}'
    }
    It 'passes the exact verified digest directly from publication to routing and deployment' {
        $workflow=Normalize-WorkflowLineEndings (Get-Content (Join-Path $script:RepositoryRoot '.github/workflows/application-release.yml') -Raw)
        $workflow | Should -Match '(?m)^      archive-sha256: \$\{\{ steps\.publication\.outputs\.archive_sha256 \}\}$'
        $workflow | Should -Match '(?m)^  route:\n    needs: release$'
        $workflow | Should -Match '(?m)^  deploy:\n    needs: \[release, route\]$'
        $workflow | Should -Match '(?m)^  release:\n    runs-on: windows-2022$'
        $workflow | Should -Match '(?m)^  route:\n    needs: release\n    runs-on: windows-2022$'
        $workflow | Should -Match '(?m)^      runner-group: \$\{\{ steps\.routing\.outputs\.runner_group \}\}$'
        $workflow | Should -Match "(?m)^    if: needs\.route\.outputs\.deploy == 'true'$"
        $workflow | Should -Match '(?m)^    environment: \$\{\{ needs\.route\.outputs\.environment \}\}\n    runs-on:\n      group: \$\{\{ needs\.route\.outputs\.runner-group \}\}$'
        $workflow | Should -Match '(?m)^          CLC_HOSTNAME: \$\{\{ vars\.CLC_HOSTNAME \}\}$'
        $workflow | Should -Match '(?m)^          CLC_HTTPS_BINDINGS: \$\{\{ vars\.CLC_HTTPS_BINDINGS \}\}$'
        $workflow | Should -Match 'BROAD_HOSTNAME: \$\{\{ vars\.CLC_HOSTNAME != '
        $workflow | Should -Not -Match 'self-hosted|runner.labels|inputs\.runner|vars\..*runner|labels:'
        (Get-Content "$script:RepositoryRoot/.github/workflows/application-build.yml" -Raw) | Should -Match 'runs-on: windows-2022'
        @([regex]::Matches($workflow,'needs\.release\.outputs\.archive-sha256')).Count | Should -Be 2
    }
}
