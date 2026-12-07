BeforeAll {
    . "$PSScriptRoot/Support.ps1"

    function New-WorkerDescriptor([string]$Aces,[string]$Owner='SY') {
        # Model an administrator-provisioned object without changing the workstation's owners.
        $raw=[Security.AccessControl.RawSecurityDescriptor]::new("O:${Owner}G:SYD:P$Aces")
        $bytes=[byte[]]::new($raw.BinaryLength)
        $raw.GetBinaryForm($bytes,0)
        return @{ownerSid=$raw.Owner.Value;dacl=$raw.DiscretionaryAcl;bytes=$bytes;sha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))}
    }
}

Describe 'Runtime filesystem policy with Windows Authz and modeled IIS worker groups' {
    BeforeEach {
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $pool='S-1-5-82-1-2-3-4-5'
        $batch=@($pool,'S-1-5-32-568','S-1-5-3')
        $service=@($pool,'S-1-5-6')
        $admins=@('S-1-5-18','S-1-5-32-544')
        Mock Get-ClcSecurityObservation -ModuleName Clc.Deployment { $global:ClcWorkerSecurity }
    }
    AfterEach { Remove-Variable ClcWorkerSecurity -Scope Global -ErrorAction SilentlyContinue }

    It 'honors group allows and denies on Config and application.json for each logon policy' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(D;;0x1;;;S-1-5-32-568)(A;;0x1200a9;;;$sid)"
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config\application.json',$sid,'ReadFile',$batch) } | Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('application.json',$sid,'Read',$service)
        $global:ClcWorkerSecurity=New-WorkerDescriptor '(A;;0x1200a9;;;S-1-5-6)'
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config',$sid,'Read',$service)
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config',$sid,'Read',$batch) } | Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }
    It 'rejects a worker-group writer on <Path>' -ForEach @(
        @{Path='Application';Role='Read'},@{Path='Config';Role='Read'},@{Path='Inbox';Role='Protected'},
        @{Path='Deployment';Role='Protected'},@{Path='attempt.json';Role='Protected'},@{Path='stage';Role='Protected'},
        @{Path='backup';Role='Protected'}
    ) {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;0x1200a9;;;$sid)(A;;0x1301bf;;;$pool)"
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @($Path,$sid,$Role,$batch) } | Should -Throw -ErrorId 'Clc.DeploymentTrustBoundary*'
    }
    It 'requires inherited read and execute for files and directories at every depth' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;OICI;RC;;;OW)(A;OICI;0x1200a9;;;$pool)"
        Invoke-TestPrivate Assert-ClcApplicationAcl @('Application',$sid,$batch)
        foreach ($aces in @("(D;OIIO;0x20;;;$pool)(A;OICI;0x1200a9;;;$sid)","(A;OICINP;0x1200a9;;;$pool)")) {
            $global:ClcWorkerSecurity=New-WorkerDescriptor ("(A;OICI;RC;;;OW)"+$aces)
            { Invoke-TestPrivate Assert-ClcApplicationAcl @('Application',$sid,$batch) } | Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
        }
    }
    It 'accepts inherited Config file reads from a listable parent and still checks future directories' -Tag CommissioningPreflight {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;OICI;RC;;;OW)(A;CI;0x1200a9;;;$pool)(A;OIIO;0x120009;;;$pool)"
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config',$sid,'Read',$batch)
        Invoke-TestPrivate Assert-ClcInheritedAccess @('Config',$global:ClcWorkerSecurity.bytes,$sid,$batch,'Config')

        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;OICI;RC;;;OW)(A;;0x1200a9;;;$pool)(A;OICINPIO;0x120009;;;$pool)"
        { Invoke-TestPrivate Assert-ClcInheritedAccess @('Config',$global:ClcWorkerSecurity.bytes,$sid,$batch,'Config') } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }
    It 'uses the actual runner primary group when NTFS substitutes CREATOR GROUP' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(D;CIIO;0x20;;;CG)(A;OICI;RC;;;OW)(A;OICI;0x1200a9;;;$sid)"
        $actual=Get-Acl -LiteralPath ([IO.Directory]::CreateDirectory((Join-Path $TestDrive 'creator-group')).FullName)
        $primary=$actual.GetGroup([Security.Principal.SecurityIdentifier])
        $child=[Clc.Host.Native]::InheritedDescriptor($global:ClcWorkerSecurity.bytes,$null,$true)
        $raw=[Security.AccessControl.RawSecurityDescriptor]::new($child,0)
        $raw.Group | Should -Be $primary
        $raw.Owner.Value | Should -Be 'S-1-5-32-544'
        @($raw.DiscretionaryAcl | Where-Object { $_.AceQualifier -eq 'AccessDenied' }).SecurityIdentifier | Should -Contain $primary
        { Invoke-TestPrivate Assert-ClcApplicationAcl @('Application',$sid,($batch+@($primary.Value))) } | Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }
    It 'checks an existing parent only when a new managed directory needs to inherit its ACL' {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'live')).FullName
        $null=[IO.Directory]::CreateDirectory((Join-Path $root 'static'))
        $ctx=@{runtimeSid=$sid;workerGroups=$batch;layout=@{application=$root}}
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(D;CIIO;0x20;;;$pool)(A;OICI;RC;;;OW)(A;OICI;0x1200a9;;;$sid)"
        Invoke-TestPrivate Assert-ClcNewApplicationDirectories @($ctx,@('application/static'),@(@{path='application/static/file.txt'}))
        { Invoke-TestPrivate Assert-ClcNewApplicationDirectories @($ctx,@('application/static'),@(@{path='application/static/images/file.txt'})) } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }
    It 'checks the worker on an installed inventory descendant after the root passes' {
        $root=Join-Path $TestDrive 'Application'
        $null=[IO.Directory]::CreateDirectory($root)
        $file=Join-Path $root 'test.dll'
        [IO.File]::WriteAllBytes($file,[byte[]]@(42))
        $files=@(@{path='application/test.dll';length=1;sha256=(Get-FileHash $file).Hash.ToLowerInvariant()})
        $context=@{runtimeSid=$sid;workerGroups=$batch}
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;0x1200a9;;;$pool)"
        & (Get-Module Clc.Deployment) { param($p,$f,$c) $null=Get-ClcTreeInventory $p $f -HostContext $c } $root $files $context
        $denied=New-WorkerDescriptor "(D;;0x20;;;$pool)(A;;0x1200a9;;;$sid)"
        Mock Get-ClcSecurityObservation -ModuleName Clc.Deployment -ParameterFilter { $Path -like '*\test.dll' } { $denied }
        { & (Get-Module Clc.Deployment) { param($p,$f,$c) Get-ClcTreeInventory $p $f -HostContext $c } $root $files $context } |
            Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }
    It 'rejects worker control at <_> with the configured pool groups' -ForEach @('ProgramData','VolumeRoot') {
        $layout=@{root='C:\ProgramData\clc-probe';programData='C:\ProgramData';deployment='Deployment';inbox='Inbox';application='Application';config='config'
            keys='Keys';logs='Logs';hostRecord='host.json';state='state.json';lock=(Join-Path $TestDrive 'deployment.lock')}
        Mock Assert-ClcRuntimeAccess -ModuleName Clc.Deployment {}
        Mock Assert-ClcApplicationAcl -ModuleName Clc.Deployment {}
        Mock Assert-ClcSafeDescendants -ModuleName Clc.Deployment {}
        $blocked=switch ($_) {
            ProgramData { $layout.programData }
            VolumeRoot { 'C:\' }
        }
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;0x40;;;$pool)"
        $safe=New-WorkerDescriptor '(A;;FR;;;WD)'
        Mock Get-ClcSecurityObservation -ModuleName Clc.Deployment -ParameterFilter { $Path -ne $blocked } { $safe }
        { Invoke-TestPrivate Assert-ClcHostDirectoryAccess @($layout,$sid,$batch) } | Should -Throw -ErrorId 'Clc.DeploymentTrustBoundary*'
        Invoke-TestPrivate Assert-ClcHostDirectoryAccess @($layout,$sid,@('S-1-5-6'))
    }
    It 'accepts an elevated runner-owned lock and refuses unapproved owners and write grants' {
        $layout=@{root=$TestDrive;programData=$null;deployment='Deployment';inbox='Inbox';application='Application';config='config'
            keys='Keys';logs='Logs';hostRecord='host.json';state='state.json';lock=(Join-Path $TestDrive 'deployment.lock')}
        [IO.File]::WriteAllBytes($layout.lock,[byte[]]@())
        Mock Assert-ClcRuntimeAccess -ModuleName Clc.Deployment {}
        Mock Assert-ClcApplicationAcl -ModuleName Clc.Deployment {}
        Mock Assert-ClcSafeDescendants -ModuleName Clc.Deployment {}
        Mock Get-ClcEffectiveAccess -ModuleName Clc.Deployment { 0 }
        $worker='S-1-5-21-1-2-3-42'
        $unapproved='S-1-5-21-1-2-3-43'
        $grants='(A;;FA;;;SY)(A;;FA;;;BA)'
        foreach ($owner in @($sid,'SY','BA')) {
            $global:ClcWorkerSecurity=New-WorkerDescriptor $grants $owner
            Invoke-TestPrivate Assert-ClcHostDirectoryAccess @($layout,$worker,$batch)
        }
        Should -Invoke Get-ClcEffectiveAccess -ModuleName Clc.Deployment -Times 3 -Exactly -ParameterFilter {
            $Sid -eq 'S-1-5-21-1-2-3-42' -and $WorkerGroups -contains 'S-1-5-32-568'
        }
        $global:ClcWorkerSecurity=New-WorkerDescriptor $grants $unapproved
        { Invoke-TestPrivate Assert-ClcHostDirectoryAccess @($layout,$worker,$batch) } |
            Should -Throw -ErrorId 'Clc.DeploymentTrustBoundary*' -ExpectedMessage '*deployment.lock*'
        foreach ($writer in @($unapproved,$pool)) {
            $global:ClcWorkerSecurity=New-WorkerDescriptor "$grants(A;;0x2;;;$writer)" $sid
            { Invoke-TestPrivate Assert-ClcHostDirectoryAccess @($layout,$worker,$batch) } |
                Should -Throw -ErrorId 'Clc.DeploymentTrustBoundary*' -ExpectedMessage '*deployment.lock*'
        }
    }
    It 'accepts additional read grants and proven administrators on protected resources' {
        $otherAdmin='S-1-5-21-1-2-3-42'
        Mock Test-ClcAdministrativeTrustee -ModuleName Clc.Deployment { $Sid -ceq $otherAdmin }
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;GRGX;;;WD)(A;;FA;;;$otherAdmin)(A;;FR;;;$pool)"
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config\application.json',$sid,'ReadFile',$batch)
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;GRGX;;;WD)(A;;GW;;;WD)(A;;FR;;;$pool)"
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @('Config\application.json',$sid,'ReadFile',$batch) } |
            Should -Throw -ErrorId 'Clc.DeploymentTrustBoundary*'
    }
    It 'accepts a runtime group Full Control on Logs with additional data administrators' {
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;OICI;FA;;;$pool)(A;OICI;FA;;;S-1-5-21-1-2-3-42)"
        Invoke-TestPrivate Assert-ClcRuntimeAccess @('Logs',$sid,'Write',$batch)
    }
    It 'reuses a successful ACL decision only for the same descriptor and policy' {
        $cache=[Collections.Generic.HashSet[string]]::new()
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(A;;0x1;;;$pool)"
        & (Get-Module Clc.Deployment) { param($sid,$groups,$owners,$cache)
            $null=Assert-ClcAccess fixture $owners $owners $sid $groups -RequiredMask 1 -Cache $cache
            $null=Assert-ClcAccess fixture $owners $owners $sid $groups -RequiredMask 1 -Cache $cache
            { Assert-ClcAccess fixture $owners $owners $sid @('S-1-5-6') -RequiredMask 1 -Cache $cache } | Should -Throw
            { Assert-ClcAccess fixture $owners $owners $sid $groups -RequiredMask 3 -Cache $cache } | Should -Throw
            { Assert-ClcAccess fixture @('S-1-5-32-544') $owners $sid $groups -RequiredMask 1 -Cache $cache } | Should -Throw
        } $sid $batch $admins $cache
        $global:ClcWorkerSecurity=New-WorkerDescriptor "(D;;0x1;;;$pool)(A;;0x1;;;$sid)"
        { & (Get-Module Clc.Deployment) { param($sid,$g,$a,$c) Assert-ClcAccess fixture $a $a $sid $g -RequiredMask 1 -Cache $c } $sid $batch $admins $cache } | Should -Throw
        $cache.Count | Should -Be 1
    }
}
