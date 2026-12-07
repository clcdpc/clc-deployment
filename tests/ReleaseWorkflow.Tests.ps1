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
}

Describe 'Shared release workflow permissions and artifact identity' {
    It 'routes <Channel> commissioning to the ordinary target environment and dedicated runner' -ForEach @(
        @{Channel='DEV';Suffix='dev'},@{Channel='Production';Suffix='production'}
    ) {
        $commissioning=Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'docs/examples/shared-host-commissioning.yml') -Raw
        $commissioning | Should -Match ([regex]::Escape(('{0}) target_id="$APPLICATION_ID-{1}" ;;' -f $Channel,$Suffix)))
        $commissioning | Should -Match ([regex]::Escape('echo "target-id=$target_id" >> "$GITHUB_OUTPUT"'))
        $commissioning | Should -Match '(?m)^    environment: \$\{\{ needs\.admit\.outputs\.target-id \}\}\r?$'
        $commissioning | Should -Match '(?m)^    runs-on: \[self-hosted, Windows, X64, "\$\{\{ needs\.admit\.outputs\.target-id \}\}"\]\r?$'
        $commissioning | Should -Match '(?m)^          CLC_TARGET_ID: \$\{\{ needs\.admit\.outputs\.target-id \}\}\r?$'
    }

    It 'admits only an exact dispatch of the protected master commissioning workflow' {
        $commissioning=Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'docs/examples/shared-host-commissioning.yml') -Raw
        $commissioning | Should -Match '(?m)^on:\r?\n  workflow_dispatch:\r?$'
        $commissioning | Should -Not -Match '(?m)^  (push|pull_request|pull_request_target|workflow_call|workflow_run|schedule):'
        $commissioning | Should -Match '\$GITHUB_REPOSITORY" != "\$CONSUMER_REPOSITORY"'
        $commissioning | Should -Match '\$GITHUB_EVENT_NAME" != ''workflow_dispatch'''
        $commissioning | Should -Match '\$GITHUB_REF" != ''refs/heads/master'' \|\| "\$REF_PROTECTED" != ''true'''
        $commissioning | Should -Match '\$GITHUB_WORKFLOW_REF" != "\$CONSUMER_REPOSITORY/\.github/workflows/initialize-deployment\.yml@refs/heads/master"'
        $commissioning | Should -Match '\$GITHUB_WORKFLOW_SHA" != "\$GITHUB_SHA"'
        $commissioning | Should -Match '(?m)^    needs: admit\r?$'
        $commissioning | Should -Match '(?m)^          ref: \$\{\{ github.sha \}\}\r?\n          path: consumer\r?\n          persist-credentials: false\r?$'
        $commissioning | Should -Match '(?m)^          repository: clcdpc/clc-deployment\r?\n          ref: [0-9a-f]{40}\r?\n          path: machinery\r?\n          persist-credentials: false\r?$'
    }

    It 'keeps the runtime password out of tagged release workflows and commissioning' {
        $commissioning=Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'docs/examples/shared-host-commissioning.yml') -Raw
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
        $deployment | Should -Not -Match '(?m)^    runs-on:\r?\n      group:'
    }
}
