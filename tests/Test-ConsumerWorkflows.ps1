param($SourceRoot,$ToolsRoot,$Work)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../tools/release/Workflow.Common.ps1"
. "$PSScriptRoot/../tools/release/ConsumerWorkflows.ps1"
$configPath=Join-Path $SourceRoot '.clc/release.json'
$config=Read-ClcConsumerConfiguration $configPath
$directory=Join-Path $SourceRoot '.github/workflows'
if (-not (Test-ClcConsumerWorkflows $config $SourceRoot $ToolsRoot)) { throw 'Expected conventional caller.' }

function Test-CallerChange($File,$Before,$After,$Failure) {
    $path=Join-Path $directory "$File.yml"
    $original=[IO.File]::ReadAllText($path)
    $modified=$original.Replace($Before,$After)
    if ($original -ceq $modified) { throw "Fixture did not change $File." }
    try {
        [IO.File]::WriteAllText($path,$modified)
        try { $null=Test-ClcConsumerWorkflows $config $SourceRoot $ToolsRoot } catch {
            if (-not $Failure -or $_.Exception.Message -notlike $Failure) { throw }
            return
        }
        if ($Failure) { throw "Accepted broken $File mapping for $Before." }
    } finally { [IO.File]::WriteAllText($path,$original) }
}

$init='initialize-deployment'
$caller=[IO.File]::ReadAllText((Join-Path $directory "$init.yml"))
Test-CallerChange $init '${{ inputs.target }}' 'Production' '*target*'
Test-CallerChange $init '${{ inputs.operation }}' 'Initialize' '*operation*'
Test-CallerChange $init $caller.Substring($caller.IndexOf('    with:')) '' '*commissioning*'
Test-CallerChange $init 'required: true' 'required: false' '*choice*'
Test-CallerChange $init '      target: ${{ inputs.target }}' '' '*target*'
Test-CallerChange $init '      operation: ${{ inputs.operation }}' '' '*operation*'
Test-CallerChange $init '[Preview, Initialize, Validate]' '[Preview, Initialize]' '*operation*'
Test-CallerChange $init 'default: Preview' 'default: Initialize' '*Preview*'
Test-CallerChange $init '${{ inputs.adopt-existing }}' 'false' '*adopt-existing*'
Test-CallerChange $init '${{ inputs.site-name }}' '${{ inputs.pool-name }}' '*site-name*'
Test-CallerChange $init '      pool-name: ${{ inputs.pool-name }}' '' '*pool-name*'
Test-CallerChange $init '${{ inputs.https-bindings }}' "'[]'" '*https-bindings*'
Test-CallerChange $init '[DEV, Production]' '[Production, DEV]' $null
Test-CallerChange $init $caller.Substring($caller.IndexOf('      adopt-existing: ${{')) '' '*adopt-existing*'
Test-CallerChange 'verify-deployment' '  workflow_dispatch:' '' '*workflow_dispatch*'
$verification=[IO.File]::ReadAllText((Join-Path $directory 'verify-deployment.yml'))
Test-CallerChange 'verify-deployment' $verification.Substring($verification.IndexOf('    with:')) '' '*full*'
Test-CallerChange 'verify-deployment' '${{ github.event_name == ''workflow_dispatch'' }}' 'false' '*full*'
Test-CallerChange 'verify-deployment' '    branches: [master]' '' $null
Test-CallerChange 'verify-deployment' '[master]' "[master, '!master']" '*pull_request*master*'
Test-CallerChange 'verify-deployment' 'branches: [master]' 'types: [closed]' '*pull_request*master*'
Test-CallerChange 'verify-deployment' 'branches: [master]' "branches: [master]`n    paths: ['docs/**']" '*pull_request*master*'
Test-CallerChange 'verify-deployment' '  integration:' @'
  prerequisite:
    if: github.event_name == 'pull_request'
    runs-on: windows-2022
    steps:
      - run: echo check
  integration:
    needs: prerequisite
'@ "*'needs'*workflow_dispatch*"
Test-CallerChange 'verify-deployment' '  integration:' "  integration:`n    strategy:`n      matrix:`n        variant: [one]" "*'strategy'*workflow_dispatch*"
Test-CallerChange 'release' "['v*']" "['other-*']" '*tag*'
Test-CallerChange 'release' "['v*']" "['v*', '!v*']" '*tag*'

# Execute the shared admission step as written, substituting only the GitHub API.
$reader=[YamlDotNet.Serialization.DeserializerBuilder]::new().WithDuplicateKeyChecking().Build()
$workflow=$reader.Deserialize([IO.File]::ReadAllText("$PSScriptRoot/../.github/workflows/application-initialize.yml"))
$admit=$workflow['jobs']['admit']
$route=$admit['steps'] | Where-Object { $_['id'] -ceq 'route' }
if ($admit['outputs']['target-id'] -cne '${{ steps.route.outputs.target-id }}') { throw 'Missing admission output.' }
$hostStep=$workflow['jobs']['host']['steps'][-1]
foreach ($row in @(
    @('target','TARGET','CLC_TARGET'),@('operation','OPERATION','CLC_OPERATION'),@('adopt-existing','ADOPT','CLC_ADOPT'),
    @('site-name','SITE_NAME','CLC_SITE_NAME'),@('pool-name','POOL_NAME','CLC_POOL_NAME'),@('https-bindings','CLC_HTTPS_OVERRIDE','CLC_HTTPS_OVERRIDE')
)) {
    $mapping='${{ inputs.'+$row[0]+' }}'
    if ($route['env'][$row[1]] -cne $mapping -or $hostStep['env'][$row[2]] -cne $mapping) { throw "Incorrect shared mapping for $($row[0])." }
}
$sha='c'*40
$pin=$config.orchestration.sharedRevision
$output=Join-Path $Work 'admission.txt'
$context=@{
    GITHUB_OUTPUT=$output; RUNNER_TEMP=$Work; GITHUB_REPOSITORY=$config.repository; GITHUB_SHA=$sha; GITHUB_WORKFLOW_SHA=$sha
    GITHUB_EVENT_NAME='workflow_dispatch'; GITHUB_REF='refs/heads/master'; REF_PROTECTED='true'
    GITHUB_WORKFLOW_REF="$($config.repository)/.github/workflows/initialize-deployment.yml@refs/heads/master"
    SHARED_SHA=$pin; SHARED_REF="clcdpc/clc-deployment/.github/workflows/application-initialize.yml@$pin"
    TARGET='DEV'; OPERATION='Preview'; ADOPT='false'; SITE_NAME=''; POOL_NAME=''; CLC_HTTPS_OVERRIDE=''
    BROAD_RUNTIME_ACCOUNT='false'; BROAD_HTTPS_BINDINGS='false'
}
function Read-ExampleConfiguration($Repository,$Method,$Path) {
    if ($Method -cne 'GET' -or $Repository -cne 'example-org/example' -or $Path -cne "/repos/$Repository/contents/.clc/release.json?ref=$sha") {
        throw 'Unexpected GitHub request.'
    }
    $bytes=[IO.File]::ReadAllBytes($configPath)
    return @{type='file';encoding='base64';sha='f'*40;size=$bytes.Length;content=[Convert]::ToBase64String($bytes)}
}
Set-Alias -Name Invoke-ClcReleaseApi -Value Read-ExampleConfiguration -Scope Local
$original=@{}
Push-Location (Split-Path $PSScriptRoot)
try {
    foreach ($name in $context.Keys) { $original[$name]=[Environment]::GetEnvironmentVariable($name) }
    foreach ($case in @(
        @{Expected='example-dev'}
        @{TARGET='Production';OPERATION='Initialize';ADOPT='true';Expected='example-production'}
        @{REF_PROTECTED='false';Failure='*protected master*'}
        @{ADOPT='true';OPERATION='Validate';Failure='*Validate uses*'}
    )) {
        foreach ($name in $context.Keys) { [Environment]::SetEnvironmentVariable($name,($case[$name] ?? $context[$name])) }
        [IO.File]::WriteAllText($output,'')
        try { & ([scriptblock]::Create($route['run'])) } catch {
            if (-not $case['Failure'] -or $_.Exception.Message -notlike $case.Failure -or [IO.File]::ReadAllText($output)) { throw }
            continue
        }
        if ($case['Failure'] -or [IO.File]::ReadAllText($output).TrimEnd() -cne "target-id=$($case.Expected)") { throw 'Unexpected admission result.' }
    }
} finally {
    Pop-Location
    foreach ($name in $original.Keys) { [Environment]::SetEnvironmentVariable($name,$original[$name]) }
}
Write-Host 'Consumer caller mutations and admission outputs passed.'
