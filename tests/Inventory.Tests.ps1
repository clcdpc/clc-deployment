BeforeAll { . "$PSScriptRoot/Support.ps1" }

Describe 'Deployment filesystem boundaries' {
    It 'accepts existing named streams and replaces a hard-linked file without modifying its other name' {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Application')).FullName
        $stage=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Stage')).FullName
        $external=Join-Path $TestDrive 'external.txt'
        [IO.File]::WriteAllText($external,'old')
        $installed=Join-Path $root 'file.txt'
        $null=New-Item -ItemType HardLink -Path $installed -Target $external
        Set-Content -LiteralPath $installed -Stream Zone.Identifier -Value 'test'
        [IO.File]::WriteAllText((Join-Path $stage 'file.txt'),'new')
        $tree=Invoke-TestPrivate Get-ClcTreeInventory @($stage)
        Invoke-TestPrivate Set-ClcApplicationFiles @($root,$stage,$tree)
        [IO.File]::ReadAllText($external) | Should -BeExactly 'old'
        [IO.File]::ReadAllText($installed) | Should -BeExactly 'new'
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
