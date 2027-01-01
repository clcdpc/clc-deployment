[CmdletBinding(DefaultParameterSetName='Build')]
param(
    [Parameter(Mandatory)][string] $ConfigurationPath,
    [Parameter(Mandatory)][string] $SourceRoot,
    [Parameter(Mandatory)][string] $Reference,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SourceCommit,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SharedSourceCommit,
    [Parameter(Mandatory)][ValidateRange(1,[long]::MaxValue)][long] $RunId,
    [Parameter(Mandatory)][ValidateRange(1,1000)][long] $RunAttempt,
    [Parameter(Mandatory,ParameterSetName='Prequalified')][string] $QualifiedPublishRoot,
    [Parameter(Mandatory,ParameterSetName='Prequalified')][string] $SdkVersion,
    [Parameter(ParameterSetName='Prequalified')][string] $ApplicationEntryPoint,
    [Parameter(ParameterSetName='Prequalified')][string] $DependencyLockSha256,
    [Parameter(Mandatory)][string] $OutputDirectory
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Workflow.Common.ps1')
$c=Read-ClcConsumerConfiguration $ConfigurationPath
if (-not $c.Contains('orchestration') -or $SharedSourceCommit -cne $c.orchestration.sharedRevision) { throw 'Shared builder revision must match consumer orchestration.sharedRevision.' }
if ($PSCmdlet.ParameterSetName -ceq 'Build' -and -not $c.Contains('project')) { throw 'The conventional build requires one application project.' }
if ([IO.Directory]::Exists($OutputDirectory) -or [IO.File]::Exists($OutputDirectory)) { throw 'Build output must be new.' }
$null=[IO.Directory]::CreateDirectory($OutputDirectory)
$api={param($method,$path,$body) Invoke-ClcReleaseApi -Repository $c.repository -Method $method -Path $path -Body $body}
$source=Get-ClcVerifiedSource $c $Reference $SourceCommit $RunId $api
$dotnetPath=$null
if ($PSCmdlet.ParameterSetName -ceq 'Prequalified') {
    $qualified=Get-ClcQualifiedPublishInputs $c $SourceRoot $QualifiedPublishRoot $SdkVersion $ApplicationEntryPoint
    if ($PSBoundParameters.ContainsKey('DependencyLockSha256')) {
        Assert-ClcHash $DependencyLockSha256
        $qualified.lockHash=$DependencyLockSha256
    }
} else {
    $env:DOTNET_GENERATE_ASPNET_CERTIFICATE='false'
    $env:DOTNET_CLI_TELEMETRY_OPTOUT='1'
    $env:DOTNET_NOLOGO='1'
    . "$PSScriptRoot/ConventionalBuild.ps1"
    $sdk=& "$PSScriptRoot/../Initialize-PinnedSdk.ps1" -DestinationRoot (Join-Path $OutputDirectory 'sdk')
    $dotnetPath=$sdk.dotnetPath
    $qualified=Invoke-ClcConventionalBuild $c $source $SourceRoot $OutputDirectory $sdk.dotnetPath
}
. "$PSScriptRoot/Package.Common.ps1"
$result=New-ClcQualifiedArchive $c $source $qualified $OutputDirectory $RunId $RunAttempt $dotnetPath
$bundle=Join-Path $OutputDirectory 'qualified'
if ($env:GITHUB_OUTPUT) {
    [IO.File]::AppendAllText($env:GITHUB_OUTPUT,"producer_run_id=$RunId`nproducer_run_attempt=$RunAttempt`n")
    [IO.File]::AppendAllText($env:GITHUB_OUTPUT,'artifact_name=clc-package-'+$SourceCommit+'-'+$RunId+'-'+$RunAttempt+"`n"+'artifact_path='+$bundle+"`n",[Text.UTF8Encoding]::new($false))
}
return $result
