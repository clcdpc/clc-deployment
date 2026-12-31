param($SourceRoot,$ToolsRoot,$Work,$DotnetPath)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../tools/release/Workflow.Common.ps1"
. "$PSScriptRoot/../tools/release/ConsumerWorkflows.ps1"
$configPath=Join-Path $SourceRoot '.clc/release.json'
$config=Read-ClcConsumerConfiguration $configPath
$pin=$config.orchestration.sharedRevision
$directory=Join-Path $SourceRoot '.github/workflows'
if (-not (Test-ClcConsumerWorkflows $config $SourceRoot $ToolsRoot)) { throw 'Expected conventional caller.' }

function Test-CallerChange($File,$Before,$After,$Failure,[switch] $Full) {
    $path=Join-Path $directory "$File.yml"
    $original=[IO.File]::ReadAllText($path)
    $text=$original.Replace("`r`n","`n")
    $modified=$text.Replace($Before.Replace("`r`n","`n"),$After)
    if ($text -ceq $modified) { throw "Fixture did not change $File." }
    try {
        [IO.File]::WriteAllText($path,$modified)
        if (-not $Failure) {
            if (-not (Test-ClcConsumerWorkflows $config $SourceRoot $ToolsRoot)) { throw 'Lost conventional producer.' }
            return
        }
        $output=Join-Path $Work 'rejected-caller'
        try {
            & "$PSScriptRoot/../tools/release/Test-ClcApplicationIntegration.ps1" -SourceRoot $SourceRoot `
                -Repository $config.repository -ToolsRoot $ToolsRoot -DotnetPath $DotnetPath -OutputDirectory $output -Full:$Full
        } catch {
            if ([IO.Path]::Exists($output)) { throw "Qualification started for broken $File mapping for $Before." }
            if ($_.Exception.Message -notlike $Failure) { throw }
            return
        }
        throw "Accepted broken $File mapping for $Before."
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
Test-CallerChange $init '[Preview, Initialize, ConfigureHttps, Validate]' '[Preview, Initialize, Validate]' $null
Test-CallerChange $init '[Preview, Initialize, ConfigureHttps, Validate]' '[Preview, Initialize]' '*operation*'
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
Test-CallerChange 'verify-deployment' '[master]' '[other]' '*pull_request*master*'
Test-CallerChange 'verify-deployment' '  integration:' "  integration:`n    if: github.event_name == 'pull_request'" "*'if'*workflow_dispatch*" -Full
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
Test-CallerChange 'release' "build.yml@$pin" ('build.yml@'+('b'*40)) '*workflow pin*'
Test-CallerChange 'release' '  package:' "  package:`n    name: Renamed" '*producer*'
Test-CallerChange 'release' 'contents: write' 'contents: read' '*permission*'
Test-CallerChange 'release' 'needs: package' 'needs: [package]' $null
Test-CallerChange 'release' 'needs.package.outputs.artifact-id' 'needs.package.outputs.producer-run-id' '*artifact-id*'

# These are valid YAML and pass actionlint, but cannot run once per intended trigger.
foreach ($job in 'package','publication','commission') {
    $file=if ($job -eq 'commission') { $init } else { 'release' }
    $header="  ${job}:"
    $wrong=if ($job -eq 'commission') { "github.event_name == 'pull_request'" } else { "github.ref == 'refs/heads/master'" }
    Test-CallerChange $file $header "$header`n    if: $wrong" "*$job*condition*"
    Test-CallerChange $file $header "$header`n    strategy:`n      matrix:`n        variant: [one, two]" "*$job*matrix*"
    $warning=Test-CallerChange $file $header "$header`n    if: github.ref_protected" $null 3>&1
    if ("$warning" -notlike "*$job*skips unprotected refs*") { throw 'Expected a protected-ref guard warning.' }
}
Test-CallerChange 'release' '  package:' ('  package:'+"`n"+'    if: ${{ github.ref_type != ''tag'' }}') '*package*condition*'
Test-CallerChange 'release' '  publication:' "  publication:`n    if: failure()" '*publication*condition*'
Test-CallerChange $init '  commission:' ('  commission:'+"`n"+'    if: ${{ !github.ref_protected }}') '*commission*condition*'
Test-CallerChange $init '  commission:' "  commission:`n    if: github.ref == 'refs/heads/master'" $null
$gate=@'
  prerequisite:
    if: github.event_name == 'pull_request'
    runs-on: windows-2022
    steps:
      - run: echo check
'@
foreach ($job in 'package','commission') {
    $file=if ($job -eq 'commission') { $init } else { 'release' }
    $gated="$gate`n  ${job}:`n    needs: prerequisite"
    Test-CallerChange $file "  ${job}:" $gated '*prerequisite*condition*'
    Test-CallerChange $file "  ${job}:" $gated.Replace("github.event_name == 'pull_request'",'github.ref_protected') $null
}
Test-CallerChange 'release' "  publication:`n    needs: package" "$gate`n  publication:`n    needs: [package, prerequisite]" '*dependency*'
$chain="$gate`n  checks:`n    needs: prerequisite`n    runs-on: windows-2022`n    steps:`n      - run: echo checks"
Test-CallerChange 'release' '  package:' "$chain`n  package:`n    needs: [checks]" '*prerequisite*condition*'
$warning=Test-CallerChange 'release' '  package:' "  package:`n    if: vars.RELEASES == 'enabled'" $null 3>&1
if ("$warning" -notlike '*package*cannot evaluate*') { throw 'Expected a review warning for a runtime condition.' }

# Execute the shared admission step as written, substituting only the GitHub API.
$reader=[YamlDotNet.Serialization.DeserializerBuilder]::new().WithDuplicateKeyChecking().Build()
$workflow=$reader.Deserialize([IO.File]::ReadAllText("$PSScriptRoot/../.github/workflows/application-initialize.yml"))
$variable='CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID'
foreach ($path in '.github/workflows/application-build.yml','.github/workflows/application-release.yml',
    '.github/workflows/application-initialize.yml','docs/examples/shared-prequalified-build.yml') {
    $shared=$reader.Deserialize([IO.File]::ReadAllText("$PSScriptRoot/../$path"))
    $count=0
    foreach ($job in $shared['jobs'].Values) {
        foreach ($step in $job['steps']) {
            if ($step['run'] -match 'New-ClcApplicationPackage|Invoke-ClcApplicationWorkflow|Get-ClcCommissioningTarget') {
                if ($step['env'][$variable] -cne ('$'+'{{ vars.'+$variable+' }}')) { throw "Missing private opt-in mapping in $path." }
                $count++
            }
        }
    }
    $expected=if ($path.EndsWith('application-release.yml')) { 3 } else { 1 }
    if ($count -ne $expected) { throw "Unexpected admission steps in $path." }
}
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
$output=Join-Path $Work 'admission.txt'
$context=@{
    GITHUB_REPOSITORY_ID='123'; CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID=''
    GITHUB_OUTPUT=$output; RUNNER_TEMP=$Work; GITHUB_REPOSITORY=$config.repository; GITHUB_SHA=$sha; GITHUB_WORKFLOW_SHA=$sha
    GITHUB_EVENT_NAME='workflow_dispatch'; GITHUB_REF='refs/heads/master'; REF_PROTECTED='true'
    GITHUB_WORKFLOW_REF="$($config.repository)/.github/workflows/initialize-deployment.yml@refs/heads/master"
    SHARED_SHA=$pin; SHARED_REF="clcdpc/clc-deployment/.github/workflows/application-initialize.yml@$pin"
    TARGET='DEV'; OPERATION='Preview'; ADOPT='false'; SITE_NAME=''; POOL_NAME=''; CLC_HTTPS_OVERRIDE=''
    BROAD_HOSTNAME='false'; BROAD_RUNTIME_ACCOUNT='false'; BROAD_HTTPS_BINDINGS='false'
}
function Read-ExampleConfiguration($Repository,$Method,$Path) {
    if ($Method -ceq 'GET' -and $Path -ceq '/repos/example-org/example') {
        return @{id=123;full_name='example-org/example';private=$true;visibility='private'}
    }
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
        @{OPERATION='ConfigureHttps';Expected='example-dev'}
        @{BROAD_HOSTNAME='true';Failure='*CLC_HOSTNAME*'}
        @{TARGET='Production';OPERATION='Initialize';ADOPT='true';Expected='example-production'}
        @{REF_PROTECTED='false';Failure='*protected master*'}
        @{REF_PROTECTED='false';CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123';Expected='example-dev'}
        @{REF_PROTECTED='false';CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123';GITHUB_REF='refs/heads/topic';Failure='*protected master*'}
        @{REF_PROTECTED='false';CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123';BROAD_RUNTIME_ACCOUNT='true';Failure='*CLC_RUNTIME_ACCOUNT*'}
        @{ADOPT='true';OPERATION='Validate';Failure='*Validate uses*'}
    )) {
        foreach ($name in $context.Keys) { [Environment]::SetEnvironmentVariable($name,($case[$name] ?? $context[$name])) }
        [IO.File]::WriteAllText($output,'')
        try { & ([scriptblock]::Create($route['run'])) } catch {
            if (-not $case['Failure'] -or $_.Exception.Message -notlike $case.Failure -or [IO.File]::ReadAllText($output)) { throw }
            continue
        }
        if ($case['Failure'] -or ([IO.File]::ReadAllLines($output) -join ',') -cne "target-id=$($case.Expected),runner_group=$($case.Expected.Replace('example-', 'clc-deployment-'))") { throw 'Unexpected admission result.' }
    }
} finally {
    Pop-Location
    foreach ($name in $original.Keys) { [Environment]::SetEnvironmentVariable($name,$original[$name]) }
}
Write-Host 'Consumer caller mutations and admission outputs passed.'
