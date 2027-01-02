BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    $workflow=Join-Path $script:RepositoryRoot 'tools/release/Invoke-ClcHostCommissioning.ps1'
    $workflowToolkit=Get-Module Clc.Deployment
    $passwordSentinel='protected-password-sentinel'
    $configSentinel='private-configuration-sentinel'
    $nativeSentinel='private-native-error-sentinel'

    function Invoke-TestHostCommissioning([string] $Operation, [string] $Target = 'DEV', [hashtable] $Overrides = @{}) {
        [IO.File]::WriteAllText($summaryPath,'')
        $messages=[Collections.Generic.List[string]]::new()
        $failure=$null
        try {
            & $workflow -ConfigurationPath $configurationPath -Target $Target -TargetId ('example-'+$Target.ToLowerInvariant()) -Operation $Operation @Overrides |
                ForEach-Object { $messages.Add($_) }
        } catch { $failure=$_.Exception.Message }
        Test-Path Env:CLC_RUNTIME_PASSWORD | Should -BeFalse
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
            contractVersion=4;applicationId='example';repository='example-org/example';integrationBranch='master'
            devRuntimeEnvironment='Staging';requiredToolkitContractVersion=4
            producer=@{workflowPath='.github/workflows/build.yml';job='build'}
        }
        $summaryPath=Join-Path $TestDrive 'step-summary.md'
        $variables=@{
            GITHUB_REPOSITORY='example-org/example';GITHUB_STEP_SUMMARY=$summaryPath;CLC_RUNTIME_ACCOUNT='example\reports'
            CLC_RUNTIME_PASSWORD=$passwordSentinel;CLC_HTTPS_BINDINGS=$null;CLC_HOSTNAME=$null
        }
        $originalEnvironment=@{}
        foreach ($entry in $variables.GetEnumerator()) {
            $originalEnvironment[$entry.Key]=[Environment]::GetEnvironmentVariable($entry.Key,'Process')
            [Environment]::SetEnvironmentVariable($entry.Key,$entry.Value,'Process')
        }
        $fixture=@{status='';thumbprint='A'*40;action='Verify database access before deploying.';location='Reports Site';runtimeEnvironment='Staging'}
        Mock Import-Module -ParameterFilter { $Name -like '*Clc.Deployment.psd1' } {}
        Mock Initialize-ClcDeploymentHost {
            if ((Test-Path Env:CLC_RUNTIME_PASSWORD) -or $null -ne $RuntimeCredential -or
                $ExpectedRuntimeAccount -cne 'example\reports' -or $RuntimeEnvironment -cne $fixture.runtimeEnvironment) {
                throw 'Expected routed account and environment with the legacy variable cleared.'
            }
            $result=[ordered]@{
                applicationId=$ApplicationId;targetId=$TargetId;site=$fixture.location;applicationPool='Reports.Pool'
                findings=@();administratorActions=@($fixture.action);rawPassword=$passwordSentinel;rawConfiguration=$configSentinel
            }
            if ($Operation -ceq 'ConfigureHttps') {
                $result.status='HttpsConfigured'
                $result.https=@{mode='Hostname';action='Created';hostname=$Hostname;expectedHostname=$Hostname;port=443;address='*'
                    httpAction='Preserve';certificateAction='Assigned';sni=$true;validation='Passed';certificateStore='My';certificateThumbprint=$fixture.thumbprint
                    expiresUtc='2030-01-01';readinessUrl="https://$Hostname/health/ready"}
                if ($fixture.status -eq 'Deferred') {
                    $result.https.certificateAction='Defer'
                    $result.https.validation='Deferred'
                    $result.https.certificateThumbprint=$null
                    $result.https.expiresUtc=$null
                }
                return [pscustomobject]$result
            }
            if ($AdoptExisting -and -not $fixture.status) {
                $result.status=if ($Operation -ceq 'Preview') { 'Preview' } else { 'Adopted' }
                $result.planned=@('host.json','state.json')
                $result.created=$result.planned
                return [pscustomobject]$result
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
                    & $workflowToolkit { Stop-ClcError Clc.InsufficientAccess "Grant the deployment account permission to create records in 'Deployment'." }
                }
                'NativeFailure' { throw [ComponentModel.Win32Exception]::new(5,($nativeSentinel+$passwordSentinel+$configSentinel)) }
            }
            $preview=$Operation -ceq 'Preview'
            $resources=@('C:\ProgramData\clc-apps\example','C:\ProgramData\clc-apps\example\Application','C:\ProgramData\clc-apps\example\Config')
            $result.status=if ($preview) { 'Preview' } else { 'InitializedNeedsConfiguration' }
            $result.planned=if ($preview) { $resources } else { @() }
            $result.created=if ($preview) { @() } else { $resources }
            $result.runtimeAccount=$ExpectedRuntimeAccount
            $result.runtimeRootAccess='Traverse, ReadAttributes'
            $result.runtimeGrants=[ordered]@{Application='ReadAndExecute';Config='ReadAndExecute';Keys='Modify';Logs='Modify'}
            $result.provisionApplicationConfiguration=$false
            $result.configurationProvisioned=$false
            $result.iis=@{siteState='Stopped';poolState='Stopped';siteAutoStart=$false;poolAutoStart=$false
                initialIdentity='ApplicationPoolIdentity';runtimeEnvironment=$RuntimeEnvironment;anonymousAuthentication=$true;hostingModel='inprocess'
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
            if ((Test-Path Env:CLC_RUNTIME_PASSWORD) -or $ExpectedRuntimeAccount -cne 'example\reports' -or $RuntimeEnvironment -cne $fixture.runtimeEnvironment) {
                throw 'Expected routed validation inputs with the legacy variable cleared.'
            }
            $ready=$fixture.status -cne 'Invalid'
            [pscustomobject]@{
                applicationId=$ApplicationId;targetId=$TargetId;ready=$ready
                status=$(if ($ready) { 'ReadyForFirstDeployment' } else { 'InitializedNeedsConfiguration' })
                site='Reports Site';applicationPool='Reports.Pool';siteState='Stopped';poolState='Stopped'
                configuredBindings=2;validBindings=2
                findings=@(if (-not $ready) {
                    @{code='Clc.InsufficientAccess';message="Grant the deployment account permission to open 'deployment.lock' for writing."}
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
            'clc-apps&#92;example&#92;Config','example&#92;reports','Shared parent and namespace root | Traverse, ReadAttributes','Config | ReadAndExecute','Runtime environment | Staging',
            'Anonymous authentication | Enabled using the pool identity','Pool identity | ApplicationPoolIdentity','External configuration provisioning | Deferred',
            'ANCM shutdown (seconds) | 60','ANCM shutdown locked | True',
            'Pool shutdown (seconds) | 90','Pool idle timeout (seconds) | 0','Pool start mode | AlwaysRunning',
            'Preload | True','Application Initialization after restart | True',
            ('reports.example.org | &#42; | 443 | True | My | '+('A'*40)),
            ('alias.example.org | :&#58;1 | 8443 | False | WebHosting | '+('B'*40)),
            $fixture.action
        )) {
            $result.summary | Should -Match ([regex]::Escape($expected))
        }
        $result.summary | Should -Not -Match 'Runtime credential supplied|verifies the supplied credential'

        $fixture.thumbprint='C'*40
        $env:CLC_RUNTIME_PASSWORD=$passwordSentinel
        $changed=Invoke-TestHostCommissioning Preview
        $changed.failure | Should -BeNullOrEmpty
        $changed.summary | Should -Match ([regex]::Escape('reports.example.org | &#42; | 443 | True | My | '+('C'*40)))
        $changed.summary | Should -Not -BeExactly $result.summary
    }

    It 'reports observed initialization and the remaining steps' {
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'InitializedNeedsConfiguration'
        $result.summary | Should -Match 'Observed commissioning'
        $result.summary | Should -Match 'Created resources'
        $result.summary | Should -Match 'Site and pool state \| Stopped / Stopped'
        $result.summary | Should -Match 'Pool identity \| ApplicationPoolIdentity'
        $result.summary | Should -Match 'External configuration provisioning \| Deferred'
        $result.summary | Should -Match $fixture.action
    }

    It 'reports HTTP preservation and unassigned SNI without claiming a validated certificate' {
        $fixture.status='Deferred'
        $fixture.action='Run win-acme manually.'
        $env:CLC_HOSTNAME='dev.example.org'
        $result=Invoke-TestHostCommissioning ConfigureHttps
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'HTTP Preserve &#42;:80:dev.example.org'
        $result.summary | Should -Match '443:dev.example.org.*SNI True.*Deferred.*Manual provisioning required'
        $result.summary | Should -Match 'win-acme'
        $result.summary | Should -Not -Match 'expires|validation Passed'
    }

    It 'forwards only the environment hostname through <Target> commissioning and validation' -ForEach @(
        @{Target='DEV';Runtime='Staging';Dns='dev.example.org'},@{Target='Production';Runtime='Production';Dns='app.example.org'}
    ) {
        $fixture.runtimeEnvironment=$Runtime
        $env:CLC_HOSTNAME=$Dns
        $env:CLC_HTTPS_BINDINGS='[]'
        $result=Invoke-TestHostCommissioning ConfigureHttps -Target $Target
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match "Hostname.*Created.*$Dns.*Passed.*$($fixture.thumbprint).*2030.*https://$Dns/health/ready"
        Should -Invoke Initialize-ClcDeploymentHost -Times 1 -Exactly -ParameterFilter {
            $Operation -ceq 'ConfigureHttps' -and $Hostname -ceq $Dns -and -not $HttpsBindings -and -not $AdoptExisting
        }
        (Invoke-TestHostCommissioning Validate -Target $Target).failure | Should -BeNullOrEmpty
        Should -Invoke Test-ClcDeploymentHost -Times 1 -Exactly -ParameterFilter { $Hostname -ceq $Dns }
    }

    It 'rejects simultaneous settings for <Op> before host access' -ForEach @(
        @{Op='Preview';Bindings='[{}]';Options=@{HttpsBindingsOverride='[]'}}
        @{Op='Initialize';Bindings='';Options=@{HttpsBindingsOverride='[{}]'}}
        @{Op='Validate';Bindings='[{}]';Options=@{}}
        @{Op='ConfigureHttps';Bindings='[{}]';Options=@{}}
    ) {
        $env:CLC_HOSTNAME='app.example.org'
        $env:CLC_HTTPS_BINDINGS=$Bindings
        $result=Invoke-TestHostCommissioning $Op -Overrides $Options
        $result.failure | Should -Not -BeNullOrEmpty
        $result.summary | Should -Match 'CLC.*HOSTNAME.*CLC.*HTTPS.*BINDINGS'
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
        Should -Invoke Test-ClcDeploymentHost -Times 0 -Exactly
    }

    It 'forwards the runtime account, bindings and an independent site name to <Target> Preview' -ForEach @(
        @{Target='DEV';Runtime='Staging'},@{Target='Production';Runtime='Production'}
    ) {
        $env:CLC_HTTPS_BINDINGS='[{"hostname":"environment.example.org"}]'
        $fixture.runtimeEnvironment=$Runtime
        $result=Invoke-TestHostCommissioning Preview -Target $Target -Overrides @{SiteName='Preview Site'}
        $result.failure | Should -BeNullOrEmpty
        Should -Invoke Initialize-ClcDeploymentHost -Times 1 -Exactly -ParameterFilter {
            $Operation -ceq 'Preview' -and $TargetId -ceq ('example-'+$Target.ToLowerInvariant()) -and $SiteName -ceq 'Preview Site' -and
                -not $ApplicationPoolName -and $HttpsBindings.Count -eq 1 -and $HttpsBindings[0].hostname -ceq 'environment.example.org'
        }
    }

    It 'uses a binding override <BindingOverride> and an independent pool name for Production' -ForEach @(
        @{BindingOverride='[{"hostname":"override.example.org"}]';ExpectedHostnames=@('override.example.org')},
        @{BindingOverride='[]';ExpectedHostnames=@()}
    ) {
        $env:CLC_HTTPS_BINDINGS='[{"hostname":"environment.example.org"}]'
        $fixture.runtimeEnvironment='Production'
        $result=Invoke-TestHostCommissioning Initialize -Target Production -Overrides @{ApplicationPoolName='ProdPool';HttpsBindingsOverride=$BindingOverride}
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'Runtime environment \| Production'
        Should -Invoke Initialize-ClcDeploymentHost -Times 1 -Exactly -ParameterFilter {
            $Operation -ceq 'Initialize' -and $TargetId -ceq 'example-production' -and $ApplicationPoolName -ceq 'ProdPool' -and
                -not $SiteName -and (($HttpsBindings | ForEach-Object { $_.hostname }) -join ',') -ceq ($ExpectedHostnames -join ',')
        }
    }

    It 'uses only the existing identity during adoption <Op>' -ForEach @(@{Op='Preview'},@{Op='Initialize'}) {
        $configuration=Get-Content -Raw -LiteralPath $configurationPath | ConvertFrom-Json -AsHashtable
        $configuration.commissioning=@{poolShutdownSeconds=90;ancmShutdownSeconds=60;lockAncmShutdown=$true}
        Write-TestJson $configurationPath $configuration
        $env:CLC_HTTPS_BINDINGS='do not parse this for adoption'
        $result=Invoke-TestHostCommissioning $Op -Overrides @{AdoptExisting=$true;SiteName='Reports Site';ApplicationPoolName='Reports.Pool'}
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'Reports Site.*Reports.Pool'
        $result.summary | Should -Match 'host.json'
        if ($Op -eq 'Initialize') { $result.summary | Should -Match 'Adopted' }
        Should -Invoke Initialize-ClcDeploymentHost -Times 1 -Exactly -ParameterFilter {
            $AdoptExisting -and $SiteName -ceq 'Reports Site' -and $ApplicationPoolName -ceq 'Reports.Pool' -and
            -not $HttpsBindings -and -not $LockAncmShutdown -and -not $AncmShutdownSeconds -and -not $PoolShutdownSeconds
        }
    }

    It 'refuses incompatible overrides before <Op>' -ForEach @(
        @{Op='Initialize';Options=@{AdoptExisting=$true;HttpsBindingsOverride='[]'}}
        @{Op='Validate';Options=@{AdoptExisting=$true}}
        @{Op='Validate';Options=@{SiteName='Other'}}
        @{Op='Validate';Options=@{ApplicationPoolName='Other'}}
        @{Op='Validate';Options=@{HttpsBindingsOverride='[]'}}
    ) {
        $result=Invoke-TestHostCommissioning $Op -Overrides $Options
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc.InvalidContract'
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
        Should -Invoke Test-ClcDeploymentHost -Times 0 -Exactly
    }

    It 'reports preservation of matching existing settings' {
        $fixture.status='AlreadyInitialized'
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'AlreadyInitialized'
        $result.summary | Should -Match 'Existing operational settings were preserved for site Reports Site and pool Reports\.Pool'
        $result.summary | Should -Match $fixture.action
    }

    It 'runs read-only Validate for <Target> with the expected account' -ForEach @(
        @{Target='DEV';Runtime='Staging'},@{Target='Production';Runtime='Production'}
    ) {
        $fixture.runtimeEnvironment=$Runtime
        $result=Invoke-TestHostCommissioning Validate -Target $Target
        $result.failure | Should -BeNullOrEmpty
        $result.summary | Should -Match 'ReadyForFirstDeployment'
        $result.summary | Should -Match 'Valid HTTPS bindings 2 of 2'
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
        Should -Invoke Test-ClcDeploymentHost -Times 1 -Exactly -ParameterFilter { $TargetId -ceq ('example-'+$Target.ToLowerInvariant()) }
    }

    It 'prints actionable findings for a failed Validate on an initialized host' {
        $fixture.status='Invalid'
        $result=Invoke-TestHostCommissioning Validate
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.InsufficientAccess.*Grant the deployment account permission'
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
        $result.summary | Should -Match 'Clc\.InsufficientAccess.*permission to create records'
    }

    It 'reports a mistyped commissioning object before running the host operation' {
        $configuration=Get-Content -Raw -LiteralPath $configurationPath | ConvertFrom-Json -AsHashtable
        $configuration.commissioning=$configSentinel
        Write-TestJson $configurationPath $configuration
        $result=Invoke-TestHostCommissioning Preview
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.InvalidContract.*commissioning setting in \.clc/release\.json must be a JSON object'
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
    }

    It 'rejects a <Kind> runtime account before <Operation> calls the host' -ForEach @(
        foreach ($operation in 'Preview','Initialize','Validate') {
            @{Operation=$operation;Kind='missing';Account=$null}
            @{Operation=$operation;Kind='empty';Account=''}
            @{Operation=$operation;Kind='whitespace-only';Account=" `t "}
        }
    ) {
        $env:CLC_RUNTIME_ACCOUNT=$Account
        (Test-Path Env:CLC_RUNTIME_ACCOUNT) | Should -Be ($null -ne $Account)
        $result=Invoke-TestHostCommissioning $Operation
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
        Should -Invoke Test-ClcDeploymentHost -Times 0 -Exactly
        $result.summary | Should -Match 'Clc\.RuntimeIdentity.*Set CLC&#95;RUNTIME&#95;ACCOUNT in the selected target environment\.'
        $result.failure | Should -Match 'Host operation did not complete'
    }

    It 'rejects a credential field in consumer commissioning configuration' {
        $configuration=Get-Content -Raw -LiteralPath $configurationPath | ConvertFrom-Json -AsHashtable
        $configuration.commissioning=@{RuntimeCredential=$passwordSentinel}
        Write-TestJson $configurationPath $configuration
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.InvalidContract'
        Should -Invoke Initialize-ClcDeploymentHost -Times 0 -Exactly
    }

    It 'replaces unexpected native exception details with the safe finding' {
        $fixture.status='NativeFailure'
        $result=Invoke-TestHostCommissioning Initialize
        $result.failure | Should -Match 'Host operation did not complete'
        $result.summary | Should -Match 'Clc\.OperationFailed.*A Windows, IIS or filesystem operation failed'
    }
}
