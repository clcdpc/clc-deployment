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
    $script:publish=[regex]::Match($script:workflow,'(?ms)^  publish:\r?\n(?<body>.*)\z').Groups['body'].Value
    $script:commissioning=Normalize-WorkflowLineEndings ([IO.File]::ReadAllText((Join-Path $script:RepositoryRoot 'docs/examples/shared-host-commissioning.yml')))
    $script:admitJob=[regex]::Match($script:commissioning,'(?ms)^  admit:\n(.*?)(?=^  host:)').Groups[1].Value
    $script:hostJob=[regex]::Match($script:commissioning,'(?ms)^  host:\n(.*)\z').Groups[1].Value
}

Describe 'Commissioning workflow admission and routing' {
    BeforeAll {
        $body=[regex]::Match($admitJob,'(?m)^        run: \|\n((?:          [^\n]*\n)+)')
        $body.Success | Should -BeTrue
        $admitScript=Join-Path $TestDrive 'admit.sh'
        [IO.File]::WriteAllText($admitScript,($body.Groups[1].Value -creplace '(?m)^ {10}',''))
        $gitShell=Get-DistGit $script:RepositoryRoot @('var','GIT_SHELL_PATH')
        $bash=Join-Path (Split-Path -Parent $gitShell) 'bash.exe'
    }

    It 'checks broader variable presence on the hosted dispatch job' {
        $commissioning | Should -Match '(?m)^on:\n  workflow_dispatch:$'
        $commissioning | Should -Not -Match '(?m)^  (push|pull_request|pull_request_target|workflow_call|workflow_run|schedule):'
        $commissioning | Should -Match '(?m)^permissions: \{\}$'
        $admitJob | Should -Match '(?m)^    runs-on: ubuntu-latest$'
        $admitJob | Should -Not -Match '(?m)^    (environment|permissions):'
        $admitJob | Should -Match '(?m)^        shell: bash$'
        $admitJob | Should -Match ('(?m)^          '+[regex]::Escape('BROAD_RUNTIME_ACCOUNT: ${{ vars.CLC_RUNTIME_ACCOUNT != '''' }}')+'$')
        $admitJob | Should -Match ('(?m)^          '+[regex]::Escape('BROAD_HTTPS_BINDINGS: ${{ vars.CLC_HTTPS_BINDINGS != '''' }}')+'$')
        [regex]::Matches($admitJob,'\bvars\b').Count | Should -Be 2
    }

    It 'uses the admitted target environment and runner without creating deployment records' {
        $hostJob | Should -Match '(?m)^    needs: admit$'
        $hostJob | Should -Match '(?m)^    environment:\n      name: \$\{\{ needs\.admit\.outputs\.target-id \}\}\n      deployment: false$'
        $hostJob | Should -Match '(?m)^    runs-on: \[self-hosted, Windows, X64, "\$\{\{ needs\.admit\.outputs\.target-id \}\}"\]$'
        $hostJob | Should -Match '(?m)^    permissions:\n      contents: read$'
        $hostJob | Should -Match '(?m)^          CLC_TARGET_ID: \$\{\{ needs\.admit\.outputs\.target-id \}\}$'
        $hostJob | Should -Match '(?m)^          CLC_RUNTIME_ACCOUNT: \$\{\{ vars\.CLC_RUNTIME_ACCOUNT \}\}$'
        $hostJob | Should -Match '(?m)^          CLC_HTTPS_BINDINGS: \$\{\{ vars\.CLC_HTTPS_BINDINGS \}\}$'
        $hostJob | Should -Match '(?m)^          CLC_HTTPS_OVERRIDE: \$\{\{ inputs\.https-bindings \}\}$'
        $hostJob | Should -Match '(?m)^          ref: \$\{\{ github\.sha \}\}\n          path: consumer\n          persist-credentials: false$'
        $hostJob | Should -Match '(?m)^          repository: clcdpc/clc-deployment\n          ref: [0-9a-f]{40}\n          path: machinery\n          persist-credentials: false$'
    }

    It 'runs the admission shell for <Case>' -ForEach @(
        foreach ($target in 'DEV','Production') {
            foreach ($operation in 'Preview','Initialize','Validate') {
                @{Case="$target $operation"; Overrides=@{TARGET=$target; OPERATION=$operation}; Route='example-'+$target.ToLowerInvariant()}
            }
        }
        @{Case='a different repository'; Overrides=@{GITHUB_REPOSITORY='other-org/example'}}
        @{Case='a push'; Overrides=@{GITHUB_EVENT_NAME='push'}}
        @{Case='a topic branch'; Overrides=@{GITHUB_REF='refs/heads/topic'}}
        @{Case='a tag named master'; Overrides=@{GITHUB_REF='refs/tags/master'}}
        @{Case='unprotected master'; Overrides=@{REF_PROTECTED='false'}}
        @{Case='missing ref protection evidence'; Overrides=@{REF_PROTECTED=''}}
        @{Case='a different workflow'; Overrides=@{GITHUB_WORKFLOW_REF='example-org/example/.github/workflows/other.yml@refs/heads/master'}}
        @{Case='a different workflow commit'; Overrides=@{GITHUB_WORKFLOW_SHA=('b'*40)}}
        @{Case='an invalid target'; Overrides=@{TARGET='dev'}}
        @{Case='an invalid operation'; Overrides=@{OPERATION='Deploy'}}
        @{Case='empty broader values'; Variables=@{CLC_RUNTIME_ACCOUNT=''; CLC_HTTPS_BINDINGS=''}; Route='example-dev'}
        @{Case='a binding override alone'; Overrides=@{CLC_HTTPS_OVERRIDE='[]'}; Route='example-dev'}
        @{Case='a broader account'; Variables=@{CLC_RUNTIME_ACCOUNT='private-account'}; Rejected='CLC_RUNTIME_ACCOUNT'}
        @{Case='broader bindings'; Variables=@{CLC_HTTPS_BINDINGS='[{"hostname":"private.example.org"}]'}; Rejected='CLC_HTTPS_BINDINGS'}
        @{Case='both broader values'; Variables=@{CLC_RUNTIME_ACCOUNT='private-account'; CLC_HTTPS_BINDINGS='[{"hostname":"private.example.org"}]'};
            Rejected='CLC_RUNTIME_ACCOUNT CLC_HTTPS_BINDINGS'}
        @{Case='a whitespace-only broader account'; Variables=@{CLC_RUNTIME_ACCOUNT=" `t "}; Rejected='CLC_RUNTIME_ACCOUNT'}
        @{Case='whitespace-only broader bindings'; Variables=@{CLC_HTTPS_BINDINGS=" `t "}; Rejected='CLC_HTTPS_BINDINGS'}
        @{Case='broader bindings with a dispatch override'; Variables=@{CLC_HTTPS_BINDINGS='[{"hostname":"private.example.org"}]'};
            Overrides=@{CLC_HTTPS_OVERRIDE='[]'}; Rejected='CLC_HTTPS_BINDINGS'}
    ) {
        param([hashtable] $Overrides=@{}, [hashtable] $Variables=@{}, [string] $Route, [string] $Rejected)
        $routeOutput=Join-Path $TestDrive 'admitted-target.txt'
        [IO.File]::WriteAllText($routeOutput,'')
        $inputs=@{
            APPLICATION_ID='example'; CONSUMER_REPOSITORY='example-org/example'; GITHUB_REPOSITORY='example-org/example'
            GITHUB_EVENT_NAME='workflow_dispatch'; GITHUB_REF='refs/heads/master'; REF_PROTECTED='true'
            GITHUB_WORKFLOW_REF='example-org/example/.github/workflows/initialize-deployment.yml@refs/heads/master'
            GITHUB_WORKFLOW_SHA=('a'*40); GITHUB_SHA=('a'*40); TARGET='DEV'; OPERATION='Preview'; GITHUB_OUTPUT=$routeOutput
            BROAD_RUNTIME_ACCOUNT=([string]$Variables['CLC_RUNTIME_ACCOUNT'] -cne '').ToString().ToLowerInvariant()
            BROAD_HTTPS_BINDINGS=([string]$Variables['CLC_HTTPS_BINDINGS'] -cne '').ToString().ToLowerInvariant()
        }
        $start=[Diagnostics.ProcessStartInfo]::new($bash)
        $start.CreateNoWindow=$true
        $start.RedirectStandardOutput=$true
        $start.RedirectStandardError=$true
        $null=$start.Environment.Remove('BASH_ENV')
        foreach ($entry in $inputs.GetEnumerator()) { $start.Environment[$entry.Key]=$entry.Value }
        foreach ($entry in $Overrides.GetEnumerator()) { $start.Environment[$entry.Key]=$entry.Value }
        foreach ($arg in @('--noprofile','--norc','-e','-o','pipefail',$admitScript)) { $start.ArgumentList.Add($arg) }
        $process=[Diagnostics.Process]::Start($start)
        try {
            $stdout=$process.StandardOutput.ReadToEndAsync()
            $stderr=$process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(10000)) { $process.Kill($true); throw 'Commissioning admission fixture timed out.' }
            $diagnostic=$stdout.GetAwaiter().GetResult()+$stderr.GetAwaiter().GetResult()
            $expectedExit=if ($Route) { 0 } else { 1 }
            $expectedOutput=if ($Route) { "target-id=$Route" } else { '' }
            $process.ExitCode | Should -Be $expectedExit -Because $diagnostic
            [IO.File]::ReadAllText($routeOutput).TrimEnd("`r","`n") | Should -BeExactly $expectedOutput
            if ($Rejected) {
                $diagnostic.TrimEnd("`r","`n") | Should -BeExactly "::error::Remove repository and organization definitions for $Rejected. Configure those variables exclusively in the ordinary target environment."
            }
        } finally { $process.Dispose() }
    }
}

Describe 'Shared release workflow permissions and artifact identity' {
    It 'keeps the runtime password out of tagged release workflows and commissioning' {
        $commissioning | Should -Not -Match 'CLC_RUNTIME_PASSWORD|secrets[.\[]|RuntimeCredential'
        $wrapper=Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'tools/release/Invoke-ClcHostCommissioning.ps1') -Raw
        $wrapper | Should -Not -Match 'RuntimeCredential|SecureString|PSCredential'
        foreach ($workflowName in @('application-build.yml','application-release.yml','application-deploy.yml')) {
            Get-Content -LiteralPath (Join-Path $script:RepositoryRoot ".github/workflows/$workflowName") -Raw |
                Should -Not -Match 'CLC_RUNTIME_PASSWORD'
        }
    }

    It 'queues commissioning and tagged deployment in the same serialized target group' {
        $paths=@('.github/workflows/application-deploy.yml','docs/examples/shared-host-commissioning.yml')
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

    It 'keeps pull request verification hosted and read-only' {
        $workflow | Should -Match '(?m)^  pull_request:\r?\n    branches: \[master\]$'
        $workflow | Should -Match '(?m)^permissions:\r?\n  contents: read$'
        $workflowHeader | Should -Not -Match 'pull_request_target|self-hosted|id-token:\s*write|contents:\s*write'
        $foundation | Should -Match '(?m)^    runs-on: windows-2022$'
        $foundation | Should -Not -Match 'id-token:\s*write|contents:\s*write|secrets\.'
        $publish | Should -Match "(?m)^    if: github\.event_name == 'push' && startsWith\(github\.ref, 'refs/tags/v'\)$"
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
    It 'runs all three stages from the tag and propagates build and publication failures' -ForEach @(
        @{Example='shared-conventional-build.yml'},@{Example='shared-prequalified-build.yml'},@{Example='shared-application-deploy.yml'}
    ) {
        $text=Normalize-WorkflowLineEndings ([IO.File]::ReadAllText((Join-Path $script:RepositoryRoot ('docs/examples/'+$Example))))
        $text | Should -Match "(?m)^    tags: \['v\*'\]$"
        $text | Should -Not -Match '(?m)^  (workflow_run|workflow_dispatch):|^    branches:'
        $publication=[regex]::Match($text,'(?ms)^  publication:\n(?<body>.*?)(?=^  deployment:)').Groups['body'].Value
        $deployment=[regex]::Match($text,'(?ms)^  deployment:\n(?<body>.*)\z').Groups['body'].Value
        $publication | Should -Match '(?m)^    needs: package$'
        $deployment | Should -Match '(?m)^    needs: publication$'
        foreach ($job in @($publication,$deployment)) {
            $job | Should -Not -Match '(?m)^    if:|continue-on-error:|always\('
            $job | Should -Match 'reference: \$\{\{ github.ref_name \}\}'
            $job | Should -Match 'source-commit: \$\{\{ github.sha \}\}'
        }
        foreach ($key in @('producer-run-id','producer-run-attempt','artifact-id')) {
            $publication | Should -Match ([regex]::Escape($key+': ${{ fromJSON(needs.package.outputs.'+$key+') }}'))
            $deployment | Should -Match ([regex]::Escape($key+': ${{ fromJSON(needs.publication.outputs.'+$key+') }}'))
        }
    }
    It 'exports the producer and upload identities from both package routes and the verified publication' {
        $build=Get-Content (Join-Path $script:RepositoryRoot '.github/workflows/application-build.yml') -Raw
        $custom=Get-Content (Join-Path $script:RepositoryRoot 'docs/examples/shared-prequalified-build.yml') -Raw
        $release=Get-Content (Join-Path $script:RepositoryRoot '.github/workflows/application-release.yml') -Raw
        foreach ($key in @('producer-run-id','producer-run-attempt','artifact-id')) {
            $stepKey=$key.Replace('-','_')
            $origin=if ($key -ceq 'artifact-id') {'upload.outputs.artifact-id'} else {'package.outputs.'+$stepKey}
            foreach ($text in @($build,$custom)) {
                $text | Should -Match ([regex]::Escape($key+': ${{ steps.'+$origin+' }}'))
                $text | Should -Match '(?m)^      - id: upload\r?\n        uses: actions/upload-artifact@'
            }
            $build | Should -Match ([regex]::Escape('value: ${{ jobs.build.outputs.'+$key+' }}'))
            $release | Should -Match ([regex]::Escape('value: ${{ jobs.release.outputs.'+$key+' }}'))
            $release | Should -Match ([regex]::Escape($key+': ${{ steps.publication.outputs.'+$stepKey+' }}'))
        }
    }
    It 'keeps deployment labels-only and authenticates current-run identity in every bootstrap' {
        foreach ($name in @('build','release','deploy')) {
            $text=Get-Content -LiteralPath (Join-Path $script:RepositoryRoot ('.github/workflows/application-'+$name+'.yml')) -Raw
            $text | Should -Match "'run_id','run_attempt'"
            $text | Should -Not -Match 'runner-group|runnerGroup|inputs.automatic'
        }
        $deployment=Get-Content -LiteralPath (Join-Path $script:RepositoryRoot '.github/workflows/application-deploy.yml') -Raw
        $deployment | Should -Match 'runs-on: \$\{\{ fromJSON\(needs.route.outputs.runner-labels\) \}\}'
        $deployment | Should -Match '(?m)^    environment: \$\{\{ needs\.route\.outputs\.environment \}\}\r?$'
        $deployment | Should -Not -Match '(?m)^\s+deployment:\s*false'
        $deployment | Should -Not -Match '(?m)^    runs-on:\r?\n      group:'
    }
}
