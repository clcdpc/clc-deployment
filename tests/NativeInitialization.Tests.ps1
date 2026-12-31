BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    function Get-NativeTestPort {
        $listener=[Net.Sockets.TcpListener]::new([ipaddress]::Loopback,0)
        $listener.Start()
        try { return $listener.LocalEndpoint.Port }
        finally { $listener.Stop() }
    }

    function New-NativeTestPackage($InputValues,[int] $Number,[string] $Commit,[string] $Hosting='Explicit') {
        $releaseId="v1-0-0-dev-$Number"
        $workspace=[IO.Directory]::CreateDirectory((Join-Path $TestDrive $releaseId)).FullName
        $publish=Join-Path $workspace 'publish'
        $project=Join-Path $script:FixtureRoot 'Conventional/App/Probe.csproj'
        $properties=@("-p:ClcApplicationId=$($InputValues.ApplicationId)","-p:ClcReleaseId=$releaseId","-p:ClcSourceCommit=$Commit")
        & $env:CLC_PINNED_DOTNET publish $project -c Release -r win-x64 --no-self-contained -o $publish -p:RestoreLockedMode=true @properties | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'Could not publish the disposable IIS test application.' }
        if ($Hosting -cne 'Explicit') {
            $configPath=Join-Path $publish 'web.config'
            $config=[xml][IO.File]::ReadAllText($configPath)
            $section=$config.SelectSingleNode('//aspNetCore')
            $section.RemoveAttribute('hostingModel')
            if ($Hosting -ceq 'Incomplete') {
                $section.RemoveAll()
                $section.SetAttribute('configSource','missing-aspnetcore.config')
            }
            $config.Save($configPath)
        }
        $metadata=Get-TestMetadata
        $metadata.releaseId=$releaseId
        $metadata.applicationId=$InputValues.ApplicationId
        $metadata.targetId=$InputValues.TargetId
        $metadata.source.commit=$Commit
        $metadata.validateConfiguration=$Number -eq 2
        $metadataPath=Join-Path $workspace 'metadata.json'
        Write-TestJson $metadataPath $metadata
        $package=New-ClcRelease -PublishRoot $publish -MetadataPath $metadataPath -OutputPath (Join-Path $workspace 'release.zip')
        return $InputValues+@{ArchivePath=$package.archivePath;ExpectedSha256=$package.archiveSha256;ReleaseTag="v1.0.0-dev.$Number";
            ExpectedSourceCommit=$Commit;ExpectedRepository=$metadata.source.repository}
    }

    function Test-ManualCommissioning($Id,$Layout,$Hostname,$Certificate) {
        $target=Get-Content -LiteralPath $Layout.hostRecord -Raw | ConvertFrom-Json -AsHashtable
        $context=@{target=$target;siteId=$target.siteId;iisStopSeconds=60}
        # Simulate the administrator and external provisioner, without DNS or ACME traffic.
        $path=Join-Path $Layout.application 'challenge.txt'
        [IO.File]::WriteAllText($path,$Id)
        Invoke-TestPrivate Invoke-ClcIisChange @($context,'StartPool')
        Invoke-TestPrivate Invoke-ClcIisChange @($context,'StartSite')
        $null=Invoke-TestPrivate Wait-ClcIisState @($context,'Started')
        $handler=[Net.Http.HttpClientHandler]::new()
        $handler.UseProxy=$false
        $handler.AllowAutoRedirect=$false
        $client=[Net.Http.HttpClient]::new($handler)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $deadline=[Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(120))
        try {
            # A started pool can still be provisioning its first worker and user profile.
            $client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
            $client.DefaultRequestHeaders.Host=$Hostname
            $client.DefaultRequestHeaders.CacheControl=[Net.Http.Headers.CacheControlHeaderValue]::Parse('no-cache')
            $attempt=0
            do {
                $attempt++
                $response=$client.GetAsync('http://127.0.0.1/challenge.txt',$deadline.Token).GetAwaiter().GetResult()
                try {
                    $body=$response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                    if ($attempt -le 3 -or $attempt % 10 -eq 0) {
                        Write-Host "Challenge request $attempt returned HTTP $([int]$response.StatusCode) with $($response.Content.Headers.ContentLength) bytes."
                    }
                    $response.StatusCode | Should -Be OK
                } finally { $response.Dispose() }
                if ($body.Length) { break }
                Start-Sleep -Milliseconds 500
            } while (-not $deadline.IsCancellationRequested)
            $body | Should -BeExactly $Id
        } finally {
            $deadline.Dispose()
            $client.Dispose()
            $state=Invoke-TestPrivate Get-ClcLiveIisState @($context)
            Write-Host "HTTP challenge elapsed $($clock.ElapsedMilliseconds) ms. Site $($state.siteState), pool $($state.poolState), workers $($state.workerCount)."
        }
        $manager=Invoke-TestPrivate Open-ClcIis
        try {
            $binding=$manager.Sites[$Id].Bindings | Where-Object Protocol -eq 'https'
            $binding.CertificateStoreName='My'
            $binding.CertificateHash=$Certificate.GetCertHash()
            $manager.CommitChanges()
        } finally { $manager.Dispose() }
        Invoke-TestPrivate Stop-ClcApplication @($context)
        [IO.File]::Delete($path)
        Write-Host 'Manual start with unassigned SNI served the synthetic hostname challenge over local HTTP. External certificate assigned.'
    }

    function Remove-NativeTestTarget($Inputs,$Layout) {
        $target=@{siteName=$Inputs.ApplicationId;applicationPoolName=$Inputs.ApplicationId;applicationRoot=$Layout.application}
        $manager=Invoke-TestPrivate Open-ClcIis
        try {
            $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
            if ($null -ne $resources.site -or $null -ne $resources.pool) {
                Invoke-TestPrivate Assert-ClcIisOwnership @($manager,$target,$resources)
                Invoke-TestPrivate Assert-ClcIisPhysicalIsolation @($manager,$target)
                $context=@{target=$target;siteId=$resources.site.Id;iisStopSeconds=60}
                Invoke-TestPrivate Stop-ClcApplication @($context)
            }
        } finally { $manager.Dispose() }
        $manager=Invoke-TestPrivate Open-ClcIis
        try {
            $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
            if ($null -ne $resources.site) { $manager.Sites.Remove($resources.site) }
            if ($null -ne $resources.pool) { $manager.ApplicationPools.Remove($resources.pool) }
            $manager.CommitChanges()
        } finally { $manager.Dispose() }
        $root=[IO.Path]::GetFullPath($Layout.root)
        if ([IO.Path]::GetDirectoryName($root) -ine [Environment]::GetFolderPath('CommonApplicationData') -or
            [IO.Path]::GetFileName($root) -cnotmatch '^clc-clc-probe-[a-f0-9]{10}$') { throw 'Unexpected native fixture cleanup path.' }
        if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
    }
}

Describe 'Disposable IIS commissioning and deployment' {
    It 'initializes and adopts a dedicated HTTPS site, then deploys, retries and restores in IIS' {
        if ($env:CLC_REQUIRE_NATIVE_INITIALIZE -ne '1') {
            Write-Host 'Disposable Windows Server 2022 IIS lifecycle: NOT RUN locally.'
            return
        }
        if ($env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or $env:GITHUB_ACTIONS -cne 'true') {
            throw 'Native IIS qualification requires a disposable GitHub-hosted runner.'
        }
        $nonce=[guid]::NewGuid().ToString('N').Substring(0,10)
        $name="clc-probe-$nonce"
        $dns="$name.invalid"
        $layout=Invoke-TestPrivate Get-ClcHostLayout @($name)
        $password=ConvertTo-SecureString ("F7!"+[guid]::NewGuid().ToString('N')) -AsPlainText -Force
        $inputs=@{ApplicationId=$name;TargetId="$name-dev";ExpectedRuntimeAccount="$env:COMPUTERNAME\$name";RuntimeEnvironment='Production'}
        $user=$null
        $cert=$null
        $trust=[Security.Cryptography.X509Certificates.X509Store]::new('Root','LocalMachine')
        $created=$false
        $trustAdded=$false
        try {
            $user=New-LocalUser -Name $name -Password $password -Description 'Disposable CLC IIS qualification'
            Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $user
            $fresh="clc-probe-$([guid]::NewGuid().ToString('N').Substring(0,10))"
            $deferred="clc-probe-$([guid]::NewGuid().ToString('N').Substring(0,10))"
            $httpOnly="clc-probe-$([guid]::NewGuid().ToString('N').Substring(0,10))"
            $cert=New-SelfSignedCertificate -DnsName @($dns,"$fresh.invalid","$deferred.invalid","$httpOnly.invalid") -CertStoreLocation 'Cert:\LocalMachine\My' -NotAfter (Get-Date).AddDays(1)
            $trust.Open('ReadWrite')
            $trust.Add($cert)
            $trustAdded=$true
            $manual="clc-probe-$([guid]::NewGuid().ToString('N').Substring(0,10))"
            $complete="clc-probe-$([guid]::NewGuid().ToString('N').Substring(0,10))"
            foreach ($id in $manual,$complete,$fresh,$deferred,$httpOnly) {
                $late=$null
                $standard=$inputs.Clone()
                $standard.ApplicationId=$id
                $standard.TargetId="$id-dev"
                $standardLayout=Invoke-TestPrivate Get-ClcHostLayout @($id)
                $hostname="$id.invalid"
                $credential=[pscredential]::new($inputs.ExpectedRuntimeAccount,$password)
                $preview=Initialize-ClcDeploymentHost @standard -Operation Preview -Hostname $hostname
                $preview.status | Should -Be Preview -Because ($preview.findings | ConvertTo-Json)
                $preview.iis.bindings.bindingInformation | Should -Be @("*:80:$hostname","*:443:$hostname")
                if ($id -in $manual,$complete) {
                    $preview.https.validation | Should -Be Deferred
                    $preview.administratorActions -join ' ' | Should -Match 'win-acme'
                } else { $preview.https.certificateThumbprint | Should -BeExactly $cert.Thumbprint }
                $standardLayout.root | Should -Not -Exist
                try {
                    if ($id -notin $deferred,$httpOnly) {
                        $bound=Initialize-ClcDeploymentHost @standard -Operation Initialize -Hostname $hostname -RuntimeCredential $credential
                    } else {
                        $null=Initialize-ClcDeploymentHost @standard -Operation Initialize -RuntimeCredential $credential
                        if ($id -eq $httpOnly) {
                            $manager=Invoke-TestPrivate Open-ClcIis
                            try {
                                $null=$manager.Sites[$id].Bindings.Add("*:80:$hostname",'http')
                                $manager.CommitChanges()
                            } finally { $manager.Dispose() }
                        }
                        $before=Get-TestTreeHashes $standardLayout.deployment
                        $acl=(Get-Acl $standardLayout.application).Sddl
                        $plan=Initialize-ClcDeploymentHost @standard -Operation Preview -Hostname $hostname
                        $plan.https.action | Should -Be Create
                        (Get-TestTreeHashes $standardLayout.deployment) | Should -BeExactly $before
                        $bound=Initialize-ClcDeploymentHost @standard -Operation ConfigureHttps -Hostname $hostname
                        (Get-Acl $standardLayout.application).Sddl | Should -BeExactly $acl
                    }
                    $bound.https.action | Should -Be Created
                    $bound.https.httpAction | Should -Be $(if ($id -eq $httpOnly) { 'Preserve' } else { 'Created' })
                    $manager=Invoke-TestPrivate Open-ClcIis
                    try {
                        $site=$manager.Sites[$id]
                        $site.ServerAutoStart | Should -BeFalse
                        $manager.ApplicationPools[$id].AutoStart | Should -BeFalse
                        $site.Bindings.Count | Should -Be 2
                        ($site.Bindings | Where-Object Protocol -eq 'http').BindingInformation | Should -BeExactly "*:80:$hostname"
                        $tls=$site.Bindings | Where-Object Protocol -eq 'https'
                        $tls.BindingInformation | Should -BeExactly "*:443:$hostname"
                        [int]$tls.SslFlags | Should -Be 1
                        if ($id -in $manual,$complete) {
                            $bound.https.validation | Should -Be Deferred
                            $bound.administratorActions -join ' ' | Should -Match 'win-acme'
                            $tls.CertificateHash | Should -BeNullOrEmpty
                            [Clc.Commissioning.Native]::HasTlsRegistration([ipaddress]::Any,443,$hostname) | Should -BeFalse
                            Write-Host 'Reloaded HTTP and unassigned SNI HTTPS without an HTTP.sys certificate registration.'
                        } else { [Convert]::ToHexString($tls.CertificateHash) | Should -BeExactly $cert.Thumbprint }
                    } finally { $manager.Dispose() }
                    if ($id -in $manual,$complete) {
                        $invalid=Test-ClcDeploymentHost @standard -Hostname $hostname
                        $invalid.ready | Should -BeFalse
                        $invalid.findings.code | Should -Contain 'Clc.HttpsBinding'
                        if ($id -eq $manual) {
                            $blocked=New-NativeTestPackage $standard 5 ('e'*40)
                            $before=(Get-FileHash $standardLayout.state).Hash
                            { Invoke-ClcIisDeployment @blocked -Hostname $hostname } | Should -Throw '*Host preflight*unassigned*'
                            (Get-FileHash $standardLayout.state).Hash | Should -BeExactly $before
                            Get-ChildItem $standardLayout.deployment -Filter 'attempt-*' | Should -BeNullOrEmpty
                        }
                        (Initialize-ClcDeploymentHost @standard -Operation ConfigureHttps -Hostname $hostname).status | Should -Be AlreadyInitialized
                        $late=New-SelfSignedCertificate -DnsName $hostname -CertStoreLocation 'Cert:\LocalMachine\My' -NotAfter (Get-Date).AddDays(1)
                        $trust.Add($late)
                        if ($id -eq $manual) {
                            Test-ManualCommissioning $id $standardLayout $hostname $late
                        } else {
                            (Initialize-ClcDeploymentHost @standard -Operation ConfigureHttps -Hostname $hostname).https.certificateAction | Should -Be Assigned
                        }
                        $verified=Test-ClcDeploymentHost @standard -Hostname $hostname
                        $verified.ready | Should -BeTrue -Because ($verified.findings | ConvertTo-Json)
                        $verified.https.certificateThumbprint | Should -BeExactly $late.Thumbprint
                        $manager=Invoke-TestPrivate Open-ClcIis
                        try {
                            $bindings=$manager.Sites[$id].Bindings
                            $bindings.Count | Should -Be 2
                            $bindings.Remove(($bindings | Where-Object Protocol -eq 'http'))
                            $manager.CommitChanges()
                        } finally { $manager.Dispose() }
                        (Test-ClcDeploymentHost @standard -Hostname $hostname).ready | Should -BeTrue
                        $paired=Initialize-ClcDeploymentHost @standard -Operation ConfigureHttps -Hostname $hostname
                        $paired.https.httpAction | Should -Be Created
                        $paired.https.certificateAction | Should -Be Preserve
                        $paired.https.certificateThumbprint | Should -BeExactly $late.Thumbprint
                    }
                    (Initialize-ClcDeploymentHost @standard -Operation ConfigureHttps -Hostname $hostname).https.action | Should -Be Preserve
                    $observed=Test-ClcDeploymentHost @standard -Hostname $hostname
                    $observed.ready | Should -BeTrue -Because ($observed.findings | ConvertTo-Json)
                    $observed.siteState | Should -Be Stopped
                    $observed.poolState | Should -Be Stopped
                    (Test-ClcDeploymentHost @standard -Hostname $dns).ready | Should -BeFalse
                    if ($id -eq $fresh) {
                        [IO.File]::WriteAllText($standardLayout.config,'{"Portal":{"Diagnostics":{"ShowDetailsInBrowser":false}}}')
                        $automatic=New-NativeTestPackage $standard 4 ('d'*40)
                        $installed=Invoke-ClcIisDeployment @automatic -Hostname $hostname
                        $installed.readiness["https://$hostname/health/ready"] | Should -Be Verified
                    }
                } finally {
                    try { Remove-NativeTestTarget $standard $standardLayout }
                    finally {
                        if ($late) {
                            $trust.Remove($late)
                            Remove-Item -LiteralPath "Cert:\LocalMachine\My\$($late.Thumbprint)" -ErrorAction Stop
                            $late.Dispose()
                        }
                    }
                }
            }
            $port=Get-NativeTestPort
            $parameters=@{RuntimeCredential=[pscredential]::new($inputs.ExpectedRuntimeAccount,$password);
                HttpsBindings=@(@{hostname=$dns;address='127.0.0.1';port=$port;certificateThumbprint=$cert.Thumbprint})}
            $preview=Initialize-ClcDeploymentHost -Operation Preview @inputs @parameters
            $preview.status | Should -Be 'Preview' -Because (($preview.findings | ForEach-Object { $_.message }) -join ' ')
            $created=$true
            $result=Initialize-ClcDeploymentHost -Operation Initialize @inputs @parameters
            $result.status | Should -Be 'InitializedNeedsConfiguration'
            $result.iis.siteState | Should -Be 'Stopped'
            $result.iis.poolState | Should -Be 'Stopped'
            $manager=Invoke-TestPrivate Open-ClcIis
            try {
                $site=$manager.Sites[$name]
                $http=Get-NativeTestPort
                $null=$site.Bindings.Add("127.0.0.1:$($http):$dns",'http')
                $manager.CommitChanges()
            } finally { $manager.Dispose() }
            [IO.File]::WriteAllText($layout.config,'{"Portal":{"Diagnostics":{"ShowDetailsInBrowser":false}}}')
            [IO.File]::WriteAllText((Join-Path $layout.keys 'existing.xml'),'persistent-data')
            [IO.File]::WriteAllText((Join-Path $layout.logs 'existing.log'),'existing-log')
            $configPath=Join-Path ([Environment]::SystemDirectory) 'inetsrv\config\applicationHost.config'
            $iisBefore=(Get-FileHash -LiteralPath $configPath).Hash
            [IO.Directory]::Move($layout.deployment,(Join-Path $layout.inbox 'archived-deployment'))
            $aclBefore=(Get-Acl -LiteralPath $layout.application).Sddl
            $wrongIdentity=$inputs.Clone()
            $wrongIdentity.ExpectedRuntimeAccount='NT AUTHORITY\SYSTEM'
            (Initialize-ClcDeploymentHost -Operation Preview @wrongIdentity -AdoptExisting).status | Should -Be 'Blocked'
            (Initialize-ClcDeploymentHost -Operation Preview @inputs -AdoptExisting -SiteName "$name-other").status | Should -Be 'Blocked'
            (Initialize-ClcDeploymentHost -Operation Preview @inputs -AdoptExisting -ApplicationPoolName "$name-other").status | Should -Be 'Blocked'
            (Initialize-ClcDeploymentHost -Operation Preview @inputs -AdoptExisting).status | Should -Be 'Preview'
            Test-Path -LiteralPath $layout.deployment | Should -BeFalse
            $null=[IO.Directory]::CreateDirectory($layout.deployment)
            $evidence=Join-Path $layout.deployment 'existing.txt'
            [IO.File]::WriteAllText($evidence,'retained')
            (Initialize-ClcDeploymentHost -Operation Preview @inputs -AdoptExisting).status | Should -Be 'Blocked'
            { Initialize-ClcDeploymentHost -Operation Initialize @inputs -AdoptExisting } | Should -Throw -ErrorId 'Clc.ExistingResources*'
            [IO.File]::ReadAllText($evidence) | Should -BeExactly 'retained'
            [IO.Directory]::Move($layout.deployment,(Join-Path $layout.inbox 'retained-evidence'))
            (Initialize-ClcDeploymentHost -Operation Initialize @inputs -AdoptExisting).status | Should -Be 'Adopted'
            (Get-Acl -LiteralPath $layout.application).Sddl | Should -BeExactly $aclBefore
            (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisBefore
            (Test-ClcDeploymentHost @inputs).status | Should -Be 'ReadyForFirstDeployment'

            $first=New-NativeTestPackage $inputs 1 ('a'*40) Inherited
            $second=New-NativeTestPackage $inputs 2 ('b'*40)
            $installed=Invoke-ClcIisDeployment @first
            $installed.status | Should -Be 'Deployed'
            $installed.workerCount | Should -Be 1
            $installed.siteAutoStart | Should -BeTrue
            $installed.poolAutoStart | Should -BeTrue
            (Test-ClcDeploymentHost @inputs).status | Should -BeExactly 'ReadyForDeployment'

            $fileRedirect=Join-Path $layout.keys 'redirected-file'
            $null=[IO.File]::CreateSymbolicLink($fileRedirect,(Join-Path $layout.application 'web.config'))
            try {
                $validation=Test-ClcDeploymentHost @inputs
                $validation.ready | Should -BeFalse
                $validation.findings.code | Should -BeExactly 'Clc.UnsafePath'
                $validation.findings.message | Should -BeLike "*'$fileRedirect'*'$($layout.application)'*"
            } finally { [IO.File]::Delete($fileRedirect) }

            $stateBefore=(Get-FileHash -LiteralPath $layout.state).Hash
            $filesBefore=Get-TestTreeHashes $layout.application
            $iisBefore=(Get-FileHash -LiteralPath $configPath).Hash
            $target=Get-Content -LiteralPath $layout.hostRecord -Raw | ConvertFrom-Json -AsHashtable
            $context=@{target=$target;siteId=$target.siteId}
            $running=Invoke-TestPrivate Get-ClcLiveIisState @($context)
            [IO.File]::WriteAllText($layout.config,'{"Portal":{"Diagnostics":{"ShowDetailsInBrowser":true}}}')
            { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.ConfigurationInvalid*' -ExpectedMessage '*Portal.Diagnostics.ShowDetailsInBrowser*'
            (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $stateBefore
            (Get-TestTreeHashes $layout.application) | Should -BeExactly $filesBefore
            (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisBefore
            $unchanged=Invoke-TestPrivate Get-ClcLiveIisState @($context)
            $unchanged.siteState | Should -BeExactly 'Started'
            $unchanged.poolState | Should -BeExactly 'Started'
            $unchanged.workerIds | Should -Be $running.workerIds

            [IO.File]::WriteAllText($layout.config,'{"Portal":{"Diagnostics":{"ShowDetailsInBrowser":false}}}')
            $upgraded=Invoke-ClcIisDeployment @second
            $upgraded.status | Should -Be 'Deployed'
            (Get-FileHash -LiteralPath (Join-Path $upgraded.backupPath 'Probe.dll')).Hash |
                Should -Not -Be (Get-FileHash -LiteralPath (Join-Path $layout.application 'Probe.dll')).Hash
            (Get-Content -LiteralPath $layout.state -Raw | ConvertFrom-Json).current.release.sourceCommit | Should -BeExactly ('b'*40)
            [IO.File]::ReadAllText((Join-Path $layout.keys 'existing.xml')) | Should -BeExactly 'persistent-data'
            [IO.File]::ReadAllText((Join-Path $layout.logs 'existing.log')) | Should -BeExactly 'existing-log'

            $incomplete=New-NativeTestPackage $inputs 3 ('c'*40) Incomplete
            { Invoke-ClcIisDeployment @incomplete } | Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*in-process ASP.NET Core hosting*'
            $failed=Get-Content -LiteralPath $layout.state -Raw | ConvertFrom-Json

            $ipv4=Invoke-TestPrivate Get-ClcLocalUnicastAddresses | Where-Object {
                $_.AddressFamily -eq 'InterNetwork' -and -not [ipaddress]::IsLoopback($_)
            } | Select-Object -First 1
            $ipv4 | Should -Not -BeNullOrEmpty
            $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
            try { $share=New-SmbShare -Name $name -Path $layout.application -ReadAccess $identity.Name -Temporary }
            finally { $identity.Dispose() }
            $sharePath="\\$ipv4\$name"
            try {
                $manager=Invoke-TestPrivate Open-ClcIis
                try {
                    $app=$manager.Sites[$name].Applications['/']
                    $null=$app.VirtualDirectories.Add('/share-isolation',$sharePath)
                    $manager.CommitChanges()
                } finally { $manager.Dispose() }
                $expected="*'$name/'*'$sharePath'*'$($layout.application)'*"
                $blocked=Initialize-ClcDeploymentHost -Operation Preview @inputs
                $blocked.status | Should -BeExactly 'Blocked'
                $blocked.findings.code | Should -BeExactly 'Clc.IisConflict'
                $blocked.findings.message | Should -BeLike $expected
                $validation=Test-ClcDeploymentHost @inputs
                $validation.ready | Should -BeFalse
                $validation.findings.code | Should -BeExactly 'Clc.IisConflict'
                { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.IisConflict*' -ExpectedMessage $expected
                { Restore-ClcIisDeployment @inputs -AttemptId $failed.pending.attemptId -Reason 'native-fixture' } |
                    Should -Throw -ErrorId 'Clc.IisConflict*' -ExpectedMessage $expected
                Write-Host 'Verified rejection of an SMB content overlap via a local IPv4 address during Preview, Validate, deployment and restore.'
            } finally {
                try {
                    $manager=Invoke-TestPrivate Open-ClcIis
                    try {
                        $directories=$manager.Sites[$name].Applications['/'].VirtualDirectories
                        $directory=$directories['/share-isolation']
                        if ($null -ne $directory) { $directories.Remove($directory); $manager.CommitChanges() }
                    } finally { $manager.Dispose() }
                } finally { $share | Remove-SmbShare -Force }
            }

            $iisBefore=(Get-FileHash -LiteralPath $configPath).Hash
            $validation=Test-ClcDeploymentHost @inputs
            $validation.status | Should -BeExactly 'RecoveryRequired'
            $validation.findings.code | Should -BeExactly 'Clc.RecoveryRequired'
            (Get-Acl -LiteralPath $layout.application).Sddl | Should -BeExactly $aclBefore
            (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisBefore
            $restored=Restore-ClcIisDeployment @inputs -AttemptId $failed.pending.attemptId -Reason 'native-fixture'
            $restored.status | Should -BeExactly 'RestoredPrevious'
            $restored.workerCount | Should -Be 1
            $restored.releaseId | Should -BeExactly 'v1-0-0-dev-2'
            $state=Get-Content -LiteralPath $layout.state -Raw | ConvertFrom-Json
            $state.pending | Should -BeNullOrEmpty
            $state.current.release.sourceCommit | Should -BeExactly ('b'*40)
        } finally {
            try { if ($created) { Remove-NativeTestTarget $inputs $layout } }
            finally {
                if ($cert) {
                    if ($trustAdded) { $trust.Remove($cert) }
                    Remove-Item -LiteralPath "Cert:\LocalMachine\My\$($cert.Thumbprint)" -ErrorAction Stop
                    $cert.Dispose()
                }
                $trust.Dispose()
                if ($user) { Remove-LocalUser -SID $user.SID }
            }
        }
    }
}
