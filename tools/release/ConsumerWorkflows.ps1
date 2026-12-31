function Assert-ClcCommissioningCaller($Dispatch,$With) {
    if (-not $Dispatch -or -not $Dispatch['inputs'] -or -not $With) {
        throw 'Expose and forward the required commissioning inputs.'
    }
    $inputs=$Dispatch['inputs']
    $choices=@{target=@('DEV','Production');operation=@('Preview','Initialize','Validate')}
    foreach ($name in 'target','operation','adopt-existing','site-name','pool-name','https-bindings') {
        $field=$inputs[$name]
        if ($choices.ContainsKey($name)) {
            # Existing three-choice callers can opt into binding-only commissioning independently.
            if ($name -eq 'operation' -and $field -and $field['options'] -ccontains 'ConfigureHttps') {
                $choices.operation+='ConfigureHttps'
            }
            if (-not $field -or $field['type'] -cne 'choice' -or $field['required'] -cne 'true' -or
                (Compare-Object $choices[$name] @($field['options']) -CaseSensitive)) {
                throw "Expose the required commissioning $name choice with all supported options."
            }
            if ($name -eq 'operation' -and ($field['default'] ?? $field['options'][0]) -cne 'Preview') {
                throw 'Default the commissioning operation to Preview.'
            }
        } elseif (-not $field -and -not $With.ContainsKey($name)) {
            continue
        } elseif ($name -eq 'adopt-existing') {
            if (-not $field -or $field['type'] -cne 'boolean' -or ($field['default'] ?? 'false') -cne 'false') {
                throw 'Use an opt-in boolean for adopt-existing.'
            }
        } elseif (-not $field -or $field['type'] -cne 'string') {
            throw "Expose $name as a string override."
        }
        if ($With[$name] -cne ('${{ inputs.'+$name+' }}')) {
            throw "Forward the selected commissioning $name directly from inputs.$name."
        }
    }
}

function Assert-ClcConventionalVerification($PullRequest,$Call,$Branch) {
    # Accept the example or all PRs. Do not try to interpret expressions or globs.
    if ($null -ne $PullRequest -and $PullRequest.Count -ne 0 -and
        ($PullRequest.Count -ne 1 -or -not $PullRequest.ContainsKey('branches') -or
         $PullRequest['branches'].Count -ne 1 -or $PullRequest['branches'][0] -cne $Branch)) {
        throw "Use pull_request without filters or only branches: [$Branch] for routine qualification."
    }
    foreach ($key in 'if','needs','strategy') {
        if ($Call.ContainsKey($key)) {
            throw "Remove '$key' from the verification job so it runs on pull_request and workflow_dispatch."
        }
    }
}

# Actionlint already checks the needs graph for missing jobs and cycles. Follow
# required gates, since a skipped prerequisite normally skips its dependents.
function Assert-ClcConventionalJobs($Jobs,[string[]] $JobIds,$Event) {
    foreach ($id in $JobIds) {
        if ($Jobs[$id]['strategy']?.ContainsKey('matrix')) {
            throw "Job '$id' must run once per event. Remove its matrix."
        }
    }
    $context=if ($Event -eq 'push') {
        # No single literal ref or ref_name can cover every version tag.
        @{event_name=$Event;ref_type='tag'}
    } else {
        @{event_name=$Event;ref_type='branch';ref='refs/heads/master';ref_name='master'}
    }
    $seen=@{}
    $pending=$JobIds
    for ($i=0; $i -lt $pending.Count; $i++) {
        $id=$pending[$i]
        if ($seen[$id]) { continue }
        $seen[$id]=$true
        $job=$Jobs[$id]
        $condition=([string]$job['if']).Trim() -replace '^\$\{\{\s*|\s*\}\}$',''
        # Only classify a whole, simple condition. Never run a consumer expression.
        $blocked=$condition -match '^(failure\(\)|cancelled\(\)|!\s*github\.ref_protected)$'
        if ($condition -match "^github\.(event_name|ref_type|ref|ref_name)\s*(==|!=)\s*'([^']*)'$") {
            $expected=$context[$Matches[1]]
            $blocked=if ($Matches[2] -eq '==') { $expected -ne $Matches[3] } else { $expected -eq $Matches[3] }
        } elseif ($condition -eq 'github.ref_protected') {
            Write-Warning "Job '$id' skips unprotected refs, including opted-in private repositories."
        } elseif (-not $blocked -and $condition -and $condition -ne 'success()') {
            Write-Warning "Check the condition on '$id' for $Event in GitHub. Consumer verification cannot evaluate it."
            # A status function can override GitHub's implicit success() gate.
            if ($condition -match '\b(always|cancelled|failure|success)\s*\(') { continue }
        }
        if ($blocked) { throw "Job '$id' has a condition that excludes required $Event runs." }
        if ($job['needs']) { $pending+=@($job['needs']) }
    }
}

# Parse the three callers explicitly. The actual publication dependency selects
# the producer, even when a custom producer also configures a project.
function Test-ClcConsumerWorkflows {
    param($Configuration,[string] $SourceRoot,[string] $ToolsRoot)
    $assembly=Join-Path $ToolsRoot 'yaml/lib/net10.0/YamlDotNet.dll'
    $lock=Get-Content "$PSScriptRoot/../dependencies.lock.json" -Raw | ConvertFrom-Json
    if ((Get-FileHash -LiteralPath $assembly).Hash -ine $lock.yaml.assemblySha256) { throw 'YAML reader differs from the toolkit pin.' }
    Add-Type -Path $assembly
    $reader=[YamlDotNet.Serialization.DeserializerBuilder]::new().WithDuplicateKeyChecking().Build()
    $revision=$Configuration.orchestration.sharedRevision
    $prefix='clcdpc/clc-deployment/.github/workflows/application-'

    function Read-Caller($Kind,$File) {
        $path=Join-Path $SourceRoot $File
        & "$ToolsRoot/actionlint/actionlint.exe" -shellcheck= -pyflakes= $path | Out-Host
        if ($LASTEXITCODE) { throw "Check workflow syntax in $File." }
        $workflow=$reader.Deserialize([IO.File]::ReadAllText($path))
        $jobs=$workflow['jobs']
        $ids=@($jobs.Keys | Where-Object { $jobs[$_]['uses'] -ceq "$prefix$Kind.yml@$revision" })
        if ($ids.Count -ne 1) { throw "Check the $Kind workflow pin against orchestration.sharedRevision." }
        $job=$jobs[$ids[0]]
        $permissions=$job['permissions'] ?? $workflow['permissions']
        $events=$workflow['on']
        if ($Kind -ne 'release') {
            if ($permissions['contents'] -cne 'read' -or $permissions.Count -ne 1 -or $job.ContainsKey('secrets')) {
                throw "Use only contents read permission for $Kind."
            }
            if (-not $events.ContainsKey('workflow_dispatch')) { throw "Expected workflow_dispatch in $Kind caller." }
        }
        return @{id=$ids[0];job=$job;jobs=$jobs;events=$events;permissions=$permissions;defaults=$workflow['permissions']}
    }

    $release=Read-Caller release $Configuration.producer.workflowPath
    $jobs=$release.jobs
    $call=$release.job
    $permissions=$release.permissions
    if ($permissions['contents'] -cne 'write' -or $permissions['actions'] -cne 'read' -or $permissions['id-token'] -cne 'write') {
        throw 'The publication caller lacks the required permissions.'
    }
    $push=$release.events['push']
    if (-not $push -or -not $push['tags'] -or $call['with']['reference'] -cne '${{ github.ref_name }}' -or
        $call['with']['source-commit'] -cne '${{ github.sha }}') { throw 'Connect the release tag and commit to publication.' }
    $needs=@($call['needs'])
    if ($needs.Count -ne 1 -or -not $jobs.ContainsKey($needs[0])) { throw 'Select the qualified producer as the publication dependency.' }
    $jobId=$needs[0]
    $producer=$jobs[$jobId]
    $display=$producer['name'] ?? $jobId
    $conventional=$producer.ContainsKey('uses')
    if ($conventional) {
        if (@($push['tags']).Count -ne 1 -or $push['tags'][0] -cnotin @('v*','v**','v*.*.*')) {
            throw "Use the conventional release tag trigger ['v*'] to cover all four routes."
        }
        if ($producer['uses'] -cne "${prefix}build.yml@$revision") { throw 'Check conventional workflow pin.' }
        if ($producer['with']['reference'] -cne '${{ github.ref_name }}' -or $producer['with']['source-commit'] -cne '${{ github.sha }}') {
            throw 'Connect the release tag and commit to the build.'
        }
        $buildPermissions=$producer['permissions'] ?? $release.defaults
        if ($buildPermissions['contents'] -cne 'read' -or $buildPermissions['id-token'] -cne 'write') { throw 'Check build permissions.' }
        if (-not $Configuration.Contains('project') -or $Configuration.producer.job -cne 'build') { throw 'Select the application project and shared build producer.' }
        $display+=' / build'
    } else {
        if ($Configuration.producer.job -cne $jobId) { throw 'Custom producer job differs from the configuration.' }
        foreach ($step in $producer['steps']) {
            if ($step['uses'] -like 'actions/checkout@*' -and $step['with'] -and
                $step['with']['repository'] -eq 'clcdpc/clc-deployment' -and $step['with']['ref'] -cne $revision) {
                throw 'Custom toolkit checkout must use the same workflow pin.'
            }
        }
    }
    $expectedName=$Configuration.producer['jobName'] ?? $Configuration.producer.job
    if ($display -cne $expectedName) { throw "Check the producer job name. Expected $expectedName." }
    foreach ($output in 'producer-run-id','producer-run-attempt','artifact-id') {
        $expression='${{ fromJSON(needs.'+$jobId+'.outputs.'+$output+') }}'
        if ($call['with'][$output] -cne $expression -or (-not $conventional -and -not $producer['outputs'][$output])) {
            throw "Connect the producer $output output to publication."
        }
    }

    $initialize=Read-Caller initialize '.github/workflows/initialize-deployment.yml'
    Assert-ClcCommissioningCaller $initialize.events['workflow_dispatch'] $initialize.job['with']

    $verify=Read-Caller verify '.github/workflows/verify-deployment.yml'
    if (-not $verify.events.ContainsKey('pull_request') -or -not $verify.job['with'] -or
        $verify.job['with']['full'] -cne '${{ github.event_name == ''workflow_dispatch'' }}') {
        throw 'Use pull_request and forward full qualification on manual dispatch.'
    }
    if ($conventional) {
        Assert-ClcConventionalJobs $release.jobs @($jobId,$release.id) push
        Assert-ClcConventionalJobs $initialize.jobs $initialize.id workflow_dispatch
        Assert-ClcConventionalVerification $verify.events['pull_request'] $verify.job $Configuration.integrationBranch
    }
    return $conventional
}
