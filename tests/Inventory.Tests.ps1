BeforeAll { . "$PSScriptRoot/Support.ps1" }

Describe 'Deployment filesystem boundaries' {
    It 'replaces a <Content> hard-linked file independently and preserves its permissions' -ForEach @(
        @{Content='changed';Original='old'},@{Content='matching';Original='new'}
    ) {
        $work=Join-Path $TestDrive $Content
        $root=[IO.Directory]::CreateDirectory((Join-Path $work 'Application')).FullName
        $stage=[IO.Directory]::CreateDirectory((Join-Path $work 'Stage')).FullName
        $external=Join-Path $work 'external.txt'
        [IO.File]::WriteAllText($external,$Original)
        $installed=Join-Path $root 'file.txt'
        $null=New-Item -ItemType HardLink -Path $installed -Target $external
        Set-Content -LiteralPath $installed -Stream Zone.Identifier -Value 'test'
        $file=[IO.FileInfo]::new($installed)
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($file)
        $sidType=[Security.Principal.SecurityIdentifier]
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $sidType::new('S-1-5-11'),'ReadAttributes','Allow'))
        [IO.FileSystemAclExtensions]::SetAccessControl($file,$acl)
        $accessProperties=@(@{Name='Sid';Expression={$_.IdentityReference.Value}},
            'AccessControlType','FileSystemRights','IsInherited','InheritanceFlags','PropagationFlags')
        $expectedAccess=$acl.GetAccessRules($true,$true,$sidType) | Select-Object $accessProperties | ConvertTo-Json -Compress

        [IO.File]::WriteAllText((Join-Path $stage 'file.txt'),'new')
        $tree=Invoke-TestPrivate Get-ClcTreeInventory @($stage)
        Invoke-TestPrivate Set-ClcApplicationFiles @($root,$stage,$tree)
        [IO.File]::ReadAllText($external) | Should -BeExactly $Original
        [IO.File]::WriteAllText($external,'later external edit')
        [IO.File]::ReadAllText($installed) | Should -BeExactly 'new'
        $installedAcl=[IO.FileSystemAclExtensions]::GetAccessControl($file)
        # NTFS can normalize automatic inheritance flags while retaining the access rules.
        $installedAccess=$installedAcl.GetAccessRules($true,$true,$sidType) | Select-Object $accessProperties | ConvertTo-Json -Compress
        $installedAccess | Should -BeExactly $expectedAccess
        $installedAcl.AreAccessRulesProtected | Should -Be $acl.AreAccessRulesProtected
    }

    It 'refuses a directory junction before deleting application files' {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Application')).FullName
        $stage=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Stage')).FullName
        $persistent=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Persistent')).FullName
        $config=Join-Path $persistent 'settings.json'
        [IO.File]::WriteAllText($config,'preserve')
        $junction=Join-Path $root 'redirect'
        $null=New-Item -ItemType Junction -Path $junction -Target $persistent
        try {
            $tree=Invoke-TestPrivate Get-ClcTreeInventory @($stage)
            { Invoke-TestPrivate Set-ClcApplicationFiles @($root,$stage,$tree) } | Should -Throw -ErrorId 'Clc.UnsafePath*'
            [IO.File]::ReadAllText($config) | Should -BeExactly 'preserve'
        } finally { [IO.Directory]::Delete($junction) }
    }

    It 'rejects a backup with unexpected bytes or additional directories' {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Application')).FullName
        $backup=Join-Path $TestDrive 'Backup'
        [IO.File]::WriteAllText((Join-Path $root 'app.txt'),'previous')
        $digest=Invoke-TestPrivate New-ClcBackup @($root,$backup)
        $null=Invoke-TestPrivate Get-ClcVerifiedBackup @($backup,$digest)
        $null=[IO.Directory]::CreateDirectory((Join-Path $backup 'unexpected'))
        { Invoke-TestPrivate Get-ClcVerifiedBackup @($backup,$digest) } | Should -Throw -ErrorId 'Clc.BackupInvalid*'
    }
}

Describe 'Persistent storage isolation on NTFS' {
    BeforeEach {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'clc-apps/namespace')).FullName
        $layout=@{root=$root;parent=(Split-Path $root);application=(Join-Path $root 'Application');deployment=(Join-Path $root 'Deployment')}
        $keys=Join-Path $root 'Keys'
        $separate=Join-Path $TestDrive 'data'
        foreach ($path in @($layout.application,$layout.deployment,$keys,$separate)) {
            $null=[IO.Directory]::CreateDirectory($path)
        }
    }

    It 'rejects redirects back into unrelated CLC storage' {
        $old=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'CLC/namespace'))
        $link=Join-Path $keys 'store'
        $null=New-Item -ItemType Junction -Path $link -Target $old.FullName
        try { { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } | Should -Throw -ErrorId 'Clc.UnsafePath*' }
        finally { [IO.Directory]::Delete($link) }
    }

    It 'permits ordinary directories and top-level or nested redirects to separate storage' {
        { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } | Should -Not -Throw
        $top=Join-Path $root 'Logs'
        $nested=Join-Path $keys 'store'
        $null=New-Item -ItemType Junction -Path $top -Target $separate
        try {
            $null=New-Item -ItemType Junction -Path $nested -Target $separate
            try { { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } | Should -Not -Throw }
            finally { [IO.Directory]::Delete($nested) }
        } finally { [IO.Directory]::Delete($top) }
    }

    It 'rejects a <Placement> redirect to <Target> with both paths in the finding' -ForEach @(
        @{Placement='top-level';Target='application';Overlap='application'},
        @{Placement='nested';Target='application';Overlap='application'},
        @{Placement='nested';Target='deployment';Overlap='deployment'},
        @{Placement='nested';Target='root';Overlap='application'}
    ) {
        $link=if ($Placement -ceq 'top-level') { Join-Path $root 'Logs' } else { Join-Path $keys 'store' }
        $null=New-Item -ItemType Junction -Path $link -Target $layout[$Target]
        try {
            { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } |
                Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage "*'$link'*'$($layout[$Overlap])'*"
        } finally { [IO.Directory]::Delete($link) }
    }

    It 'follows a redirect chain and stops revisiting a separate directory cycle' {
        $alias=Join-Path $TestDrive 'alias'
        $store=Join-Path $keys 'store'
        $cycle=Join-Path $separate 'back'
        $overlap=Join-Path $separate 'overlap'
        try {
            $null=New-Item -ItemType Junction -Path $alias -Target $separate
            $null=New-Item -ItemType Junction -Path $store -Target $alias
            $null=New-Item -ItemType Junction -Path $cycle -Target $separate
            { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } | Should -Not -Throw

            $null=New-Item -ItemType Junction -Path $overlap -Target $layout.deployment
            { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } |
                Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage "*overlap'*'$($layout.deployment)'*"
        } finally {
            foreach ($link in @($overlap,$cycle,$store,$alias)) {
                if ([IO.Directory]::Exists($link)) { [IO.Directory]::Delete($link) }
            }
        }
    }

    It 'rejects a nested junction whose target is missing' {
        $link=Join-Path $keys 'missing'
        $null=New-Item -ItemType Junction -Path $link -Target $separate
        try {
            [IO.Directory]::Delete($separate)
            { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } |
                Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage "*Could not resolve*'$link'*"
        } finally { [IO.Directory]::Delete($link) }
    }
}
