BeforeAll {
    . "$PSScriptRoot/Support.ps1"

    function Set-FixtureDacl($Path,$Aces) {
        $item=Get-Item -LiteralPath $Path
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($item,[Security.AccessControl.AccessControlSections]::Access)
        $acl.SetSecurityDescriptorSddlForm("D:P$Aces",[Security.AccessControl.AccessControlSections]::Access)
        [IO.FileSystemAclExtensions]::SetAccessControl($item,$acl)
    }
    function Assert-FixtureKeyStore($Root,$Sid) {
        & (Get-Module Clc.Deployment) { param($Path,$Account) Assert-ClcSafeDescendants $Path -KeyRuntimeSid $Account } $Root $Sid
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
    It 'identifies a protected file with <Reason>' -ForEach @(
        @{Reason='no effective data read';Aces='(A;;0x120088;;;WD)'}
        @{Reason='explicit group deny of data read';Aces='(D;;0x1;;;WD)(A;;FR;;;WD)'}
        @{Reason='an unapproved writer';Aces='(A;;FRFW;;;WD)'}
    ) {
        Set-FixtureDacl $key $Aces
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$key'*"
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
        @{Location='nested';Reason='child write is denied';Child='(D;OIIO;0x2;;;WD)(A;OIIO;0x1301bf;;;{0})'}
        @{Location='root';Reason='new files cannot be renamed';Child='(A;OIIO;FRFW;;;{0})'}
    ) {
        $path=if ($Location -eq 'root') { $root } else { $nested }
        $inheritance=$Child -f $sid
        Set-FixtureDacl $path ($inheritance+"(A;;0x1301bf;;;$sid)")
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*' -ExpectedMessage "*'$path'*"
    }
    It 'accepts minimal nested directory rights, parent delete-child and file-only Creator Owner inheritance' {
        Set-FixtureDacl $key "(A;;FR;;;$sid)"
        Set-FixtureDacl $nested "(A;;0x100063;;;$sid)(A;OIIONP;FRFW;;;CO)"
        Assert-FixtureKeyStore $root $sid
        $temp=Join-Path $nested 'new.tmp'
        $published=Join-Path $nested 'new.xml'
        [IO.File]::OpenWrite($temp).Dispose()
        [IO.File]::Move($temp,$published)
        [IO.File]::OpenRead($published).Dispose()
    }
    It 'checks the directory policy even after caching the same descriptor for file read' {
        Set-FixtureDacl $key "(A;;FR;;;$sid)"
        Set-FixtureDacl $nested "(A;;FR;;;$sid)"
        $cache=[Collections.Generic.HashSet[string]]::new()
        Invoke-TestPrivate Assert-ClcKeyAccess @($key,$sid,'File',$cache)
        (Get-Acl -LiteralPath $key).Sddl | Should -BeExactly (Get-Acl -LiteralPath $nested).Sddl
        { Invoke-TestPrivate Assert-ClcKeyAccess @($nested,$sid,'Directory',$cache) } | Should -Throw -ErrorId 'Clc.KeyStoreAccess*'
    }
    It 'retains physical safety checks on key files' {
        [IO.File]::WriteAllText(($key+':foreign'),'fixture')
        { Assert-FixtureKeyStore $root $sid } | Should -Throw -ErrorId 'Clc.UnsafePath*'
    }
}
