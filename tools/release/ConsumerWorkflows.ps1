function Assert-ClcCommissioningCaller($Dispatch,$With) {
    if (-not $Dispatch -or -not $Dispatch['inputs'] -or -not $With) {
        throw 'Expose and forward the required commissioning inputs.'
    }
    $inputs=$Dispatch['inputs']
    $choices=@{target=@('DEV','Production');operation=@('Preview','Initialize','Validate')}
    foreach ($name in 'target','operation','adopt-existing','site-name','pool-name','https-bindings') {
        $field=$inputs[$name]
        if ($choices.ContainsKey($name)) {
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

# Parse actual workflow mappings. GitHub settings and the safety of custom
# producer steps still require review by the repository owner.
function Test-ClcConsumerWorkflows {
    param($Configuration,[string] $SourceRoot,[string] $ToolsRoot)
    $assembly=Join-Path $ToolsRoot 'yaml/lib/net10.0/YamlDotNet.dll'
    $lock=Get-Content "$PSScriptRoot/../dependencies.lock.json" -Raw | ConvertFrom-Json
    if ((Get-FileHash -LiteralPath $assembly).Hash -ine $lock.yaml.assemblySha256) { throw 'YAML reader differs from the toolkit pin.' }
    Add-Type -Path $assembly
    $reader=[YamlDotNet.Serialization.DeserializerBuilder]::new().WithDuplicateKeyChecking().Build()
    $revision=$Configuration.orchestration.sharedRevision
    $prefix='clcdpc/clc-deployment/.github/workflows/application-'
    $files=@{initialize='.github/workflows/initialize-deployment.yml';verify='.github/workflows/verify-deployment.yml';release=$Configuration.producer.workflowPath}
    foreach ($kind in $files.Keys) {
        $path=Join-Path $SourceRoot $files[$kind]
        & "$ToolsRoot/actionlint/actionlint.exe" -shellcheck= -pyflakes= $path | Out-Host
        if ($LASTEXITCODE) { throw "Check workflow syntax in $($files[$kind])." }
        $workflow=$reader.Deserialize([IO.File]::ReadAllText($path))
        $jobs=$workflow['jobs']
        $expected="$prefix$kind.yml@$revision"
        $calls=@($jobs.Values | Where-Object { $_['uses'] -ceq $expected })
        if ($calls.Count -ne 1) { throw "Check the $kind workflow pin against orchestration.sharedRevision." }
        $call=$calls[0]
        $permissions=$call['permissions'] ?? $workflow['permissions']
        if ($kind -ne 'release') {
            if ($permissions['contents'] -cne 'read' -or $permissions.Count -ne 1 -or $call.ContainsKey('secrets')) {
                throw "Use only contents read permission for $kind."
            }
            $events=$workflow['on']
            if (-not $events.ContainsKey('workflow_dispatch')) { throw "Expected workflow_dispatch in $kind caller." }
            if ($kind -eq 'initialize') {
                Assert-ClcCommissioningCaller $events['workflow_dispatch'] $call['with']
            } elseif (-not $events.ContainsKey('pull_request') -or -not $call['with'] -or
                $call['with']['full'] -cne '${{ github.event_name == ''workflow_dispatch'' }}') {
                throw 'Use pull_request and forward full qualification on manual dispatch.'
            }
            continue
        }
        if ($permissions['contents'] -cne 'write' -or $permissions['actions'] -cne 'read' -or $permissions['id-token'] -cne 'write') {
            throw 'The publication caller lacks the required permissions.'
        }
        $push=$workflow['on']['push']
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
            $buildPermissions=$producer['permissions'] ?? $workflow['permissions']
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
    }
    return $conventional
}
