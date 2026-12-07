[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $ConfigurationPath,
    [Parameter(Mandatory)][string] $TargetId,
    [Parameter(Mandatory)][ValidateSet('DEV','Production')][string] $Target,
    [Parameter(Mandatory)][ValidateSet('Preview','Initialize','Validate')][string] $Operation,
    [string] $SiteName,
    [string] $ApplicationPoolName,
    [string] $HttpsBindingsOverride
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'

$credential=$null
$password=$null
try {
    if ($env:CLC_RUNTIME_PASSWORD -and $Operation -cne 'Validate') {
        if (-not $env:CLC_RUNTIME_ACCOUNT) { throw 'Configure the target runtime account before supplying credentials.' }
        $password=[Security.SecureString]::new()
        for ($i=0; $i -lt $env:CLC_RUNTIME_PASSWORD.Length; $i++) { $password.AppendChar($env:CLC_RUNTIME_PASSWORD[$i]) }
        $password.MakeReadOnly()
        $credential=[pscredential]::new($env:CLC_RUNTIME_ACCOUNT,$password)
    }
} catch {
    if ($null -ne $password) { $password.Dispose() }
    throw 'Could not prepare the protected target credential. Verify the target environment settings.'
}
finally { [Environment]::SetEnvironmentVariable('CLC_RUNTIME_PASSWORD',$null,'Process') }

$summary=@("## $Operation ($Target)",'')
try {
    . "$PSScriptRoot/Release.Common.ps1"
    $configuration=Read-ClcConsumerConfiguration $ConfigurationPath
    if ($configuration.repository -cne $env:GITHUB_REPOSITORY -or $TargetId -cne ($configuration.applicationId+'-'+$Target.ToLowerInvariant())) {
        Stop-ClcError Clc.TargetMismatch 'The admitted environment differs from the protected consumer configuration.'
    }
    if ($configuration.Contains('orchestration')) {
        $sharedCommit=git -C (Join-Path $PSScriptRoot '../..') rev-parse HEAD
        if ($LASTEXITCODE -ne 0 -or $sharedCommit -cne $configuration.orchestration.sharedRevision) {
            Stop-ClcError Clc.InvalidContract 'Select the same immutable toolkit revision in the commissioning workflow and the consumer configuration.'
        }
    }
    Import-Module "$PSScriptRoot/../../src/Clc.Deployment/Clc.Deployment.psd1"
    $parameters=@{ApplicationId=$configuration.applicationId;TargetId=$TargetId;
        RuntimeEnvironment=$(if ($Target -ceq 'DEV') { $configuration.devRuntimeEnvironment } else { 'Production' })}
    if ($env:CLC_RUNTIME_ACCOUNT) { $parameters.ExpectedRuntimeAccount=$env:CLC_RUNTIME_ACCOUNT }
    if ($Operation -ceq 'Validate') {
        if (-not $parameters.ContainsKey('ExpectedRuntimeAccount')) { Stop-ClcError Clc.RuntimeIdentity 'Set CLC_RUNTIME_ACCOUNT in the selected GitHub environment.' }
        $result=Test-ClcDeploymentHost @parameters
        $success=$result.ready
    } else {
        if ($SiteName) { $parameters.SiteName=$SiteName }
        if ($ApplicationPoolName) { $parameters.ApplicationPoolName=$ApplicationPoolName }
        if ($null -ne $credential) { $parameters.RuntimeCredential=$credential }
        if ($configuration.Contains('commissioning')) {
            foreach ($name in $configuration.commissioning.Keys) { $parameters[$name]=$configuration.commissioning[$name] }
        }
        $bindingJson=if ($HttpsBindingsOverride) { $HttpsBindingsOverride } else { $env:CLC_HTTPS_BINDINGS }
        if ($bindingJson) {
            try {
                if ($bindingJson.Length -gt 8192) { throw 'Binding input exceeds its bound.' }
                $document=[Text.Json.JsonDocument]::Parse($bindingJson)
                try {
                    if ($document.RootElement.ValueKind -ne 'Array') { throw 'Binding input must be an array.' }
                    $parameters.HttpsBindings=ConvertFrom-ClcJsonElement $document.RootElement
                } finally { $document.Dispose() }
            } catch { Stop-ClcError Clc.HttpsBinding 'Supply a JSON array of HTTPS binding objects.' }
        }
        $result=Initialize-ClcDeploymentHost @parameters -Operation $Operation
        $success=$result.status -cin @('Preview','InitializedNeedsConfiguration','AlreadyInitialized')
    }
    $summary+="Status: $($result.status)"
    if ($result.status -cin @('Preview','InitializedNeedsConfiguration')) {
        $summary+=@('',"IIS scope: one dedicated site and pool under native ProgramData, automatic startup disabled.",
            "Runtime environment: $($result.iis.runtimeEnvironment). Runtime ACLs for $($result.runtimeGrants.Count) application directories.",
            "Pool identity: $($result.iis.initialIdentity). HTTPS bindings: $($result.iis.bindings.Count).",
            "Anonymous authentication: $($result.iis.anonymousAuthentication). Pool start mode: $($result.iis.poolStartMode). Preload: $($result.iis.preloadEnabled).")
        if ($null -ne $result.iis.ancmShutdownSeconds) {
            $summary+="ANCM shutdown: $($result.iis.ancmShutdownSeconds) seconds. Locked: $($result.iis.lockAncmShutdown)."
        }
        if ($null -ne $result.iis.poolShutdownSeconds) { $summary+="Pool shutdown: $($result.iis.poolShutdownSeconds) seconds." }
        if ($null -ne $result.iis.poolIdleSeconds) { $summary+="Pool idle timeout: $($result.iis.poolIdleSeconds) seconds." }
    }
    if ($Operation -ceq 'Validate' -and $result.PSObject.Properties['configuredBindings']) {
        $summary+="IIS site: $($result.siteState). Pool: $($result.poolState). Valid HTTPS bindings: $($result.validBindings) of $($result.configuredBindings)."
    }
    foreach ($finding in $result.findings) { $summary+="- $($finding.code)" }
    if ($result.PSObject.Properties['administratorActions']) {
        foreach ($action in $result.administratorActions) { $summary+="- $action" }
    }
} catch {
    $success=$false
    $code=$_.FullyQualifiedErrorId.Split(',')[0]
    if ($code -cnotmatch '\AClc\.[A-Za-z]+\z') { $code='Clc.OperationFailed' }
    $summary+="- $code"
} finally { if ($null -ne $credential) { $credential.Password.Dispose() } }

$summary | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append
Write-Output $summary
if (-not $success) { throw 'Host operation did not complete. Review the safe finding codes and inspect the dedicated host locally.' }
