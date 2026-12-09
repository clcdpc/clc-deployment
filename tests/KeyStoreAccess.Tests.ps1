BeforeAll {
    . "$PSScriptRoot/Support.ps1"

    function Set-FixtureDacl($Path,$Aces) {
        $item=Get-Item -LiteralPath $Path
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($item,[Security.AccessControl.AccessControlSections]::Access)
        $acl.SetSecurityDescriptorSddlForm("D:P$Aces",[Security.AccessControl.AccessControlSections]::Access)
        [IO.FileSystemAclExtensions]::SetAccessControl($item,$acl)
    }
    function Assert-FixtureKeyStore($Root,$Sid,[string[]]$WorkerGroups=@()) {
        & (Get-Module Clc.Deployment) {
            param($Path,$Account,$Groups)
            Assert-ClcSafeDescendants $Path -KeyRuntimeSid $Account -WorkerGroups $Groups
        } $Root $Sid $WorkerGroups
    }
}

Describe 'Key-store preflight with NTFS ACLs and Windows Authz for the current token' {
    BeforeEach {
        $workspace=New-TestWorkspace
        $root=Join-Path $workspace 'Keys'
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $null=[IO.Directory]::CreateDirectory($root)
        Set-FixtureDacl $root "(A;OICI;0x1301bf;;;$sid)"
        $nested=Join-Path $root 'nested'
        $null=[IO.Directory]::CreateDirectory($nested)
        $key=Join-Path $nested 'key.xml'
        [IO.File]::WriteAllBytes($key,[byte[]]@())
    }
    AfterEach {
        foreach ($path in @($root,$nested)) { Set-FixtureDacl $path "(A;OICI;FA;;;$sid)" }
        Set-FixtureDacl $key "(A;;FA;;;$sid)"
        Remove-TestWorkspace $workspace
    }

    It 'accepts inherited Modify and the actual create, rename and read operations' {
        Assert-FixtureKeyStore $root $sid
        $temp=Join-Path $nested 'new.tmp'
        $published=Join-Path $nested 'new.xml'
        [IO.File]::OpenWrite($temp).Dispose()
        [IO.File]::Move($temp,$published)
        [IO.File]::OpenRead($published).Dispose()
    }
    It 'accepts an existing protected file with only group read access' {
        Set-FixtureDacl $key '(A;;FR;;;WD)'
        (Get-Acl -LiteralPath $key).AreAccessRulesProtected | Should -BeTrue
        Assert-FixtureKeyStore $root $sid
    }
    It 'reads a protected file whose parent supplies Read Attributes' {
        [IO.File]::WriteAllBytes($key,[byte[]]@(42))
        Set-FixtureDacl $key "(A;;0x120009;;;$sid)"
        Assert-FixtureKeyStore $root $sid
        [IO.File]::ReadAllBytes($key) | Should -Be 42
    }
    It 'rechecks namespace listing when the worker lacks Read Attributes on the key root' {
        $poolSid='S-1-5-82-1-2-3-4-5'
        $cache=[Collections.Generic.Dictionary[string,long]]::new()
        $parameters=@($root,$sid,'Root',$cache,@($poolSid))
        Set-FixtureDacl $root "(D;;0x80;;;$poolSid)(A;OICI;0x1301bf;;;$sid)"
        Set-FixtureDacl $workspace "(A;OICI;FA;;;$sid)"
        Invoke-TestPrivate Assert-ClcKeyAccess $parameters

        Set-FixtureDacl $workspace "(D;;0x1;;;$poolSid)(A;OICI;FA;;;$sid)"
        { Invoke-TestPrivate Assert-ClcKeyAccess $parameters } |
            Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage '*Read Attributes*'

        Set-FixtureDacl $root "(A;OICI;0x1301bf;;;$sid)"
        Invoke-TestPrivate Assert-ClcKeyAccess $parameters
    }
    It 'applies an injected pool SID to <Location> for both allow and deny' -ForEach @(
        @{Location='existing file'},@{Location='future file'}
    ) {
        $poolSid='S-1-5-82-1-2-3-4-5'
        $groups=@($poolSid,'S-1-5-32-568')
        if ($Location -eq 'existing file') {
            $path=$key
            # The observing process can inspect metadata. Only the modeled pool SID can read data.
            Set-FixtureDacl $path "(A;;0x120088;;;$sid)(A;;FR;;;$poolSid)"
        } else {
            $path=$nested
            Set-FixtureDacl $key "(A;;FR;;;$sid)"
            Set-FixtureDacl $path "(A;;FA;;;$sid)(A;OIIO;FR;;;$poolSid)"
        }
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$path'*"
        Assert-FixtureKeyStore $root $sid $groups
        if ($Location -eq 'existing file') {
            Set-FixtureDacl $path "(D;;0x1;;;$poolSid)(A;;FR;;;$sid)"
        } else {
            Set-FixtureDacl $path "(D;OIIO;0x1;;;$poolSid)(A;OICI;0x1301bf;;;$sid)"
        }
        Assert-FixtureKeyStore $root $sid
        { Assert-FixtureKeyStore $root $sid $groups } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$path'*"
    }
    It 'evaluates a batch deny and service allow using the configured worker logon' {
        $poolSid='S-1-5-82-1-2-3-4-5'
        Set-FixtureDacl $key "(D;;0x1;;;S-1-5-3)(D;;0x1;;;IU)(D;;0x1;;;NU)(A;;0x120088;;;$sid)(A;;FR;;;S-1-5-6)"
        Assert-FixtureKeyStore $root $sid @($poolSid,'S-1-5-32-568','S-1-5-6')
        { Assert-FixtureKeyStore $root $sid @($poolSid,'S-1-5-32-568','S-1-5-3') } |
            Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$key'*"
    }
    It 'applies the configured worker groups to actual NTFS log directory access' {
        $pool='S-1-5-82-1-2-3-4-5'
        Set-FixtureDacl $root "(D;;0x2;;;$pool)(A;OICI;0x1301bf;;;$sid)"
        Invoke-TestPrivate Assert-ClcRuntimeAccess @($root,$sid,'Logs',@('S-1-5-6'))
        { Invoke-TestPrivate Assert-ClcRuntimeAccess @($root,$sid,'Logs',@($pool,'S-1-5-3')) } | Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
        Set-FixtureDacl $root "(D;OIIO;0x2;;;$pool)(A;OICI;0x1301bf;;;$sid)"
        { Invoke-TestPrivate Assert-ClcInheritedAccess @($root,$sid,@($pool,'S-1-5-3'),'Logs') } | Should -Throw -ErrorId 'Clc.InsufficientRuntimeAccess*'
    }
    It 'does not reuse cached key read access after IIS group membership changes' {
        $pool='S-1-5-82-1-2-3-4-5'
        Set-FixtureDacl $key "(D;;0x1;;;$pool)(A;;FR;;;$sid)"
        $cache=[Collections.Generic.Dictionary[string,long]]::new()
        Invoke-TestPrivate Assert-ClcKeyAccess @($key,$sid,'File',$cache,@('S-1-5-6'))
        { Invoke-TestPrivate Assert-ClcKeyAccess @($key,$sid,'File',$cache,@($pool,'S-1-5-3')) } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*'
    }
    It 'honors an IIS_IUSRS deny inherited by a future key' {
        Set-FixtureDacl $key "(A;;FR;;;$sid)"
        Set-FixtureDacl $nested "(D;OIIO;0x1;;;S-1-5-32-568)(A;OICI;0x1301bf;;;$sid)"
        { Assert-FixtureKeyStore $root $sid @('S-1-5-82-1-2-3-4-5','S-1-5-32-568','S-1-5-3') } |
            Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$nested'*"
    }
    It 'identifies a protected file with <Reason>' -ForEach @(
        @{Reason='no effective data read';Aces='(A;;0x120088;;;WD)';Code='Clc.KeyStoreAccess'}
        @{Reason='explicit group deny of data read';Aces='(D;;0x1;;;WD)(A;;FR;;;WD)';Code='Clc.KeyStoreAccess'}
    ) {
        Set-FixtureDacl $key $Aces
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId "$Code*" -ExpectedMessage "*'$key'*"
    }
    It 'accepts additional write access to existing keys when the worker can read them' {
        Set-FixtureDacl $key '(A;;FRFW;;;WD)(A;;FW;;;S-1-5-21-1-2-3-3001)'
        Assert-FixtureKeyStore $root $sid
    }
    It 'rejects a nested directory with a deny of <Right>' -ForEach @(
        @{Right='traverse';Bit='0x20'}
        @{Right='add file';Bit='0x2'}
    ) {
        Set-FixtureDacl $nested "(D;;$Bit;;;WD)(A;OICI;0x1301bf;;;$sid)"
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$nested'*"
    }
    It 'rejects <Location> where <Reason>' -ForEach @(
        @{Location='root';Reason='allow applies only to the directory';Child=''}
        @{Location='nested';Reason='only directories inherit';Child='(A;CIIO;0x1301bf;;;{0})'}
        @{Location='nested';Reason='child data read is denied';Child='(D;OIIO;0x1;;;WD)(A;OIIO;0x1301bf;;;{0})'}
        @{Location='root';Reason='new files cannot be renamed';Child='(A;OIIO;FRFW;;;{0})'}
    ) {
        $path=if ($Location -eq 'root') { $root } else { $nested }
        $inheritance=$Child -f $sid
        Set-FixtureDacl $path ($inheritance+"(A;;0x1301bf;;;$sid)")
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$path'*"
    }
    It 'publishes and reads a key with <Rename> and no inherited write grant' -ForEach @(
        @{Rename='file Delete';DirectoryMask='0x100023';ChildMask='FRSD'}
        @{Rename='parent DeleteChild';DirectoryMask='0x100063';ChildMask='FR'}
    ) {
        Set-FixtureDacl $key "(A;;FR;;;$sid)"
        Set-FixtureDacl $nested "(A;;$DirectoryMask;;;$sid)(A;OIIONP;$ChildMask;;;CO)"
        Assert-FixtureKeyStore $root $sid
        $temp=Join-Path $nested 'new.tmp'
        $published=Join-Path $nested 'new.xml'
        $stream=[IO.File]::OpenWrite($temp)
        try { $stream.WriteByte(42) } finally { $stream.Dispose() }
        [IO.File]::Move($temp,$published)
        [IO.File]::ReadAllBytes($published) | Should -Be 42
    }
    It 'checks the directory policy even after caching the same descriptor for file read' {
        Set-FixtureDacl $key "(A;;FR;;;$sid)"
        Set-FixtureDacl $nested "(A;;FR;;;$sid)"
        $cache=[Collections.Generic.Dictionary[string,long]]::new()
        Invoke-TestPrivate Assert-ClcKeyAccess @($key,$sid,'File',$cache)
        (Get-Acl -LiteralPath $key).Sddl | Should -BeExactly (Get-Acl -LiteralPath $nested).Sddl
        { Invoke-TestPrivate Assert-ClcKeyAccess @($nested,$sid,'Directory',$cache) } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*'
    }
    It 'retains physical safety checks on key files' {
        [IO.File]::WriteAllText(($key+':foreign'),'fixture')
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId 'Clc.UnsafePath*'
    }
}
