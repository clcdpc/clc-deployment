BeforeAll {
    . "$PSScriptRoot/Support.ps1"

    function New-WorkerDescriptor([string]$Aces,[string]$Owner='SY') {
        $raw=[Security.AccessControl.RawSecurityDescriptor]::new("O:${Owner}G:SYD:P$Aces")
        $bytes=[byte[]]::new($raw.BinaryLength)
        $raw.GetBinaryForm($bytes,0)
        return ,$bytes
    }
}

Describe 'Minimum runtime access with Windows Authz and modeled IIS worker groups' {
    BeforeEach {
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $pool='S-1-5-82-1-2-3-4-5'
        $batch=@($pool,'S-1-5-32-568','S-1-5-3')
        $service=@($pool,'S-1-5-6')
        Mock Get-ClcSecurityDescriptor -ModuleName Clc.Deployment { return ,$global:ClcWorkerSecurity }
    }
    AfterEach { Remove-Variable ClcWorkerSecurity -Scope Global -ErrorAction SilentlyContinue }

    It 'keeps the same SID in distinct deployment and worker authorization contexts' {
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            $observationGroup=@($identity.Groups.Value | Where-Object {
                $_ -in @('S-1-2-0','S-1-2-1','S-1-5-2','S-1-5-3','S-1-5-4','S-1-5-6','S-1-5-13','S-1-5-14') -or
                $_ -like 'S-1-5-64-*' -or $_ -like 'S-1-5-5-*'
            }) | Select-Object -First 1
        } finally { $identity.Dispose() }
        $observationGroup | Should -Not -BeNullOrEmpty
        $groups=if ($observationGroup -eq 'S-1-5-3') { $service } else { $batch }
        $descriptor=New-WorkerDescriptor "(A;;FR;;;$observationGroup)(A;;FW;;;$pool)(A;;0x20;;;$($groups[-1]))"
        $cache=[Collections.Generic.Dictionary[string,long]]::new()
        $deployment=Invoke-TestPrivate Get-ClcEffectiveAccess @($descriptor,$sid,'Deployment',@(),$cache)
        $withoutPool=Invoke-TestPrivate Get-ClcEffectiveAccess @($descriptor,$sid,'Worker',@(),$cache)
        $worker=Invoke-TestPrivate Get-ClcEffectiveAccess @($descriptor,$sid,'Worker',$groups,$cache)
        ($deployment -band 0x1) | Should -Be 1
        ($withoutPool -band 0x3) | Should -Be 0
        ($worker -band 0x23) | Should -Be 0x22
        $cache.Count | Should -Be 3

        $withDeny=New-WorkerDescriptor "(D;;0x1;;;$pool)(A;;FR;;;$sid)"
        ((Invoke-TestPrivate Get-ClcEffectiveAccess @($withDeny,$sid,'Worker',$batch,$cache)) -band 1) | Should -Be 0
        ((Invoke-TestPrivate Get-ClcEffectiveAccess @($withDeny,$sid,'Deployment',@(),$cache)) -band 1) | Should -Be 1
    }

    It 'honors group allows and denies on Config and application.json for each logon policy' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(D;;0x1;;;S-1-5-32-568)(A;;0x1200a9;;;$sid)"
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config\application.json',$sid,'ReadFile',$batch) } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*' -ExpectedMessage "*$sid*read external application configuration*application.json*"
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config\application.json',$sid,'ReadFile',$service)
        $global:ClcWorkerSecurity=New-WorkerDescriptor '(A;;0x1200a9;;;S-1-5-6)'
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config',$sid,'Read',$service)
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config',$sid,'Read',$batch) } | Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }

    It 'accepts Full Control through an IIS group, unrelated writers and a different owner on <Path>' -ForEach @(
        @{Path='Application';Inheritance='Application'},@{Path='Config';Inheritance='ConfigFile'}
    ) {
        # The domain-group SID is modeled so this fixture can run on a non-domain-joined machine.
        $domainGroup='S-1-5-21-100000001-100000002-100000003-512'
        $unmapped='S-1-5-21-1-2-3-3001'
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;OICI;FA;;;$pool)(A;OICI;GW;;;SU)(A;OICI;GW;;;$domainGroup)(A;OICI;0x2;;;$unmapped)" $sid
        Invoke-TestPrivate Assert-ClcRuntimeAccess @($Path,$sid,'Read',$batch)
        Invoke-TestPrivate Assert-ClcInheritedAccess @($Path,$sid,$batch,$Inheritance)
    }

    It 'reports the intended identity, resource and operation when effective access is unavailable' {
        Mock Get-ClcSecurityDescriptor -ModuleName Clc.Deployment { throw 'private descriptor error' }
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @('Application',$sid,'Read',$batch) } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*' -ExpectedMessage "*$sid*read and execute*Application*"
    }

    It 'requires inherited read and execute for application files and directories' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;OICI;0x1200a9;;;$pool)"
        Invoke-TestPrivate Assert-ClcInheritedAccess @('Application',$sid,$batch,'Application')
        foreach ($aces in @("(D;OIIO;0x20;;;$pool)(A;OICI;0x1200a9;;;WD)","(A;OICINP;0x1200a9;;;$pool)(A;OICI;FR;;;WD)")) {
            $global:ClcWorkerSecurity=New-WorkerDescriptor $aces
            { Invoke-TestPrivate Assert-ClcInheritedAccess @('Application',$sid,$batch,'Application') } |
                Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
        }
    }

    It 'accepts inherited read from a listable Config parent and rejects missing file access' -Tag CommissioningPreflight {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;CI;0x1200a9;;;$pool)(A;OIIO;0x120009;;;$pool)"
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config',$sid,'Read',$batch)
        Invoke-TestPrivate Assert-ClcInheritedAccess @('Config',$sid,$batch,'ConfigFile')

        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;0x1200a9;;;$pool)(A;OIIO;0x120008;;;$pool)"
        { Invoke-TestPrivate Assert-ClcInheritedAccess @('Config',$sid,$batch,'ConfigFile') } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }

    It 'uses the runner token owner and primary group when modeling NTFS inheritance' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(D;CIIO;0x20;;;CG)(A;OICI;0x1200a9;;;WD)"
        $actual=Get-Acl -LiteralPath ([IO.Directory]::CreateDirectory((Join-Path $TestDrive 'creator-group')).FullName)
        $primary=$actual.GetGroup([Security.Principal.SecurityIdentifier])
        $child=[Clc.Host.Native]::InheritedDescriptor($global:ClcWorkerSecurity,$null,$true)
        $raw=[Security.AccessControl.RawSecurityDescriptor]::new($child,0)
        $raw.Group | Should -Be $primary
        $raw.Owner | Should -Be $actual.GetOwner([Security.Principal.SecurityIdentifier])
        @($raw.DiscretionaryAcl | Where-Object { $_.AceQualifier -eq 'AccessDenied' }).SecurityIdentifier | Should -Contain $primary
        { Invoke-TestPrivate Assert-ClcInheritedAccess @('Application',$sid,($batch+@($primary.Value)),'Application') } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }

    It 'checks an existing parent when a new managed directory needs to inherit its ACL' {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'live')).FullName
        $null=[IO.Directory]::CreateDirectory((Join-Path $root 'static'))
        $ctx=@{runtimeSid=$sid;workerGroups=$batch;layout=@{application=$root}}
        $live=@{directories=@('application/static');files=@()}
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(D;CIIO;0x20;;;$pool)(A;OICI;FA;;;$sid)"
        Invoke-TestPrivate Assert-ClcApplicationPublication @($ctx,$live,@(@{path='application/static/file.txt'}))
        { Invoke-TestPrivate Assert-ClcApplicationPublication @($ctx,$live,@(@{path='application/static/images/file.txt'})) } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }

    It 'checks an installed binary even after the Application root passes' {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Application')).FullName
        $file=Join-Path $root 'test.dll'
        [IO.File]::WriteAllBytes($file,[byte[]]@(42))
        $files=@(@{path='application/test.dll';length=1;sha256=(Get-FileHash $file).Hash.ToLowerInvariant()})
        $context=@{runtimeSid=$sid;workerGroups=$batch}
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;0x1200a9;;;$pool)"
        & (Get-Module Clc.Deployment) { param($p,$f,$c) $null=Get-ClcTreeInventory $p $f -HostContext $c } $root $files $context
        $global:ClcDeniedWorkerSecurity=New-WorkerDescriptor "(D;;0x20;;;$pool)(A;;0x1200a9;;;WD)"
        try {
            Mock Get-ClcSecurityDescriptor -ModuleName Clc.Deployment -ParameterFilter { $Path -like '*\test.dll' } { return ,$global:ClcDeniedWorkerSecurity }
            { & (Get-Module Clc.Deployment) { param($p,$f,$c) Get-ClcTreeInventory $p $f -HostContext $c } $root $files $context } |
                Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*' -ExpectedMessage '*test.dll*'
        } finally { Remove-Variable ClcDeniedWorkerSecurity -Scope Global }
    }

    It 'accepts writable log files without execute when the parent allows rotation' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;CI;0x1000e7;;;$pool)(A;OIIO;0x12019f;;;$pool)(A;OICI;GW;;;SU)"
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Logs',$sid,'Logs',$batch)
        Invoke-TestPrivate Assert-ClcInheritedAccess @('Logs',$sid,$batch,'Logs')

        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;CI;0x1000a7;;;$pool)(A;OIIO;0x12019f;;;$pool)"
        { Invoke-TestPrivate Assert-ClcInheritedAccess @('Logs',$sid,$batch,'Logs') } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*' -ExpectedMessage '*rotate new log files*'
    }
}

Describe 'Native account type admission' {
    It 'rejects <Kind> when resolving an IIS SpecificUser' -ForEach @(
        @{Kind='the Administrators alias';Sid='S-1-5-32-544'},
        @{Kind='Authenticated Users';Sid='S-1-5-11'},
        @{Kind='an unknown account';Sid=$null}
    ) {
        $account=if ($Sid) { [Security.Principal.SecurityIdentifier]::new($Sid).Translate([Security.Principal.NTAccount]).Value }
            else { "$env:COMPUTERNAME\clc-absent-$([guid]::NewGuid().ToString('N'))" }
        { Invoke-TestPrivate Resolve-ClcRuntimeSid @($account) } |
            Should -Throw -ErrorId 'Clc.RuntimeIdentity*' -ExpectedMessage '*local or domain Windows user account*'
    }
}
