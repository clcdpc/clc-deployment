BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    $move="$PSScriptRoot/../tools/Move-ClcDeploymentLayout.ps1"
    function Get-FlatLayout($Id) { & (Get-Module Clc.Deployment) { param($Id) Get-ClcHostLayout $Id -Flat } $Id }
    function Add-TestAccess($Path,$Sid,$Rights,$Type='Allow') {
        $acl=Get-Acl -LiteralPath $Path
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($Sid),$Rights,'None','None',$Type))
        Set-Acl -LiteralPath $Path -AclObject $acl
    }
}

Describe 'Machine storage on NTFS' {
    BeforeEach {
        $workspace=Join-Path $TestDrive ([guid]::NewGuid())
        New-TestPrivateDirectory $workspace
        $data=[IO.Directory]::CreateDirectory((Join-Path $workspace 'ProgramData')).FullName
        Mock Get-ClcProgramDataRoot -ModuleName Clc.Deployment { $data }
        $layout=Invoke-TestPrivate Get-ClcHostLayout @('clc-api')
        $flat=Get-FlatLayout 'clc-api'
        $sid='S-1-5-21-123-456-789-1001'
    }

    It 'keeps the canonical ID and distinguishes a flat root even without records' {
        $layout.root | Should -BeExactly "$data\clc\clc-api"
        $layout.config | Should -BeExactly "$data\clc\clc-api\Config\application.json"
        $flat.root | Should -BeExactly "$data\clc-clc-api"
        $null=[IO.Directory]::CreateDirectory("$data\clc-other")
        $null=[IO.Directory]::CreateDirectory("$data\clc\other")
        Invoke-TestPrivate Assert-ClcStandardLayout @($layout)
        Invoke-TestPrivate Assert-ClcProtectedPath @("$data\clc\clc-api\Inbox\publish.zip")
        foreach ($path in "$data\clc\publish.zip","$data\clc-clc-api\publish.zip") {
            { Invoke-TestPrivate Assert-ClcProtectedPath @($path) } | Should -Throw -ErrorId 'Clc.UnsafePath*'
        }
        $null=[IO.Directory]::CreateDirectory($flat.root)
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        $inputs=@{ApplicationId='clc-api';TargetId='clc-api-dev'}
        (Initialize-ClcDeploymentHost @inputs -Operation Preview).status | Should -Be Blocked
        { Initialize-ClcDeploymentHost @inputs -Operation Initialize } | Should -Throw -ErrorId 'Clc.ExistingResources*'
        { Initialize-ClcDeploymentHost @inputs -Operation Initialize -AdoptExisting } | Should -Throw -ErrorId 'Clc.ExistingResources*'
        $layout.root | Should -Not -Exist
    }

    It 'rejects persistent redirects to a sibling without traversing it' {
        $null=[IO.Directory]::CreateDirectory($layout.application)
        $null=[IO.Directory]::CreateDirectory($layout.deployment)
        $sibling=[IO.Directory]::CreateDirectory("$data\clc\example\Keys")
        $null=New-Item -ItemType Junction -Path $layout.keys -Target $sibling.FullName
        try { { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } | Should -Throw -ErrorId 'Clc.UnsafePath*' }
        finally { [IO.Directory]::Delete($layout.keys) }
    }

    It 'refuses a redirected or incorrectly cased shared parent' {
        $null=New-Item -ItemType Junction -Path $layout.parent -Target $TestDrive
        try { { Invoke-TestPrivate Assert-ClcStandardLayout @($layout) } | Should -Throw -ErrorId 'Clc.UnsafePath*' }
        finally { [IO.Directory]::Delete($layout.parent) }
        $null=[IO.Directory]::CreateDirectory("$data\CLC")
        { Invoke-TestPrivate Assert-ClcStandardLayout @($layout) } | Should -Throw -ErrorId 'Clc.UnsafePath*'
    }

    It 'adds only noninheriting metadata and traversal rights and retains unrelated grants, owner, deny and inheritance' {
        $sibling=[IO.Directory]::CreateDirectory("$data\clc\other").FullName
        Add-TestAccess $layout.parent $sid Delete Deny
        Add-TestAccess $layout.parent $sid Traverse
        $before=Get-Acl $layout.parent
        $other=(Get-Acl $sibling).Sddl
        & (Get-Module Clc.Deployment) { param($Path,$Sid) Set-ClcTraversal $Path $Sid -Shared } $layout.parent $sid
        $after=Get-Acl $layout.parent
        $after.Owner | Should -BeExactly $before.Owner
        $after.AreAccessRulesProtected | Should -Be $before.AreAccessRulesProtected
        (Get-Acl $sibling).Sddl | Should -BeExactly $other
        $rules=$after.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq $sid }
        ($rules | Where-Object AccessControlType -eq Deny).FileSystemRights | Should -Be Delete
        $allow=$rules | Where-Object AccessControlType -eq Allow
        $allow.InheritanceFlags | Should -Be None
        $allow.FileSystemRights | Should -Be ([Security.AccessControl.FileSystemRights]'Traverse, ReadAttributes, Synchronize')
        Add-TestAccess $layout.parent $sid Modify
        { Invoke-TestPrivate Set-ClcTraversal @($layout.parent,$sid) } | Should -Throw -ErrorId 'Clc.InsufficientAccess*'
    }
}

Describe 'Explicit migration with real NTFS and simulated IIS' {
    BeforeEach {
        $workspace=Join-Path $TestDrive ([guid]::NewGuid())
        New-TestPrivateDirectory $workspace
        $data=[IO.Directory]::CreateDirectory((Join-Path $workspace 'ProgramData')).FullName
        $sid='S-1-5-21-123-456-789-1001'
        Mock Get-ClcProgramDataRoot -ModuleName Clc.Deployment { $data }
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment { $sid }
        Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment {}
        $layout=Invoke-TestPrivate Get-ClcHostLayout @('probe')
        $flat=Get-FlatLayout probe
        $sibling=[IO.Directory]::CreateDirectory("$data\clc\other").FullName
        $other=(Get-Acl $sibling).Sddl
        $backup=Join-Path (Split-Path $data) 'backup'
        $inputs=@{ApplicationId='probe';TargetId='probe-dev';ExpectedRuntimeAccount='test';BackupRoot=$backup}
        $target=@{schemaVersion=3;recordKind='host';applicationId='probe';targetId='probe-dev';siteName='Custom';applicationPoolName='Pool'
            applicationRoot=$flat.application;siteId=42}
        $state=@{schemaVersion=2;recordKind='state';applicationId='probe';targetId='probe-dev';current=$null;pending=$null}
        $attempt=[guid]::NewGuid().ToString()
        $release=@{tag='v1.0.0-dev.1';repository='synthetic/probe';sourceCommit='a'*40;archiveSha256='b'*64}
        foreach ($name in 'Application\app.dll','Config\application.json','Keys\web\key.xml','Logs\Worker\worker.log',
            'Inbox\pending.zip','Extra\key.xml',"Deployment\attempt-$attempt\backup\data") {
            $path=Join-Path $flat.root $name
            $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            [IO.File]::WriteAllText($path,$name)
        }
        Write-TestJson $flat.hostRecord $target
        Write-TestJson $flat.state $state
        $runtime=@{siteState='Stopped';poolState='Stopped';workerCount=0;siteAutoStart=$false;poolAutoStart=$false}
        $directory=@{PhysicalPath=$flat.application;Path='/'}
        $site=@{Name='Custom';Id=42;Bindings=@();Applications=@{'/'=@{Path='/';ApplicationPoolName='Pool';VirtualDirectories=@{'/'=$directory}}}}
        $resources=@{site=$site;pool=@{Name='Pool';ProcessModel=@{IdentityType='SpecificUser';UserName='test'}}}
        $manager=[pscustomobject]@{Sites=@();fail=$false;commits=0}
        $manager | Add-Member ScriptMethod Dispose {}
        $manager | Add-Member ScriptMethod CommitChanges {
            $this.commits++
            if ($this.fail) { throw 'synthetic private IIS failure' }
        }
        Mock Open-ClcIis -ModuleName Clc.Deployment { $manager }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment { $resources }
        Mock Get-ClcIisState -ModuleName Clc.Deployment { $runtime }
    }

    It 'previews, moves, retries and rolls back the <Kind> installation' -ForEach @(@{Kind='initialized'},@{Kind='deployed'}) {
        if ($Kind -eq 'deployed') {
            $state.current=@{release=$release;attemptId=$attempt;backupAttemptId=$attempt;readyUtc='2026-01-01T00:00:00Z'
                workflow=@{path='.github/workflows/build.yml';runId=1;runAttempt=2};toolkit='prior';environment='Staging'}
            Write-TestJson $flat.state $state
            [IO.File]::WriteAllBytes($flat.lock,@())
        } else { $resources.pool.ProcessModel.IdentityType='ApplicationPoolIdentity' }
        & "$([Environment]::SystemDirectory)\robocopy.exe" $flat.root $backup /E /COPY:DAT /DCOPY:DAT /XJ /SL /R:0 /W:0 /NFL /NDL /NP | Out-Null
        $LASTEXITCODE | Should -Be 1
        $before=Get-TestTreeHashes $flat.root
        $previous=(Get-Acl $flat.root).AreAccessRulesProtected
        $acl=(Get-Acl $flat.keys).Sddl
        $parent=(Get-Acl $layout.parent).Sddl
        $preview=& $move @inputs -Operation Preview
        $preview.deployed | Should -Be ($Kind -eq 'deployed')
        (Get-TestTreeHashes $flat.root) | Should -BeExactly $before
        (Get-Acl $layout.parent).Sddl | Should -BeExactly $parent
        $manager.commits | Should -Be 0
        { & $move @inputs -Operation Apply } | Should -Throw -ErrorId 'Clc.InvalidContract*'
        (& $move @inputs -Operation Apply -MaintenanceConfirmed).status | Should -Be Migrated
        $flat.root | Should -Not -Exist
        $directory.PhysicalPath | Should -BeExactly $layout.application
        (Get-Acl $layout.root).AreAccessRulesProtected | Should -Be $previous
        (Get-Acl $layout.keys).Sddl | Should -BeExactly $acl
        (Get-Acl $sibling).Sddl | Should -BeExactly $other
        (Invoke-TestPrivate Read-ClcTarget @($layout,'probe','probe-dev')).siteId | Should -Be 42
        foreach ($file in Get-ChildItem $backup -Recurse -File | Where-Object Name -ne 'host.json') {
            (Get-FileHash (Join-Path $layout.root ([IO.Path]::GetRelativePath($backup,$file.FullName)))).Hash | Should -BeExactly (Get-FileHash $file).Hash
        }
        (& $move @inputs -Operation Apply -MaintenanceConfirmed).status | Should -Be AlreadyComplete
        $manager.commits | Should -Be 1
        [IO.File]::WriteAllText($layout.config,'new settings')
        { & $move @inputs -Operation Apply -MaintenanceConfirmed -Rollback } | Should -Throw -ErrorId 'Clc.BackupInvalid*'
        [IO.File]::WriteAllText($layout.config,'Config\application.json')
        (& $move @inputs -Operation Apply -MaintenanceConfirmed -Rollback).status | Should -Be RolledBack
        $directory.PhysicalPath | Should -BeExactly $flat.application
        (Get-FileHash $flat.hostRecord).Hash | Should -BeExactly (Get-FileHash "$backup\Deployment\host.json").Hash
        (Get-TestTreeHashes $backup) | Should -BeExactly $before
        $layout.root | Should -Not -Exist
    }

    It 'rejects <Case> before parking the host' -ForEach @('readonly','busy','worker','conflict','identity','pending','backup','link','overlap','hardlink','unsafe access' | ForEach-Object { @{Case=$_} }) {
        if ($Case -eq 'pending') {
            $state.pending=@{attemptId=$attempt;release=$release;startedUtc='2026-01-01T00:00:00Z';backupSha256=$null
                previousIis=@{siteState='Stopped';poolState='Stopped';siteAutoStart=$false;poolAutoStart=$false}}
            Write-TestJson $flat.state $state
        }
        Copy-Item $flat.root $backup -Recurse
        $lock=$null
        $codes=@{readonly='InsufficientAccess';busy='DeploymentLocked';worker='IisStateUnknown';conflict='ExistingResources';identity='IisConflict'
            pending='InvalidState';backup='BackupInvalid';link='UnsafePath';hardlink='UnsafePath';overlap='IisConflict';'unsafe access'='InsufficientAccess'}
        switch ($Case) {
            readonly { [IO.File]::SetAttributes($flat.hostRecord,'ReadOnly') }
            busy { $lock=Invoke-TestPrivate Open-ClcDeploymentLock @($flat) }
            worker { $runtime.workerCount=1 }
            conflict { $null=[IO.Directory]::CreateDirectory($layout.root) }
            identity { $site.Id=43 }
            backup { [IO.File]::WriteAllText("$backup\Config\application.json",'different') }
            link { $null=New-Item -ItemType Junction -Path "$($flat.root)\alias" -Target $sibling }
            hardlink { $null=New-Item -ItemType HardLink -Path "$sibling\other" -Target $flat.config }
            'unsafe access' { Add-TestAccess $flat.deployment $sid Read }
            overlap { $manager.Sites=@(@{Name='other';Applications=@(@{ApplicationPoolName='other';Path='/';VirtualDirectories=@(@{PhysicalPath=$layout.keys;Path='/'})})}) }
        }
        try {
            { & $move @inputs -Operation Preview } | Should -Throw -ErrorId "Clc.$($codes[$Case])*"
            { & $move @inputs -Operation Apply -MaintenanceConfirmed } | Should -Throw -ErrorId "Clc.$($codes[$Case])*"
            $flat.hostRecord | Should -Exist
            $manager.commits | Should -Be 0
            $directory.PhysicalPath | Should -BeExactly $flat.application
        } finally {
            if ($Case -eq 'readonly' -and [IO.File]::Exists($flat.hostRecord)) { [IO.File]::SetAttributes($flat.hostRecord,'Normal') }
            if ($lock) { $lock.Dispose() }
            if ($Case -eq 'link') { [IO.Directory]::Delete("$($flat.root)\alias") }
        }
    }

    It 'supports recovery at <Stage>' -ForEach @(@{Stage='parked'},@{Stage='moved'},@{Stage='committed'}) {
        Copy-Item $flat.root $backup -Recurse
        $stream=$null
        if ($Stage -eq 'parked') { $stream=[IO.File]::OpenRead($flat.config) }
        if ($Stage -eq 'moved') { Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment -ParameterFilter { $Path.StartsWith($layout.deployment) } { throw 'simulated interruption' } }
        if ($Stage -eq 'committed') { $manager.fail=$true }
        try { { & $move @inputs -Operation Apply -MaintenanceConfirmed } | Should -Throw -ErrorId 'Clc.MigrationFailed*' }
        finally { if ($stream) { $stream.Dispose() } }
        $flat.hostRecord | Should -Not -Exist
        $layout.hostRecord | Should -Not -Exist
        (& $move @inputs -Operation Preview).interrupted | Should -BeTrue
        $manager.fail=$false
        if ($Stage -eq 'committed') {
            $directory.PhysicalPath | Should -BeExactly $layout.application
            $parked=Get-ChildItem $layout.deployment -Filter '*.pending'
            [IO.File]::WriteAllText($parked.FullName,'torn host write')
        }
        if ($Stage -eq 'moved') {
            Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment -ParameterFilter { $Path.StartsWith($layout.deployment) } {}
            (& $move @inputs -Operation Apply -MaintenanceConfirmed -Rollback).status | Should -Be RolledBack
            $flat.hostRecord | Should -Exist
        } else {
            (& $move @inputs -Operation Apply -MaintenanceConfirmed).status | Should -Be Migrated
            $layout.hostRecord | Should -Exist
        }
    }
}
