[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $ConfigurationPath,
    [Parameter(Mandatory)][string] $TargetId,
    [Parameter(Mandatory)][ValidateSet('DEV','Production')][string] $Target,
    [Parameter(Mandatory)][ValidateSet('Preview','Initialize','ConfigureHttps','Validate')][string] $Operation,
    [switch] $AdoptExisting,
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

$summary=@("## $Operation ($Target)",'')
$canSanitize=$false
try {
    # Prevent host operations from inheriting a stale runner variable.
    $env:CLC_RUNTIME_PASSWORD=$null
    . "$PSScriptRoot/Release.Common.ps1"
    $canSanitize=$true
    Assert-ClcCommissioningOptions $Target $Operation $AdoptExisting $SiteName $ApplicationPoolName $HttpsBindingsOverride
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
    $account=$env:CLC_RUNTIME_ACCOUNT
    if ([string]::IsNullOrWhiteSpace($account)) { Stop-ClcError Clc.RuntimeIdentity 'Set CLC_RUNTIME_ACCOUNT in the selected target environment.' }
    Import-Module "$PSScriptRoot/../../src/Clc.Deployment/Clc.Deployment.psd1"
    $parameters=@{ApplicationId=$configuration.applicationId;TargetId=$TargetId;ExpectedRuntimeAccount=$account;
        RuntimeEnvironment=$(if ($Target -ceq 'DEV') { $configuration.devRuntimeEnvironment } else { 'Production' })}
    Assert-ClcWorkflowHostname $HttpsBindingsOverride
    if ($env:CLC_HOSTNAME) { $parameters.Hostname=$env:CLC_HOSTNAME }
    if ($Operation -ceq 'Validate') {
        $result=Test-ClcDeploymentHost @parameters
        $success=$result.ready
    } else {
        if ($SiteName) { $parameters.SiteName=$SiteName }
        if ($ApplicationPoolName) { $parameters.ApplicationPoolName=$ApplicationPoolName }
        if ($AdoptExisting) {
            $parameters.AdoptExisting=$true
        } elseif ($Operation -cne 'ConfigureHttps') {
            if ($configuration.Contains('commissioning')) {
                foreach ($name in $configuration.commissioning.Keys) { $parameters[$name]=$configuration.commissioning[$name] }
            }
            $bindingJson=if ($HttpsBindingsOverride) { $HttpsBindingsOverride } else { $env:CLC_HTTPS_BINDINGS }
            if ($bindingJson -and -not $env:CLC_HOSTNAME) { $parameters.HttpsBindings=ConvertFrom-ClcWorkflowBindings $bindingJson }
        }
        $result=Initialize-ClcDeploymentHost @parameters -Operation $Operation
        $success=$result.status -cin @('Preview','InitializedNeedsConfiguration','AlreadyInitialized','Adopted','HttpsConfigured')
    }
    $summary+=@("**Status** $(ConvertTo-ClcSummaryText $result.status)",
        "**Application** $(ConvertTo-ClcSummaryText $result.applicationId) · **Target** $(ConvertTo-ClcSummaryText $result.targetId)")
    if ($result.PSObject.Properties['https'] -and $result.https) {
        if ($result.https.Contains('httpAction')) {
            $summary+=@('',(ConvertTo-ClcSummaryText "HTTP $($result.https.httpAction) *:80:$($result.https.hostname) · Certificate action $($result.https.certificateAction)"))
        }
        $summary+=@('',(ConvertTo-ClcSummaryText (Format-ClcHttpsSummary $result.https)))
    } elseif (-not $env:CLC_HOSTNAME) {
        $summary+=if ($parameters.Contains('HttpsBindings') -and $parameters.HttpsBindings.Count) { 'HTTPS mode Explicit' }
            elseif ($result.status -cin 'Preview','InitializedNeedsConfiguration' -and -not $AdoptExisting -and $Operation -cne 'Validate') { 'HTTPS mode Deferred' }
            else { 'HTTPS mode Existing IIS bindings' }
    }
    if ($AdoptExisting -and $result.status -cin @('Preview','Adopted')) {
        $summary+=@('',"Preserve site $(ConvertTo-ClcSummaryText $result.site) and pool $(ConvertTo-ClcSummaryText $result.applicationPool), bindings, permissions and operational settings.")
        if ($result.status -ceq 'Preview') {
            $summary+='### Planned deployment records'
            $records=$result.planned
        } else {
            $summary+='### Created deployment records'
            $records=$result.created
        }
        foreach ($record in $records) { $summary+="- $(ConvertTo-ClcSummaryText $record)" }
    } elseif ($Operation -cne 'Validate' -and $result.status -cin @('Preview','InitializedNeedsConfiguration')) {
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
            'External configuration provisioning'=$provisioning
        }
        $heading=if ($preview) { 'Planned commissioning' } else { 'Observed commissioning' }
        $summary+=@('',"### $heading",'','| Setting | Value |','| --- | --- |')
        foreach ($setting in $settings.GetEnumerator()) {
            $summary+="| $($setting.Key) | $(ConvertTo-ClcSummaryText $setting.Value) |"
        }
        $resources=if ($preview) { $result.planned } else { $result.created }
        $resourceHeading=if ($preview) { 'Planned resources' } else { 'Created resources' }
        $summary+=@('',"### $resourceHeading",'')
        foreach ($resource in $resources) { $summary+="- $(ConvertTo-ClcSummaryText $resource)" }
        if ($result.runtimeGrants.Count) {
            $summary+=@('','### Runtime permissions','','| Directory | Access |','| --- | --- |',
                "| Shared parent and namespace root | $(ConvertTo-ClcSummaryText $result.runtimeRootAccess) |")
            foreach ($grant in $result.runtimeGrants.GetEnumerator()) {
                $summary+="| $(ConvertTo-ClcSummaryText $grant.Key) | $(ConvertTo-ClcSummaryText $grant.Value) (inherited by contents) |"
            }
        }
        if ($iis.bindings.Count -and -not $env:CLC_HOSTNAME) {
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
    $findings=if ($canSanitize) { Get-ClcSafeFinding $_ }
        else { @{code='Clc.OperationFailed';message='Could not load the pinned toolkit. Check the selected checkout and PowerShell locally.'} }
}

if ($findings) {
    $summary+=@('','### Findings','')
    foreach ($finding in $findings) {
        $summary+="- **$(ConvertTo-ClcSummaryText $finding.code)** $(ConvertTo-ClcSummaryText $finding.message)"
    }
}
$summary | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append
Write-Output $summary
if (-not $success) { throw 'Host operation did not complete. Review the workflow findings and inspect the dedicated host locally.' }
