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

function ConvertTo-ClcSummaryText([string] $Value) {
    # Keep each value on one line and escape Markdown and runner command delimiters.
    $line=$Value -replace '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]',' '
    [regex]::Replace($line,'[&<>\[\]|`*_~\\@]|(?<=:):',{ param($match) '&#{0};' -f [int][char]$match.Value })
}

$credential=$null
$password=$null
$credentialError='Could not prepare the protected target credential. Verify the selected commissioning environment settings.'
$summary=@("## $Operation ($Target)",'')
$canSanitize=$false
try {
    try {
        if ($Operation -cne 'Validate' -and $env:CLC_RUNTIME_PASSWORD) {
            if (-not $env:CLC_RUNTIME_ACCOUNT) {
                $credentialError='Set CLC_RUNTIME_ACCOUNT in the selected commissioning environment before supplying CLC_RUNTIME_PASSWORD.'
                throw $credentialError
            }
            $password=[Security.SecureString]::new()
            for ($i=0; $i -lt $env:CLC_RUNTIME_PASSWORD.Length; $i++) { $password.AppendChar($env:CLC_RUNTIME_PASSWORD[$i]) }
            $password.MakeReadOnly()
            $credential=[pscredential]::new($env:CLC_RUNTIME_ACCOUNT,$password)
        }
    } finally { [Environment]::SetEnvironmentVariable('CLC_RUNTIME_PASSWORD',$null,'Process') }
    $credentialError=$null
    . "$PSScriptRoot/Release.Common.ps1"
    $canSanitize=$true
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
        if (-not $parameters.ContainsKey('ExpectedRuntimeAccount')) { Stop-ClcError Clc.RuntimeIdentity 'Set CLC_RUNTIME_ACCOUNT in the selected commissioning environment.' }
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
    $summary+=@("**Status** $(ConvertTo-ClcSummaryText $result.status)",
        "**Application** $(ConvertTo-ClcSummaryText $result.applicationId) · **Target** $(ConvertTo-ClcSummaryText $result.targetId)")
    if ($Operation -cne 'Validate' -and $result.status -cin @('Preview','InitializedNeedsConfiguration')) {
        $preview=$result.status -ceq 'Preview'
        $iis=$result.iis
        $provisioning=if ($result.configurationProvisioned) { 'Completed' } elseif ($result.provisionApplicationConfiguration) { 'Planned' } else { 'Deferred' }
        $settings=[ordered]@{
            'Site'=$result.site
            'Application pool'=$result.applicationPool
            'Site and pool state'="$($iis.siteState) / $($iis.poolState)"
            'Site and pool automatic startup'="$($iis.siteAutoStart) / $($iis.poolAutoStart)"
            'Intended runtime account'=($result.runtimeAccount ?? 'Deferred')
            'Pool identity'=$iis.initialIdentity
            'Runtime environment'=$iis.runtimeEnvironment
            'Anonymous authentication'=if ($iis.anonymousAuthentication) { 'Enabled using the pool identity' } else { 'Disabled' }
            'Hosting model'=$iis.hostingModel
            'Maximum workers'=$iis.maxWorkers
            'Pool start mode'=$iis.poolStartMode
            'Pool shutdown (seconds)'=($iis.poolShutdownSeconds ?? 'IIS default')
            'Pool idle timeout (seconds)'=($iis.poolIdleSeconds ?? 'IIS default')
            'Preload'=$iis.preloadEnabled
            'Application Initialization after restart'=($iis.applicationInitializationEnabled ?? 'IIS default')
            'ANCM shutdown (seconds)'=($iis.ancmShutdownSeconds ?? 'IIS default')
            'ANCM shutdown locked'=$iis.lockAncmShutdown
            'Runtime credential supplied'=$result.credentialsSupplied
            'External configuration provisioning'=$provisioning
        }
        $heading=if ($preview) { 'Planned commissioning' } else { 'Observed commissioning' }
        $summary+=@('',"### $heading",'','| Setting | Value |','| --- | --- |')
        foreach ($setting in $settings.GetEnumerator()) {
            $summary+="| $($setting.Key) | $(ConvertTo-ClcSummaryText $setting.Value) |"
        }
        if ($preview -and $result.credentialsSupplied) {
            $summary+=@('','Initialize verifies the supplied credential with Windows logon.')
        }
        $resources=if ($preview) { $result.planned } else { $result.created }
        $resourceHeading=if ($preview) { 'Planned resources' } else { 'Created resources' }
        $summary+=@('',"### $resourceHeading",'')
        foreach ($resource in $resources) { $summary+="- $(ConvertTo-ClcSummaryText $resource)" }
        if ($result.runtimeGrants.Count) {
            $summary+=@('','### Runtime permissions','','| Directory | Access |','| --- | --- |',
                "| Namespace root | $(ConvertTo-ClcSummaryText $result.runtimeRootAccess) |")
            foreach ($grant in $result.runtimeGrants.GetEnumerator()) {
                $summary+="| $(ConvertTo-ClcSummaryText $grant.Key) | $(ConvertTo-ClcSummaryText $grant.Value) (inherited by contents) |"
            }
        }
        if ($iis.bindings.Count) {
            $summary+=@('','### HTTPS bindings','','| Hostname | Address | Port | SNI | Certificate store | Thumbprint |','| --- | --- | --- | --- | --- | --- |')
            foreach ($binding in $iis.bindings) {
                $values=@($binding.hostname,$binding.address,$binding.port,$binding.sni,$binding.certificateStore,$binding.certificateThumbprint)
                $summary+='| '+(($values | ForEach-Object { ConvertTo-ClcSummaryText $_ }) -join ' | ')+' |'
            }
        }
    } elseif ($result.status -ceq 'AlreadyInitialized') {
        $summary+=@('',"Existing operational settings were preserved for site $(ConvertTo-ClcSummaryText $result.site) and pool $(ConvertTo-ClcSummaryText $result.applicationPool).")
    }
    if ($Operation -ceq 'Validate' -and $result.PSObject.Properties['configuredBindings']) {
        $summary+=@('',"Site $(ConvertTo-ClcSummaryText $result.site) is $(ConvertTo-ClcSummaryText $result.siteState). Pool $(ConvertTo-ClcSummaryText $result.applicationPool) is $(ConvertTo-ClcSummaryText $result.poolState).",
            "Valid HTTPS bindings $(ConvertTo-ClcSummaryText $result.validBindings) of $(ConvertTo-ClcSummaryText $result.configuredBindings).")
    }
    if ($result.PSObject.Properties['administratorActions'] -and $result.administratorActions.Count) {
        $summary+=@('','### Remaining administrator actions','')
        foreach ($action in $result.administratorActions) { $summary+="- $(ConvertTo-ClcSummaryText $action)" }
    }
    $findings=$result.findings
} catch {
    $success=$false
    $findings=if ($credentialError) { @{code='Clc.RuntimeCredential';message=$credentialError} }
        elseif ($canSanitize) { Get-ClcSafeFinding $_ }
        else { @{code='Clc.OperationFailed';message='Could not load the pinned toolkit. Check the selected checkout and PowerShell locally.'} }
} finally { if ($null -ne $password) { $password.Dispose() } }

if ($findings) {
    $summary+=@('','### Findings','')
    foreach ($finding in $findings) {
        $summary+="- **$(ConvertTo-ClcSummaryText $finding.code)** $(ConvertTo-ClcSummaryText $finding.message)"
    }
}
$summary | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append
Write-Output $summary
if (-not $success) { throw 'Host operation did not complete. Review the workflow findings and inspect the dedicated host locally.' }
