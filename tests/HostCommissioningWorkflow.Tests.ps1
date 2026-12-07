BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    $workflow=Join-Path $script:RepositoryRoot 'tools/release/Invoke-ClcHostCommissioning.ps1'
    $workflowToolkit=Get-Module Clc.Deployment
    $passwordSentinel='protected-password-sentinel'
    $configSentinel='private-configuration-sentinel'
    $nativeSentinel='private-native-error-sentinel'

    function Invoke-TestHostCommissioning([string] $Operation) {
        [IO.File]::WriteAllText($summaryPath,'')
        $messages=[Collections.Generic.List[string]]::new()
        $failure=$null
        try {
            & $workflow -ConfigurationPath $configurationPath -Target DEV -TargetId example-dev -Operation $Operation |
                ForEach-Object { $messages.Add($_) }
        } catch { $failure=$_.Exception.Message }
        $output=$messages -join "`n"
        $summary=[IO.File]::ReadAllText($summaryPath)
        $output.TrimEnd() | Should -BeExactly $summary.TrimEnd().Replace("`r`n","`n")
        foreach ($sentinel in @($passwordSentinel,$configSentinel,$nativeSentinel)) {
            if (($output+$summary+$failure).Contains($sentinel)) { throw 'A protected fixture value leaked into the workflow output.' }
        }
        @{summary=$summary;failure=$failure}
    }
}

Describe 'Commissioning workflow output' {
    BeforeEach {
        $configurationPath=Join-Path $TestDrive 'release.json'
        Write-TestJson $configurationPath @{
            contractVersion=3;applicationId='example';repository='example-org/example';integrationBranch='master'
            devRuntimeEnvironment='Staging';requiredToolkitContractVersion=3
            producer=@{workflowPath='.github/workflows/build.yml';job='build'}
        }
        $summaryPath=Join-Path $TestDrive 'step-summary.md'
        $variables=@{
            GITHUB_REPOSITORY='example-org/example';GITHUB_STEP_SUMMARY=$summaryPath;CLC_RUNTIME_ACCOUNT='example\reports'
            CLC_RUNTIME_PASSWORD=$passwordSentinel;CLC_HTTPS_BINDINGS=$null
        }
        $originalEnvironment=@{}
        foreach ($entry in $variables.GetEnumerator()) {
            $originalEnvironment[$entry.Key]=[Environment]::GetEnvironmentVariable($entry.Key,'Process')
            [Environment]::SetEnvironmentVariable($entry.Key,$entry.Value,'Process')
        }
        $fixture=@{status='';thumbprint='A'*40;action='Verify database access before deploying.';location='Reports Site'}
        Mock Import-Module -ParameterFilter { $Name -like '*Clc.Deployment.psd1' } {}
        Mock Initialize-ClcDeploymentHost {
            if ($env:CLC_RUNTIME_PASSWORD -or $null -eq $RuntimeCredential -or $RuntimeEnvironment -cne 'Staging') {
                throw 'Expected routed inputs and a cleared process secret.'
            }
            $result=[ordered]@{
                applicationId=$ApplicationId;targetId=$TargetId;site=$fixture.location;applicationPool='Reports.Pool'
                findings=@();administratorActions=@($fixture.action);rawPassword=$passwordSentinel;rawConfiguration=$configSentinel
            }
            switch ($fixture.status) {
                'AlreadyInitialized' {
                    $result.status='AlreadyInitialized'
                    return [pscustomobject]$result
                }
                'Blocked' {
                    $result.status='Blocked'
                    $result.findings=@(@{code='Clc.ExistingResources';message=$fixture.action})
                    $result.administratorActions=@()
                    return [pscustomobject]$result
                }
                'ToolkitFailure' {
                    & $workflowToolkit { Stop-ClcError Clc.DeploymentTrustBoundary "Restrict write access on 'Deployment' to administrators." }
                }
                'NativeFailure' { throw [ComponentModel.Win32Exception]::new(5,($nativeSentinel+$passwordSentinel+$configSentinel)) }
            }
            $preview=$Operation -ceq 'Preview'
            $resources=@('C:\ProgramData\clc-example','C:\ProgramData\clc-example\Application','C:\ProgramData\clc-example\Config')
            $result.status=if ($preview) { 'Preview' } else { 'InitializedNeedsConfiguration' }
            $result.planned=if ($preview) { $resources } else { @() }
            $result.created=if ($preview) { @() } else { $resources }
            $result.runtimeAccount=$ExpectedRuntimeAccount
            $result.runtimeRootAccess='Traverse'
            $result.runtimeGrants=[ordered]@{Application='ReadAndExecute';Config='ReadAndExecute';Keys='Modify';Logs='Modify'}
            $result.credentialsSupplied=$true
            $result.provisionApplicationConfiguration=$true
            $result.configurationProvisioned=-not $preview
            $result.iis=@{siteState='Stopped';poolState='Stopped';siteAutoStart=$false;poolAutoStart=$false
                initialIdentity='SpecificUser';runtimeEnvironment=$RuntimeEnvironment;anonymousAuthentication=$true;hostingModel='inprocess'
                maxWorkers=1;poolStartMode='AlwaysRunning';poolShutdownSeconds=90;poolIdleSeconds=0
                preloadEnabled=$true;applicationInitializationEnabled=$true;ancmShutdownSeconds=60;lockAncmShutdown=$true
                bindings=@(
                    @{hostname='reports.example.org';address='*';port=443;sni=$true;certificateStore='My';certificateThumbprint=$fixture.thumbprint}
                    @{hostname='alias.example.org';address='::1';port=8443;sni=$false;certificateStore='WebHosting';certificateThumbprint='B'*40}
                )
            }
            [pscustomobject]$result
        }
        Mock Test-ClcDeploymentHost {
            if ($env:CLC_RUNTIME_PASSWORD -or $ExpectedRuntimeAccount -cne 'example\reports' -or $RuntimeEnvironment -cne 'Staging') {
                throw 'Expected routed validation inputs and a cleared process secret.'
            }
            $ready=$fixture.status -cne 'Invalid'
            [pscustomobject]@{
                applicationId=$ApplicationId;targetId=$TargetId;ready=$ready
                status=$(if ($ready) { 'ReadyForFirstDeployment' } else { 'InitializedNeedsConfiguration' })
                site='Reports Site';applicationPool='Reports.Pool';siteState='Stopped';poolState='Stopped'
                configuredBindings=2;validBindings=2
                findings=@(if (-not $ready) {
                    @{code='Clc.InsufficientRuntimeAccess';message="Grant the IIS worker inherited Modify access on 'Logs'."}
                })
            }
        }
    }

    AfterEach {
        foreach ($entry in $originalEnvironment.GetEnumerator()) {
            [Environment]::SetEnvironmentVariable($entry.Key,$entry.Value,'Process')
        }
    }

    It 'reports distinct certificate choices, the plan and remaining work in Preview' {
        $result=Invoke-TestHostCommissioning Preview
        $result.failure | Should -BeNullOrEmpty
        foreach ($expected in @(
            'Planned commissioning','Application** example','Target** example-dev','Reports Site','Reports.Pool','Planned resources',
            'clc-example&#92;Config','example&#92;reports','Namespace root | Traverse','Config | ReadAndExecute','Runtime environment | Staging',
            'Anonymous authentication | Enabled using the pool identity','Runtime credential supplied | True','External configuration provisioning | Planned',
            'Initialize verifies the supplied credential','ANCM shutdown (seconds) | 60','ANCM shutdown locked | True',
            'Pool shutdown (seconds) | 90','Pool idle timeout (seconds) | 0','Pool start mode | AlwaysRunning',
            'Preload | True','Application Initialization after restart | True',
            ('reports.example.org | &#42; | 443 | True | My | '+('A'*40)),
            ('alias.example.org | :&#58;1 | 8443 | False | WebHosting | '+('B'*40)),
            $fixture.action
        )) {
            $result.summary | Should -Match ([regex]::Escape($expected))
        }

        $fixture.thumbprint='C'*40
        $env:CLC_RUNTIME_PASSWORD=$passwordSentinel
        $changed=Invoke-TestHostCommissioning Preview
        $changed.failure | Should -BeNullOrEmpty
        $changed.summary | Should -Match ([regex]::Escape('reports.example.org | &#42; | 443 | True | My | '+('C'*40)))
        $changed.summary | Should -Not -BeExactly $result.summary
    }

    It 'reports observed initialization and completed provisioning' {
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'InitializedNeedsConfiguration'
        $result.summary | Should -Match 'Observed commissioning'
        $result.summary | Should -Match 'Created resources'
        $result.summary | Should -Match 'Site and pool state \| Stopped / Stopped'
        $result.summary | Should -Match 'External configuration provisioning \| Completed'
        $result.summary | Should -Match $fixture.action
    }

    It 'reports preservation of matching existing settings' {
        $fixture.status='AlreadyInitialized'
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'AlreadyInitialized'
        $result.summary | Should -Match 'Existing operational settings were preserved for site Reports Site and pool Reports\.Pool'
        $result.summary | Should -Match $fixture.action
    }

    It 'reports successful Validate with password supplied set to <Supplied>' -ForEach @(
        @{Supplied=$true},@{Supplied=$false}
    ) {
        if (-not $Supplied) { $env:CLC_RUNTIME_PASSWORD=$null }
        $result=Invoke-TestHostCommissioning Validate
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'ReadyForFirstDeployment'
        $result.summary | Should -Match 'Valid HTTPS bindings 2 of 2'
        $env:CLC_RUNTIME_PASSWORD | Should -BeNullOrEmpty
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
    }

    It 'prints actionable findings for a failed Validate on an initialized host' {
        $fixture.status='Invalid'
        $result=Invoke-TestHostCommissioning Validate
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.InsufficientRuntimeAccess.*Grant the IIS worker inherited Modify access'
    }

    It 'reports blocked Preview and neutralizes runner commands and Markdown in a finding' {
        $fixture.status='Blocked'
        $fixture.action="Inspect <location> | Review retained settings.`n::warning::unsafe`n##[error]**misleading**"
        $result=Invoke-TestHostCommissioning Preview
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.ExistingResources.*Inspect &#60;location&#62; &#124; Review retained settings'
        $result.summary | Should -Not -Match '::warning::|##\[error\]|\*\*misleading\*\*|<location>'
    }

    It 'preserves a sanitized toolkit exception from Initialize' {
        $fixture.status='ToolkitFailure'
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.DeploymentTrustBoundary.*Restrict write access'
    }

    It 'reports a mistyped commissioning object before running the host operation' {
        $configuration=Get-Content -Raw -LiteralPath $configurationPath | ConvertFrom-Json -AsHashtable
        $configuration.commissioning=$configSentinel
        Write-TestJson $configurationPath $configuration
        $result=Invoke-TestHostCommissioning Preview
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.InvalidContract.*commissioning setting in \.clc/release\.json must be a JSON object'
        $env:CLC_RUNTIME_PASSWORD | Should -BeNullOrEmpty
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
    }

    It 'reports a password without an account during <Operation> and stops before the host operation' -ForEach @(
        @{Operation='Preview'},@{Operation='Initialize'}
    ) {
        $env:CLC_RUNTIME_ACCOUNT=$null
        $result=Invoke-TestHostCommissioning $Operation
        $env:CLC_RUNTIME_PASSWORD | Should -BeNullOrEmpty
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
        $result.summary | Should -Match 'Clc\.RuntimeCredential'
        $result.summary | Should -Match 'Set CLC&#95;RUNTIME&#95;ACCOUNT in the selected commissioning environment before supplying CLC&#95;RUNTIME&#95;PASSWORD\.'
        $result.failure | Should -Match 'Host operation did not complete'
    }

    It 'replaces unexpected native exception details with the safe finding' {
        $fixture.status='NativeFailure'
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.OperationFailed.*A Windows, IIS or filesystem operation failed'
    }
}
