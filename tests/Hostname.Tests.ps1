using namespace System.Security.Cryptography
using namespace System.Security.Cryptography.X509Certificates

BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    function New-TestCertificate($Dns='app.example.org',$From=-2,$Until=10,$Usage='1.3.6.1.5.5.7.3.1') {
        $key=[ECDsa]::Create()
        try {
            $request=[CertificateRequest]::new('CN=unused.example.org',$key,[HashAlgorithmName]::SHA256)
            $san=[SubjectAlternativeNameBuilder]::new()
            $san.AddDnsName($Dns)
            $request.CertificateExtensions.Add($san.Build())
            $oids=[OidCollection]::new()
            $null=$oids.Add([Oid]::new($Usage))
            $request.CertificateExtensions.Add([X509EnhancedKeyUsageExtension]::new($oids,$true))
            $date=[DateTimeOffset]::UtcNow.Date
            return $request.CreateSelfSigned($date.AddDays($From),$date.AddDays($Until))
        } finally { $key.Dispose() }
    }
    function New-TestHttp {
        @{Protocol='http';Host='app.example.org';BindingInformation='*:80:app.example.org';EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,80)}
    }
    function New-TestBinding($Name='app.example.org') {
        @{Protocol='https';Host=$Name;BindingInformation="*:443:$Name";EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,443)
            SslFlags=1;CertificateStoreName='My';CertificateHash=[byte[]]::new(20)}
    }
}

Describe 'Canonical environment hostname' {
    It 'uses an optional strict DNS label sequence' {
        Invoke-TestPrivate Resolve-ClcHostname @('') | Should -BeNullOrEmpty
        Invoke-TestPrivate Resolve-ClcHostname | Should -BeNullOrEmpty
        Invoke-TestPrivate Resolve-ClcHostname @('API-1.Example.ORG',@()) | Should -BeExactly 'api-1.example.org'
        $long=(('a'*63+'.')*3)+'b'*61
        Invoke-TestPrivate Resolve-ClcHostname @($long) | Should -BeExactly $long
        foreach ($value in @(' ', ' app.org','app.org ', 'app.org.', 'localhost','::1','127.0.0.1','127.1',
            '*.example.org','a..org','-a.org','a-.org','a_b.org','app.org/','user@app.org','http://app.org',
            'app.org:443','app.org?a','app.org#a','a.org,b.org','a b.org',("a.org"+[char]10),
            "a.org$([char]0)",'$(whoami).org',('a'*64+'.org'),($long+'b'))) {
            { Invoke-TestPrivate Resolve-ClcHostname @($value) } | Should -Throw -ErrorId 'Clc.HttpsBinding*' -Because "reject $value"
        }
        { Invoke-TestPrivate Resolve-ClcHostname @('app.org',@(@{})) } | Should -Throw '*CLC_HOSTNAME*CLC_HTTPS_BINDINGS*'
    }

    It 'preserves explicit custom and multiple bindings' {
        $list=@(@{hostname='A.org';certificateThumbprint='f'*40;address='127.0.0.1';port=8443;sni=$false;certificateStore='WebHosting'},
            @{hostname='b.org';certificateThumbprint='d'*40})
        $bindings=Invoke-TestPrivate Get-ClcCommissioningBinding @(,$list)
        $bindings.BindingInformation | Should -Be @('127.0.0.1:8443:a.org','*:443:b.org')
        $bindings[0].CertificateStoreName | Should -BeExactly 'WebHosting'
        $bindings[0].SslFlags | Should -Be 0
    }
}

Describe 'Installed certificate qualification with ephemeral keys' {
    BeforeEach {
        $inventory=@()
        Mock Get-ClcMachineCertificates -ModuleName Clc.Deployment { $inventory }
    }
    AfterEach { foreach ($certificate in $inventory) { $certificate.Dispose() } }

    It 'matches SAN wildcards for exactly one label and ignores the subject' {
        $cert=New-TestCertificate '*.example.org'
        $inventory=@($cert)
        Mock Test-ClcBindingTrust -ModuleName Clc.Deployment { $true }
        Invoke-TestPrivate Get-ClcCertificateProblem @($cert,'dev-overdrive.example.org') | Should -BeNullOrEmpty
        foreach ($dns in 'example.org','api.dev.example.org','other.invalid') {
            Invoke-TestPrivate Get-ClcCertificateProblem @($cert,$dns) | Should -Be 'hostname mismatch'
        }
        $exact=New-TestCertificate
        $inventory+=$exact
        Invoke-TestPrivate Get-ClcCertificateProblem @($exact,'unused.example.org') | Should -Be 'hostname mismatch'
    }

    It 'applies offline server authentication policy and rejects missing trust' {
        $server=New-TestCertificate
        $client=New-TestCertificate -Usage '1.3.6.1.5.5.7.3.2'
        $inventory=@($server,$client)
        Invoke-TestPrivate Get-ClcCertificateProblem @($server,'app.example.org') | Should -Match 'trust'
        foreach ($cert in $inventory) {
            $chain=[X509Chain]::new()
            try {
                $chain.ChainPolicy.TrustMode='CustomRootTrust'
                $chain.ChainPolicy.CustomTrustStore.Add($cert)
                Invoke-TestPrivate Test-ClcBindingTrust @($cert,$chain) | Should -Be ($cert -eq $server)
                $chain.ChainPolicy.DisableCertificateDownloads | Should -BeTrue
                $chain.ChainPolicy.RevocationMode | Should -Be 'Offline'
            } finally { $chain.Dispose() }
        }
    }

    It 'ranks expiration, issuance and ordinal thumbprint independently of order and disposes all candidates' {
        Mock Test-ClcBindingTrust -ModuleName Clc.Deployment { $true }
        $a=New-TestCertificate -Until 12
        $b=New-TestCertificate -Until 12
        $expected=@($a.Thumbprint,$b.Thumbprint | Sort-Object)[0]
        $inventory=@((New-TestCertificate -Until 11 -From -1),(New-TestCertificate -Until 12 -From -3),
            (New-TestCertificate 'other.example.org' -Until 20),$a,$b)
        foreach ($reverse in $false,$true) {
            $copies=@($inventory | ForEach-Object { [X509Certificate2]::new($_) })
            if ($reverse) { [array]::Reverse($copies) }
            Mock Get-ClcMachineCertificates -ModuleName Clc.Deployment { $copies }
            (Invoke-TestPrivate Resolve-ClcHttpsCertificate @('app.example.org')).thumbprint | Should -BeExactly $expected
            foreach ($copy in $copies) { $copy.Handle | Should -Be ([IntPtr]::Zero) }
        }
    }

    It 'reports no usable certificate and rejects a missing or expired bound hash despite alternatives' {
        { Invoke-TestPrivate Resolve-ClcHttpsCertificate @('app.example.org') } | Should -Throw '*app.example.org*LocalMachine\My*missing*'
        $expired=New-TestCertificate -Until -1
        $public=[X509CertificateLoader]::LoadCertificate($expired.RawData)
        $inventory=@($expired,$public,(New-TestCertificate -From 1))
        $binding=New-TestBinding
        $binding.CertificateHash=$expired.GetCertHash()
        { Invoke-TestPrivate Resolve-ClcHttpsCertificate @('app.example.org') } | Should -Throw '*expired*missing private key*not yet valid*'
        $inventory=@((New-TestCertificate -Until -1),(New-TestCertificate))
        $binding.CertificateHash=$inventory[0].GetCertHash()
        { Invoke-TestPrivate Resolve-ClcHttpsCertificate @('app.example.org',$binding) } | Should -Throw '*bound*expired*'
        $inventory=@((New-TestCertificate))
        { Invoke-TestPrivate Resolve-ClcHttpsCertificate @('app.example.org',$binding) } | Should -Throw '*bound*missing*'
    }

    It 'defers absent or unsuitable candidates only during standard commissioning' {
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]::Loopback }
        Mock Assert-ClcTlsRegistrationAvailable -ModuleName Clc.Deployment {}
        foreach ($case in 'empty','unsuitable') {
            if ($case -eq 'unsuitable') { $inventory=@((New-TestCertificate -Until -1),(New-TestCertificate 'other.example.org'),(New-TestCertificate)) }
            $plan=Invoke-TestPrivate Get-ClcBindingPlan @(@{Sites=@()},'probe','app.example.org')
            $plan.bindings.BindingInformation | Should -Be @('*:80:app.example.org','*:443:app.example.org')
            $plan.snapshot.https.validation | Should -Be Deferred
            $plan.snapshot.https.certificateThumbprint | Should -BeNullOrEmpty
            $plan.snapshot.valid | Should -Be 0
            $inventory=@()
        }
        $explicit=@(@{hostname='app.example.org';certificateThumbprint='A'*40})
        { Invoke-TestPrivate Get-ClcBindingPlan @(@{Sites=@()},'probe','',$explicit) } | Should -Throw '*bound certificate*missing*'
        Mock Get-ClcMachineCertificates -ModuleName Clc.Deployment { throw 'private native details' }
        { Invoke-TestPrivate Get-ClcBindingPlan @(@{Sites=@()},'probe','app.example.org') } | Should -Throw '*Could not inspect LocalMachine*'
    }

    It 'blocks a broken chain inspection even when automatic selection may defer' {
        $inventory=@((New-TestCertificate))
        Mock Test-ClcBindingTrust -ModuleName Clc.Deployment { throw 'chain engine unavailable' }
        { & (Get-Module Clc.Deployment) { Resolve-ClcHttpsCertificate app.example.org -AllowMissing } } | Should -Throw '*Could not inspect LocalMachine*'
    }

    It 'keeps unassigned SNI out of strict readiness even when HTTP is present' {
        $tls=New-TestBinding
        $tls.CertificateHash=$null
        $tls.CertificateStoreName=$null
        $site=@{Name='probe';Bindings=@((New-TestHttp),$tls)}
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]::Loopback }
        $snapshot=& (Get-Module Clc.Deployment) { param($s) Get-ClcIisBindingSnapshot @{Sites=@($s)} $s -Hostname app.example.org } $site
        $snapshot.findings.message | Should -Match 'unassigned'
        $snapshot.valid | Should -Be 0
        $snapshot.https | Should -BeNullOrEmpty
        Should -Invoke Get-ClcMachineCertificates -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'refuses ambiguous thumbprint matches during explicit qualification' {
        Mock Test-ClcBindingTrust -ModuleName Clc.Deployment { $true }
        $cert=New-TestCertificate
        $inventory=@($cert,[X509Certificate2]::new($cert))
        $binding=New-TestBinding
        $binding.CertificateHash=$cert.GetCertHash()
        { Invoke-TestPrivate Resolve-ClcHttpsCertificate @('app.example.org',$binding) } | Should -Throw '*ambiguous*'
    }

    It 'accepts an externally renewed bound certificate without preferring a newer one' {
        Mock Test-ClcBindingTrust -ModuleName Clc.Deployment { $true }
        $binding=New-TestBinding
        foreach ($days in 10,20) {
            $inventory=@((New-TestCertificate -Until 30),(New-TestCertificate -Until $days))
            $binding.CertificateHash=$inventory[1].GetCertHash()
            $wanted=$inventory[1].Thumbprint
            (Invoke-TestPrivate Resolve-ClcHttpsCertificate @('app.example.org',$binding)).thumbprint | Should -BeExactly $wanted
        }
    }
}

Describe 'Standard IIS binding and local readiness' {
    BeforeEach {
        $binding=New-TestBinding
        $site=@{Name='probe';Bindings=@((New-TestBinding 'alias.example.org'),$binding)}
        $manager=@{Sites=@($site)}
        Mock Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment { @{thumbprint='A'*40;expires=[DateTime]::UtcNow.AddDays(1)} }
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]::Loopback }
    }
    It 'only sends the canonical URL to local TLS even with a healthy alias' {
        $snapshot=& (Get-Module Clc.Deployment) { param($m,$s) Get-ClcIisBindingSnapshot $m $s -Hostname app.example.org } $manager $site
        @($snapshot.endpoints.Keys) | Should -Be @('https://app.example.org/health/ready')
        $snapshot.endpoints['https://app.example.org/health/ready'][0] | Should -Be ([ipaddress]::Loopback)
        $snapshot.https.action | Should -Be Preserve
        $site.Bindings.Count | Should -Be 2
    }
    It 'fails readiness when only the alias would return the correct identity' {
        $snapshot=& (Get-Module Clc.Deployment) { param($m,$s) Get-ClcIisBindingSnapshot $m $s -Hostname app.example.org } $manager $site
        $clock=@{ElapsedMilliseconds=0}
        $body=[IO.File]::ReadAllBytes((Join-Path $script:FixtureRoot 'readiness.json'))
        $ready=[Text.Encoding]::UTF8.GetString($body) | ConvertFrom-Json
        $manifest=@{applicationId=$ready.applicationId;releaseId=$ready.releaseId;source=@{commit=$ready.sourceCommit}}
        $context=@{bindings=$snapshot;target=@{siteName='probe'};environment=$ready.runtimeEnvironment;readiness=$null}
        Mock Start-ClcReadinessClock -ModuleName Clc.Deployment { $clock }
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            $clock.ElapsedMilliseconds=120000
            foreach ($url in $Endpoints.Keys) {
                @{Accepted=$url.Contains('alias.example.org');Bytes=$body;Status='TlsFailure'}
            }
        }
        Mock Get-ClcLiveIisState -ModuleName Clc.Deployment { @{siteState='Started';poolState='Started';workerCount=1} }
        { Invoke-TestPrivate Wait-ClcApplicationReady @($context,$manifest) } | Should -Throw '*app.example.org/health/ready*TlsFailure*'
        $context.readiness | Should -BeNullOrEmpty
    }

    It 'rejects <Change> despite a second usable hostname' -ForEach @(
        @{Change='wrong host'},@{Change='no SNI'},@{Change='CCS'},@{Change='HTTP'},@{Change='address'},
        @{Change='port'},@{Change='store'},@{Change='other site'},@{Change='no local endpoint'}
    ) {
        switch ($Change) {
            'wrong host' { $binding.Host='other.example.org' }
            'no SNI' { $binding.SslFlags=0 }
            'CCS' { $binding.SslFlags=3 }
            'HTTP' { $binding.Protocol='http' }
            'address' { $binding.BindingInformation='127.0.0.1:443:app.example.org' }
            'port' { $binding.BindingInformation='*:8443:app.example.org' }
            'store' { $binding.CertificateStoreName='WebHosting' }
            'other site' { $manager.Sites+=@{Name='other';Bindings=@($binding)} }
            'no local endpoint' { Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment {} }
        }
        { Invoke-TestPrivate Get-ClcExistingHttps @($manager,$site,'app.example.org') } | Should -Throw -ErrorId 'Clc.HttpsBinding*'
    }
}

Describe 'Binding-only commissioning on a recorded target' {
    BeforeEach {
        $inputs=@{ApplicationId='probe';TargetId='probe-dev';Hostname='App.example.org'}
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        $machine=Join-Path $TestDrive ([guid]::NewGuid())
        New-TestPrivateDirectory $machine
        Mock Get-ClcProgramDataRoot -ModuleName Clc.Deployment { $machine }
        $layout=Invoke-TestPrivate Get-ClcHostLayout @('probe')
        foreach ($name in 'Application','Config','Keys','Logs','Deployment','Inbox') {
            $null=[IO.Directory]::CreateDirectory((Join-Path $layout.root $name))
        }
        $target=@{schemaVersion=3;recordKind='host';applicationId='probe';targetId='probe-dev';siteName='probe';applicationPoolName='probe'
            applicationRoot=$layout.application;siteId=1}
        Write-TestJson $layout.hostRecord $target
        Write-TestJson $layout.state @{schemaVersion=2;recordKind='state';applicationId='probe';targetId='probe-dev';current=$null;pending=$null}
        $app=@{Path='/';ApplicationPoolName='probe';VirtualDirectories=@{'/'=@{PhysicalPath=$layout.application;Path='/'}}}
        $site=@{Name='probe';Id=1;Bindings=[Collections.ArrayList]::new();Applications=@{'/'=$app}}
        Add-Member ScriptMethod Add {
            param($info,$protocol,$store,$flags=0)
            $hash=if ($store) { $protocol }
            if ($store) { $protocol='https' }
            if (-not $global:ClcBindingTest.Contains('added')) { $global:ClcBindingTest.added=@() }
            $global:ClcBindingTest.added+=@{BindingInformation=$info;Host=$info.Split(':')[2];Protocol=$protocol
                CertificateHash=[byte[]]$hash;CertificateStoreName=$store;SslFlags=$flags;EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,[int]$info.Split(':')[1])}
            return $global:ClcBindingTest.added[-1]
        } -InputObject $site.Bindings -Force
        $global:ClcBindingTest=@{site=$site;commits=0;fail=$false}
        $manager=[pscustomobject]@{Sites=@($site)}
        $manager | Add-Member ScriptMethod Dispose {}
        $manager | Add-Member ScriptMethod CommitChanges {
            $global:ClcBindingTest.commits++
            if ($global:ClcBindingTest.fail) { throw 'private native diagnostic' }
            if ($global:ClcBindingTest.Contains('added')) {
                $global:ClcBindingTest.site.Bindings.AddRange($global:ClcBindingTest.added)
                if ($global:ClcBindingTest.Contains('partial')) { $global:ClcBindingTest.site.Bindings.RemoveAt(0) }
                $global:ClcBindingTest.Remove('added')
            }
        }
        Mock Open-ClcIis -ModuleName Clc.Deployment { $manager }
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { 'fixture' }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment { @{site=$site;pool=@{Name='probe'}} }
        Mock Assert-ClcIisPhysicalIsolation -ModuleName Clc.Deployment {}
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]::Loopback }
        Mock Assert-ClcTlsRegistrationAvailable -ModuleName Clc.Deployment {}
        Mock Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment { @{thumbprint='A'*40;expires=[DateTime]::UtcNow.AddDays(10)} }
        Mock Register-ClcSniCertificate -ModuleName Clc.Deployment {
            $tls=$site.Bindings | Where-Object Protocol -eq 'https'
            $tls.CertificateHash=$Binding.CertificateHash
            $tls.CertificateStoreName=$Binding.CertificateStoreName
        }
        $runtime=@{siteAutoStart=$false;poolAutoStart=$false;workerCount=0;poolState='Stopped';siteState='Unavailable'}
        Mock Get-ClcIisState -ModuleName Clc.Deployment {
            if (-not $UnboundInitialization) { $runtime.siteState='Stopped' }
            $runtime
        }
    }
    AfterEach { Remove-Variable -Name ClcBindingTest -Scope Global -ErrorAction SilentlyContinue }

    It 'previews and commits only the binding once and retains the files and records' {
        Add-TestAccess $layout.parent 'S-1-5-32-545' Write
        $permissions=(Get-Acl $layout.parent).Sddl
        Write-TestJson $layout.config @{kept=$true}
        $before=Get-TestTreeHashes $layout.root
        $preview=Initialize-ClcDeploymentHost @inputs -Operation Preview
        $preview.https.action | Should -Be Create -Because ($preview.findings | ConvertTo-Json)
        $preview.https.readinessUrl | Should -BeExactly 'https://app.example.org/health/ready'
        (Initialize-ClcDeploymentHost @inputs -Operation Initialize).status | Should -Be AlreadyInitialized
        (Get-TestTreeHashes $layout.root) | Should -BeExactly $before
        $global:ClcBindingTest.commits | Should -Be 0
        (Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps).https.action | Should -Be Created
        $site.Bindings.BindingInformation | Should -Be @('*:80:app.example.org','*:443:app.example.org')
        $site.Bindings[1].SslFlags | Should -Be 1
        [Convert]::ToHexString($site.Bindings[1].CertificateHash) | Should -BeExactly ('A'*40)
        (Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps).https.action | Should -Be Preserve
        $global:ClcBindingTest.commits | Should -Be 1
        $after=Get-TestTreeHashes $layout.root | ConvertFrom-Json -AsHashtable
        $after.Remove('\Deployment\deployment.lock')
        ($after | ConvertTo-Json -Compress) | Should -BeExactly $before
        (Get-Acl $layout.parent).Sddl | Should -BeExactly $permissions
        Should -Invoke Get-ClcIisState -ModuleName Clc.Deployment -ParameterFilter { -not $UnboundInitialization } -Times 2 -Exactly
    }

    It 'preserves the existing <Protocol> binding and completes its pair' -ForEach @(
        @{Protocol='http'},@{Protocol='https'}
    ) {
        $kept=if ($Protocol -eq 'http') { New-TestHttp } else { New-TestBinding }
        $site.Bindings.AddRange(@($kept))
        $preview=Initialize-ClcDeploymentHost @inputs -Operation Preview
        $preview.https.httpAction | Should -Be $(if ($Protocol -eq 'http') { 'Preserve' } else { 'Create' })
        $site.Bindings.Count | Should -Be 1
        $result=Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps
        $result.created.Count | Should -Be 1
        $site.Bindings.Count | Should -Be 2
        [object]::ReferenceEquals($site.Bindings[0],$kept) | Should -BeTrue
        (Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps).status | Should -Be AlreadyInitialized
        $global:ClcBindingTest.commits | Should -Be 1
    }

    It 'keeps unassigned SNI until explicit completion and never replaces a bound certificate' {
        Mock Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment -ParameterFilter { $AllowMissing } {}
        $preview=Initialize-ClcDeploymentHost @inputs -Operation Preview
        $preview.https.certificateAction | Should -Be Defer
        $preview.administratorActions -join ' ' | Should -Match 'win-acme'
        $site.Bindings.Count | Should -Be 0
        $result=Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps
        $result.https.validation | Should -Be Deferred
        $result.https.sni | Should -BeTrue
        $site.Bindings[1].CertificateHash | Should -BeNullOrEmpty
        $site.Bindings[1].CertificateStoreName | Should -BeNullOrEmpty
        (Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps).status | Should -Be AlreadyInitialized
        $global:ClcBindingTest.commits | Should -Be 1
        Mock Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment -ParameterFilter { $AllowMissing } {
            @{thumbprint='A'*40;expires=[DateTime]::UtcNow.AddDays(10)}
        }
        (Initialize-ClcDeploymentHost @inputs -Operation Preview).https.certificateAction | Should -Be Assign
        $site.Bindings[1].CertificateHash | Should -BeNullOrEmpty
        (Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps).https.certificateAction | Should -Be Assigned
        [Convert]::ToHexString($site.Bindings[1].CertificateHash) | Should -BeExactly ('A'*40)
        (Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps).https.certificateAction | Should -Be Preserve
        $global:ClcBindingTest.commits | Should -Be 2
        Should -Invoke Register-ClcSniCertificate -ModuleName Clc.Deployment -Times 1 -Exactly
    }

    It 'fails closed if completing an unassigned SNI registration has no effect' {
        $tls=New-TestBinding
        $tls.CertificateHash=$null
        $site.Bindings.AddRange(@((New-TestHttp),$tls))
        Mock Register-ClcSniCertificate -ModuleName Clc.Deployment {}
        { Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps } | Should -Throw '*differs*HTTP.sys*'
        $tls.CertificateHash | Should -BeNullOrEmpty
        $site.Bindings.Count | Should -Be 2
    }

    It 'refuses <Condition> without changing IIS' -ForEach @(
        @{Condition='target'},@{Condition='site id'},@{Condition='root'},@{Condition='pool'},@{Condition='workers'},
        @{Condition='startup'},@{Condition='running'},@{Condition='pending'},@{Condition='deployed'},@{Condition='busy'},
        @{Condition='unexpected'},@{Condition='HTTP.sys'},@{Condition='centralized'},@{Condition='changed selection'},
        @{Condition='changed binding'},@{Condition='inspection failure'},@{Condition='HTTP conflict'},@{Condition='extra'},@{Condition='HTTPS conflict'}
    ) {
        $held=$null
        switch ($Condition) {
            'target' { $inputs.TargetId='probe-production' }
            'site id' { $site.Id=3 }
            'root' { $app.VirtualDirectories['/'].PhysicalPath=$layout.keys }
            'pool' { $app.ApplicationPoolName='other' }
            'workers' { $runtime.workerCount=1 }
            'startup' { $runtime.poolAutoStart=$true }
            'running' { $runtime.siteState='Started' }
            'pending' { Mock Read-ClcLocalRecord -ModuleName Clc.Deployment -ParameterFilter { $Path -eq $layout.state } { @{applicationId='probe';targetId='probe-dev';pending=@{};current=$null} } }
            'deployed' { Mock Read-ClcLocalRecord -ModuleName Clc.Deployment -ParameterFilter { $Path -eq $layout.state } { @{applicationId='probe';targetId='probe-dev';pending=$null;current=@{}} } }
            'busy' { $held=Invoke-TestPrivate Open-ClcDeploymentLock @($layout) }
            'unexpected' { $site.Bindings=@((New-TestBinding 'other.example.org')) }
            'HTTP.sys' { Mock Assert-ClcTlsRegistrationAvailable -ModuleName Clc.Deployment { Invoke-TestPrivate Stop-ClcError @('Clc.HttpsBinding','HTTP.sys conflict') } }
            'centralized' {
                $ccs=New-TestBinding 'other.example.org'
                $ccs.SslFlags=2
                $manager.Sites+=@{Name='other';Bindings=@($ccs)}
            }
            'changed selection' {
                $counter=@{count=0}
                Mock Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment {
                    $counter.count++
                    @{thumbprint=$(if ($counter.count -gt 2) { 'B'*40 } else { 'A'*40 });expires=[DateTime]::UtcNow.AddDays(10)}
                }
            }
            'changed binding' { Mock Assert-ClcTlsRegistrationAvailable -ModuleName Clc.Deployment { $site.Bindings=@((New-TestBinding)) } }
            'HTTP conflict' { $manager.Sites+=@{Name='other';Bindings=@((New-TestHttp))} }
            'HTTPS conflict' { $manager.Sites+=@{Name='other';Bindings=@((New-TestBinding))} }
            'extra' { $site.Bindings=@((New-TestHttp),(New-TestBinding),(New-TestHttp)) }
            'inspection failure' { Mock Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment { Invoke-TestPrivate Stop-ClcError @('Clc.HttpsBinding','Certificate inspection failed') } }
        }
        try {
            $expected=switch ($Condition) {
                'target' { 'Clc.TargetMismatch*' }
                'busy' { 'Clc.DeploymentLocked*' }
                { $_ -in 'site id','root','pool' } { 'Clc.IisConflict*' }
                { $_ -in 'workers','startup','running' } { 'Clc.IisStateUnknown*' }
                { $_ -in 'pending','deployed' } { 'Clc.InvalidState*' }
                default { 'Clc.HttpsBinding*' }
            }
            { Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps } | Should -Throw -ErrorId $expected
            $global:ClcBindingTest.commits | Should -Be 0
            $global:ClcBindingTest.Contains('added') | Should -BeFalse
        } finally { if ($held) { $held.Dispose() } }
    }

    It 'detects an incomplete commit and retries by adding only the missing binding' {
        $global:ClcBindingTest.partial=$true
        $before=(Get-FileHash $layout.state).Hash
        { Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps } | Should -Throw '*verify both*HTTP.sys*'
        (Get-FileHash $layout.state).Hash | Should -Be $before
        $site.Bindings.Count | Should -Be 1
        $global:ClcBindingTest.Remove('partial')
        $retry=Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps
        $retry.created | Should -Be @('*:80:app.example.org')
        $retry.https.certificateAction | Should -Be Preserve
        (Get-FileHash $layout.state).Hash | Should -Be $before
    }

    It 'blocks a bad assignment without searching for a replacement or adding HTTP' {
        $bad=New-TestBinding
        $site.Bindings.AddRange(@($bad))
        Mock Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment -ParameterFilter { $null -ne $Binding } {
            Invoke-TestPrivate Stop-ClcError @('Clc.HttpsBinding','Expired bound certificate')
        }
        (Initialize-ClcDeploymentHost @inputs -Operation Preview).status | Should -Be Blocked
        { Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps } | Should -Throw '*Expired bound certificate*'
        Should -Invoke Resolve-ClcHttpsCertificate -ModuleName Clc.Deployment -ParameterFilter { $AllowMissing } -Times 0 -Exactly
        $global:ClcBindingTest.commits | Should -Be 0
        $global:ClcBindingTest.Contains('added') | Should -BeFalse
    }

    It 'preserves evidence and provides inspection guidance after an uncertain commit' {
        $global:ClcBindingTest.fail=$true
        { Initialize-ClcDeploymentHost @inputs -Operation ConfigureHttps } | Should -Throw '*Inspect*HTTP.sys*retrying*'
        $global:ClcBindingTest.commits | Should -Be 1
        $layout.state | Should -Exist
        $layout.hostRecord | Should -Exist
    }
}
