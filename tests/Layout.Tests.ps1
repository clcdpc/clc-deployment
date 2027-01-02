BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    $move="$PSScriptRoot/../tools/Move-ClcDeploymentLayout.ps1"
    function Get-FlatLayout($Id) { & (Get-Module Clc.Deployment) { param($Id) Get-ClcHostLayout $Id -Flat } $Id }
    function New-TestSharedParent($Data) {
        $acl=Get-Acl $Data
        foreach ($grant in @(
            @('S-1-3-0','FullControl','ObjectInherit, ContainerInherit','InheritOnly'),
            @('S-1-5-32-545','ReadAndExecute','ObjectInherit, ContainerInherit','None'),
            @('S-1-5-32-545','Write','ContainerInherit','None')
        )) {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($grant[0]),$grant[1],$grant[2],$grant[3],'Allow'))
        }
        Set-Acl $Data $acl
        $parent=[IO.Directory]::CreateDirectory("$Data\clc-apps")
        if (Invoke-TestPrivate Test-ClcAdministratorToken) {
            $owner=Get-Acl $parent.FullName
            $owner.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
            Set-Acl $parent.FullName $owner
        }
        foreach ($name in 'one','two','three') {
            $child=[IO.Directory]::CreateDirectory("$parent\$name")
            [IO.File]::WriteAllText("$child\keep.txt",$name)
        }
    }
    function Get-TestSecurity($Path) {
        $owner=(Get-Acl $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value
        return $owner+[Clc.Deployment.NativeStorage]::ReadDirectoryDacl($Path).GetSddlForm('Access')
    }
    function Assert-TestAddition($Path,$Before,$Sid,$Rights) {
        # Compare the raw entries. Get-Acl alone coalesces separate allows for the same SID.
        $after=[Clc.Deployment.NativeStorage]::ReadDirectoryDacl($Path)
        $acl=$after.DiscretionaryAcl
        $added=@(for ($i=0; $i -lt $acl.Count; $i++) {
            if ($acl[$i].SecurityIdentifier.Value -eq $Sid -and $acl[$i].AceType -eq 'AccessAllowed' -and
                $acl[$i].AceFlags -eq 'None' -and $acl[$i].AccessMask -eq [int][Security.AccessControl.FileSystemRights]$Rights) { $i }
        })
        $added.Count | Should -Be 1
        $acl.RemoveAce($added[0])
        $owner=(Get-Acl $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value
        ($owner+$after.GetSddlForm('Access')) | Should -BeExactly $Before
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
        $layout.root | Should -BeExactly "$data\clc-apps\clc-api"
        $layout.config | Should -BeExactly "$data\clc-apps\clc-api\Config\application.json"
        $flat.root | Should -BeExactly "$data\clc-clc-api"
        $null=[IO.Directory]::CreateDirectory("$data\clc-other")
        $null=[IO.Directory]::CreateDirectory("$data\clc-apps\other")
        Invoke-TestPrivate Assert-ClcStandardLayout @($layout)
        Invoke-TestPrivate Assert-ClcProtectedPath @("$data\clc-apps\clc-api\Inbox\publish.zip")
        foreach ($path in "$data\clc\clc-api\publish.zip","$data\CLC-APPS\clc-api\publish.zip",
            "$data\clc-apps\Bad\publish.zip","$data\clc-apps\publish.zip","$data\clc-clc-api\publish.zip") {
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

    It 'resolves literal ID <_> under the dedicated parent without provisioning' -ForEach @(
        'carousels','kanbanize-jitbit-connector','link-shortener','sms-renewal','overdrive-weeder','clc-api','patron-registration','apps'
    ) {
        $tree=Invoke-TestPrivate Get-ClcHostLayout @($_)
        $tree.root | Should -BeExactly "$data\clc-apps\$_"
        Invoke-TestPrivate Assert-ClcStandardLayout @($tree)
        $tree.parent | Should -Not -Exist
    }

    It 'allows apps and deployment as nested IDs but never moves the parent into or out of itself' {
        foreach ($id in 'deployment','apps') {
            $tree=Invoke-TestPrivate Get-ClcHostLayout @($id)
            $null=[IO.Directory]::CreateDirectory($tree.deployment)
            Write-TestJson $tree.hostRecord @{applicationId=$id}
            Invoke-TestPrivate Assert-ClcStandardLayout @($tree)
        }
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        $inputs=@{ApplicationId='apps';TargetId='apps-dev';ExpectedRuntimeAccount='test';BackupRoot="$workspace\backup"}
        $before=Get-TestTreeHashes $layout.parent
        foreach ($reverse in $false,$true) {
            { & $move @inputs -Operation Preview -Rollback:$reverse } | Should -Throw -ErrorId 'Clc.ExistingResources*'
            { & $move @inputs -Operation Apply -Rollback:$reverse -MaintenanceConfirmed } | Should -Throw -ErrorId 'Clc.ExistingResources*'
        }
        (Get-TestTreeHashes $layout.parent) | Should -BeExactly $before
    }

    It 'rejects an incomplete flat apps scaffold even before the first host record' {
        $null=[IO.Directory]::CreateDirectory("$data\clc-apps\Application")
        $null=[IO.Directory]::CreateDirectory("$data\clc-apps\Deployment")
        { Invoke-TestPrivate Assert-ClcStandardLayout @($layout) } | Should -Throw -ErrorId 'Clc.ExistingResources*'
        $layout.root | Should -Not -Exist
    }

    It 'rejects flat apps evidence <_> before setup, packaging or migrating another ID' -ForEach @('host.json','state.json','deployment.lock') {
        $records=[IO.Directory]::CreateDirectory("$data\clc-apps\Deployment")
        [IO.File]::WriteAllText("$records\$_",'preserve')
        $before=Get-TestTreeHashes $layout.parent
        $security=Get-TestSecurity $layout.parent
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        foreach ($id in 'apps','clc-api') {
            $inputs=@{ApplicationId=$id;TargetId="$id-dev"}
            (Initialize-ClcDeploymentHost @inputs -Operation Preview).status | Should -Be Blocked
            { Initialize-ClcDeploymentHost @inputs -Operation Initialize } | Should -Throw -ErrorId 'Clc.ExistingResources*'
            { Invoke-TestPrivate Assert-ClcProtectedPath @("$data\clc-apps\$id\out.zip") } | Should -Throw -ErrorId 'Clc.ExistingResources*'
            "$data\clc-apps\$id" | Should -Not -Exist
        }
        $inputs=@{ApplicationId='clc-api';TargetId='clc-api-dev';ExpectedRuntimeAccount='test';BackupRoot="$workspace\backup"}
        { & $move @inputs -Operation Apply -MaintenanceConfirmed } | Should -Throw -ErrorId 'Clc.ExistingResources*' -ExpectedMessage '*flat*apps*'
        (Get-TestTreeHashes $layout.parent) | Should -BeExactly $before
        (Get-TestSecurity $layout.parent) | Should -BeExactly $security
    }

    It 'rejects persistent redirects to a sibling without traversing it' {
        $null=[IO.Directory]::CreateDirectory($layout.application)
        $null=[IO.Directory]::CreateDirectory($layout.deployment)
        $sibling=[IO.Directory]::CreateDirectory("$data\clc-apps\example\Keys")
        $null=New-Item -ItemType Junction -Path $layout.keys -Target $sibling.FullName
        try { { Invoke-TestPrivate Assert-ClcPersistentIsolation @($layout) } | Should -Throw -ErrorId 'Clc.UnsafePath*' }
        finally { [IO.Directory]::Delete($layout.keys) }
    }

    It 'refuses a redirected or incorrectly cased shared parent' {
        $null=New-Item -ItemType Junction -Path $layout.parent -Target $TestDrive
        try { { Invoke-TestPrivate Assert-ClcStandardLayout @($layout) } | Should -Throw -ErrorId 'Clc.UnsafePath*' }
        finally { [IO.Directory]::Delete($layout.parent) }
        $null=[IO.Directory]::CreateDirectory("$data\CLC-APPS")
        { Invoke-TestPrivate Assert-ClcStandardLayout @($layout) } | Should -Throw -ErrorId 'Clc.UnsafePath*'
    }

    It 'adds only noninheriting metadata and traversal rights and retains unrelated grants, owner, deny and inheritance' {
        $sibling=[IO.Directory]::CreateDirectory("$data\clc-apps\other").FullName
        Add-TestAccess $layout.parent $sid Delete Deny
        Add-TestAccess $layout.parent $sid Traverse
        $before=Get-TestSecurity $layout.parent
        $other=(Get-Acl $sibling).Sddl
        Invoke-TestPrivate Set-ClcTraversal @($layout.parent,$sid)
        $after=Get-Acl $layout.parent
        Assert-TestAddition $layout.parent $before $sid ReadAttributes
        (Get-Acl $sibling).Sddl | Should -BeExactly $other
        $rules=$after.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq $sid }
        ($rules | Where-Object AccessControlType -eq Deny).FileSystemRights | Should -Be Delete
        $allow=$rules | Where-Object AccessControlType -eq Allow
        $allow.InheritanceFlags | Should -Be None
        $allow.FileSystemRights | Should -Be ([Security.AccessControl.FileSystemRights]'Traverse, ReadAttributes, Synchronize')
        Add-TestAccess $layout.parent $sid Modify
        $broader=(Get-Acl $layout.parent).Sddl
        Invoke-TestPrivate Set-ClcTraversal @($layout.parent,$sid)
        (Get-Acl $layout.parent).Sddl | Should -BeExactly $broader
    }

    It 'respects a traversal deny while adding only missing metadata access' {
        New-TestPrivateDirectory $layout.parent
        Add-TestAccess $layout.parent $sid Traverse Deny
        $before=Get-TestSecurity $layout.parent
        Invoke-TestPrivate Set-ClcTraversal @($layout.parent,$sid)
        Assert-TestAddition $layout.parent $before $sid ReadAttributes
        $after=Get-Acl $layout.parent
        $rules=$after.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq $sid }
        ($rules | Where-Object AccessControlType -eq Deny).FileSystemRights | Should -Be Traverse
        ($rules | Where-Object AccessControlType -eq Allow).FileSystemRights | Should -Be ReadAttributes
        Invoke-TestPrivate Set-ClcTraversal @($layout.parent,$sid)
        (Get-Acl $layout.parent).Sddl | Should -BeExactly $after.Sddl
    }

    It 'does not request a DACL write for existing inherited grants and leaves inherited denies to the administrator' {
        $acl=Get-Acl $data
        $worker=[Security.Principal.SecurityIdentifier]::new($sid)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($worker,'Traverse','ContainerInherit','None','Allow'))
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($worker,'ReadAttributes','ContainerInherit','None','Deny'))
        Set-Acl $data $acl
        $null=[IO.Directory]::CreateDirectory($layout.parent)
        # OWNER RIGHTS also denies the owner's implicit WRITE_DAC.
        Add-TestAccess $layout.parent 'S-1-3-4' ChangePermissions Deny
        $before=Get-TestSecurity $layout.parent
        Invoke-TestPrivate Set-ClcTraversal @($layout.parent,$sid)
        (Get-TestSecurity $layout.parent) | Should -BeExactly $before
        { Invoke-TestPrivate Set-ClcTraversal @($layout.parent,'S-1-5-21-123-456-789-1002') } |
            Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*directory-only traversal*'$($layout.parent)'*"
        (Get-TestSecurity $layout.parent) | Should -BeExactly $before
    }

    It 'commissions clc-api beside the original api and migrates an undeployed flat target with three unrelated children' {
        New-TestSharedParent $data
        # Establish inherited and explicit rules before capturing any child baseline.
        $unrelated=[IO.Directory]::CreateDirectory("$data\CLC\clc-api\Config")
        [IO.File]::WriteAllText("$unrelated\application.json",'unrelated')
        $null=[IO.Directory]::CreateDirectory("$data\CLC\carousels")
        Add-TestAccess "$data\CLC" $sid Read
        Add-TestAccess "$data\CLC" $sid Delete Deny
        $originalFiles=Get-TestTreeHashes "$data\CLC"
        $originalSecurity=@{}
        foreach ($item in @(Get-Item "$data\CLC") + @(Get-ChildItem "$data\CLC" -Recurse)) {
            $originalSecurity[$item.FullName]=(Get-Acl $item.FullName).Sddl
        }
        $parent=Get-Acl $layout.parent
        $parent.AreAccessRulesProtected | Should -BeFalse
        $inherited=$parent.GetAccessRules($false,$true,[Security.Principal.SecurityIdentifier])
        foreach ($principal in 'S-1-5-18','S-1-5-32-544','S-1-3-0','S-1-5-32-545') {
            $inherited.IdentityReference.Value | Should -Contain $principal
        }
        ($inherited | Where-Object { $_.IdentityReference.Value -eq 'S-1-3-0' }).PropagationFlags | Should -Be InheritOnly
        $users=$inherited | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' }
        $users.FileSystemRights -join ',' | Should -Match 'Write'
        $users.FileSystemRights -join ',' | Should -Match 'ReadAndExecute'
        $elevated=Invoke-TestPrivate Test-ClcAdministratorToken
        if ($elevated) {
            $parent.GetOwner([Security.Principal.SecurityIdentifier]).Value | Should -Be 'S-1-5-32-544'
        } else {
            # Only an elevated runner can create the new Administrators-owned scaffold.
            Mock New-ClcHostDirectory -ModuleName Clc.Deployment { New-TestPrivateDirectory $Path }
        }
        $saved=@{}
        foreach ($item in Get-ChildItem $layout.parent -Recurse) { $saved[$item.FullName]=(Get-Acl $item.FullName).Sddl }
        $saved.Count | Should -Be 6
        $sites=@{}
        $records=@{}
        foreach ($id in 'kanbanize-jitbit-connector','carousels','overdrive-weeder','sms-renewal','patron-registration','link-shortener','api','clc-api') {
            $tree=if ($id -eq 'clc-api') { $layout } else { Get-FlatLayout $id }
            $siteId=1+$sites.Count
            $app=@{ApplicationPoolName=$id;VirtualDirectories=@{'/'=@{PhysicalPath=$tree.application}}}
            $sites[$id]=@{site=@{Name=$id;Id=$siteId;Bindings=@();Applications=@{'/'=$app}}
                pool=@{Name=$id;ProcessModel=@{IdentityType='ApplicationPoolIdentity';manualGroupMembership=$false;logonType='LogonBatch'}}}
            if ($id -eq 'clc-api') { continue }
            foreach ($name in 'Application','Config','Keys','Logs','Deployment','Inbox') {
                $null=[IO.Directory]::CreateDirectory((Join-Path $tree.root $name))
            }
            Add-TestAccess $tree.root $sid Traverse
            Write-TestJson $tree.hostRecord @{schemaVersion=3;recordKind='host';applicationId=$id;targetId="$id-dev"
                siteName=$id;applicationPoolName=$id;applicationRoot=$tree.application;siteId=$siteId}
            Write-TestJson $tree.state @{schemaVersion=2;recordKind='state';applicationId=$id;targetId="$id-dev";current=$null;pending=$null}
            $records[$tree.root]=Get-TestTreeHashes $tree.root
        }
        $manager=[pscustomobject]@{Sites=@();commits=0}
        $manager | Add-Member ScriptMethod GetApplicationHostConfiguration { $this }
        $manager | Add-Member ScriptMethod GetLocationPaths { @() }
        $manager | Add-Member ScriptMethod CommitChanges { $this.commits++ }
        $manager | Add-Member ScriptMethod Dispose {}
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment {}
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment { $sid }
        Mock Open-ClcIis -ModuleName Clc.Deployment { $manager }
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { 'fixture' }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment {
            if ($Target.siteName -eq 'clc-api' -and !$manager.commits) { return @{site=$null;pool=$null} }
            $sites[$Target.siteName]
        }
        Mock Add-ClcIisResources -ModuleName Clc.Deployment { $sites[$Target.siteName] }
        Mock Set-ClcIisCommissioning -ModuleName Clc.Deployment {}
        Mock Assert-ClcIisCommissioning -ModuleName Clc.Deployment {}
        Mock Get-ClcIisState -ModuleName Clc.Deployment {
            @{siteState='Unavailable';poolState='Stopped';workerCount=0;siteAutoStart=$false;poolAutoStart=$false}
        }
        $inputs=@{ApplicationId='clc-api';TargetId='clc-api-dev';ExpectedRuntimeAccount='test'}
        $before=Get-TestSecurity $layout.parent
        $preview=Initialize-ClcDeploymentHost @inputs -Operation Preview
        $preview.status | Should -Be Preview -Because ($preview.findings | ConvertTo-Json)
        (Get-TestSecurity $layout.parent) | Should -BeExactly $before
        $layout.root | Should -Not -Exist
        $manager.commits | Should -Be 0
        (Initialize-ClcDeploymentHost @inputs -Operation Initialize).status | Should -Be InitializedNeedsConfiguration
        Assert-TestAddition $layout.parent $before $sid 'Traverse, ReadAttributes'
        $provisioned=Get-TestSecurity $layout.parent
        (Initialize-ClcDeploymentHost @inputs -Operation Initialize).status | Should -Be AlreadyInitialized
        (Invoke-TestPrivate Read-ClcTarget @($layout,'clc-api','clc-api-dev')).applicationRoot | Should -BeExactly $layout.application
        $manager.commits | Should -Be 1

        $old=Get-FlatLayout carousels
        $new=Invoke-TestPrivate Get-ClcHostLayout @('carousels')
        $original=Get-TestSecurity $old.root
        $migration=@{ApplicationId='carousels';TargetId='carousels-dev';ExpectedRuntimeAccount='test';BackupRoot="$workspace\backup"}
        Copy-Item $old.root $migration.BackupRoot -Recurse
        (& $move @migration -Operation Preview).deployed | Should -BeFalse
        (Get-TestTreeHashes $old.root) | Should -BeExactly $records[$old.root]
        (& $move @migration -Operation Apply -MaintenanceConfirmed).status | Should -Be Migrated
        Assert-TestAddition $new.root $original $sid ReadAttributes
        $migrated=Get-TestSecurity $new.root
        (& $move @migration -Operation Apply -MaintenanceConfirmed -Rollback).status | Should -Be RolledBack
        (Get-TestSecurity $old.root) | Should -BeExactly $migrated
        (& $move @migration -Operation Apply -MaintenanceConfirmed).status | Should -Be Migrated
        (Get-TestSecurity $new.root) | Should -BeExactly $migrated
        (Get-TestSecurity $layout.parent) | Should -BeExactly $provisioned
        (Get-TestTreeHashes "$data\CLC") | Should -BeExactly $originalFiles
        foreach ($path in $originalSecurity.Keys) { (Get-Acl $path).Sddl | Should -BeExactly $originalSecurity[$path] }
        $records.Remove($old.root)
        foreach ($path in $records.Keys) { (Get-TestTreeHashes $path) | Should -BeExactly $records[$path] }
        foreach ($path in $saved.Keys) { (Get-Acl $path).Sddl | Should -BeExactly $saved[$path] }
        foreach ($name in 'one','two','three') { [IO.File]::ReadAllText("$($layout.parent)\$name\keep.txt") | Should -BeExactly $name }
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
        New-TestSharedParent $data
        $sibling="$data\clc-apps\one"
        $other=(Get-Acl $sibling).Sddl
        $backup=Join-Path (Split-Path $data) 'backup'
        $inputs=@{ApplicationId='probe';TargetId='probe-dev';ExpectedRuntimeAccount='test';BackupRoot=$backup}
        $target=@{schemaVersion=3;recordKind='host';applicationId='probe';targetId='probe-dev';siteName='Custom';applicationPoolName='Pool'
            applicationRoot=$flat.application;siteId=42}
        $state=@{schemaVersion=2;recordKind='state';applicationId='probe';targetId='probe-dev';current=$null;pending=$null}
        $attempt=[guid]::NewGuid().ToString()
        $release=@{tag='v1.0.0-dev.1';repository='synthetic/probe';sourceCommit='a'*40;archiveSha256='b'*64}
        foreach ($name in 'Application\app.dll','Config\application.json','Keys\web\key.xml','Logs\Worker\worker.log',
            'Inbox\pending.zip','Worker\worker.dll','Extra\key.xml',"Deployment\attempt-$attempt\backup\data") {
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
        Add-TestAccess $layout.parent 'S-1-5-21-123-456-789-1002' Modify
        Add-TestAccess $flat.deployment $sid Read
        Add-TestAccess $flat.inbox $sid Modify
        Add-TestAccess $flat.root $sid Delete Deny
        if ($Kind -eq 'deployed') {
            if (Invoke-TestPrivate Test-ClcAdministratorToken) {
                # On disposable elevated NTFS, exercise a pre-existing service owner.
                & "$([Environment]::SystemDirectory)\icacls.exe" $layout.parent /setowner '*S-1-5-19' | Out-Null
                $LASTEXITCODE | Should -Be 0
                (Get-Acl $layout.parent).GetOwner([Security.Principal.SecurityIdentifier]).Value | Should -Be 'S-1-5-19'
            }
            Add-TestAccess $flat.root $sid Modify
            $state.current=@{release=$release;attemptId=$attempt;backupAttemptId=$attempt;readyUtc='2026-01-01T00:00:00Z'
                workflow=@{path='.github/workflows/build.yml';runId=1;runAttempt=2};toolkit='prior';environment='Staging'}
            Write-TestJson $flat.state $state
            [IO.File]::WriteAllBytes($flat.lock,@())
        } else { $resources.pool.ProcessModel.IdentityType='ApplicationPoolIdentity' }
        & "$([Environment]::SystemDirectory)\robocopy.exe" $flat.root $backup /E /COPY:DAT /DCOPY:DAT /XJ /SL /R:0 /W:0 /NFL /NDL /NP | Out-Null
        $LASTEXITCODE | Should -Be 1
        Add-TestAccess $backup $sid Read
        Add-TestAccess $backup 'S-1-5-32-545' ReadAndExecute
        $backupSecurity=Get-TestSecurity $backup
        $preserved=@{}
        foreach ($path in $flat.deployment,$flat.inbox,$flat.keys,$flat.hostRecord,$flat.state) {
            $preserved[[IO.Path]::GetRelativePath($flat.root,$path)]=(Get-Acl $path).Sddl
        }
        $before=Get-TestTreeHashes $flat.root
        $previous=Get-TestSecurity $flat.root
        $parent=Get-TestSecurity $layout.parent
        $preview=& $move @inputs -Operation Preview
        $preview.deployed | Should -Be ($Kind -eq 'deployed')
        (Get-TestTreeHashes $flat.root) | Should -BeExactly $before
        (Get-TestSecurity $layout.parent) | Should -BeExactly $parent
        (Get-TestSecurity $flat.root) | Should -BeExactly $previous
        $manager.commits | Should -Be 0
        { & $move @inputs -Operation Apply } | Should -Throw -ErrorId 'Clc.InvalidContract*'
        (& $move @inputs -Operation Apply -MaintenanceConfirmed).status | Should -Be Migrated
        $flat.root | Should -Not -Exist
        $directory.PhysicalPath | Should -BeExactly $layout.application
        Assert-TestAddition $layout.parent $parent $sid 'Traverse, ReadAttributes'
        $migrated=Get-TestSecurity $layout.root
        if ($Kind -eq 'deployed') { $migrated | Should -BeExactly $previous }
        else { Assert-TestAddition $layout.root $previous $sid 'Traverse, ReadAttributes' }
        foreach ($name in $preserved.psbase.Keys) { (Get-Acl (Join-Path $layout.root $name)).Sddl | Should -BeExactly $preserved[$name] }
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
        (Get-TestSecurity $backup) | Should -BeExactly $backupSecurity
        (Get-TestSecurity $flat.root) | Should -BeExactly $migrated
        foreach ($name in $preserved.psbase.Keys) { (Get-Acl (Join-Path $flat.root $name)).Sddl | Should -BeExactly $preserved[$name] }
        $layout.root | Should -Not -Exist
    }

    It 'rejects <Case> before parking the host' -ForEach @('readonly','busy','worker','conflict','identity','pending','backup','link','overlap','hardlink','unexpected path','inbox file' | ForEach-Object { @{Case=$_} }) {
        if ($Case -eq 'pending') {
            $state.pending=@{attemptId=$attempt;release=$release;startedUtc='2026-01-01T00:00:00Z';backupSha256=$null
                previousIis=@{siteState='Stopped';poolState='Stopped';siteAutoStart=$false;poolAutoStart=$false}}
            Write-TestJson $flat.state $state
        }
        Copy-Item $flat.root $backup -Recurse
        $lock=$null
        $codes=@{readonly='InsufficientAccess';busy='DeploymentLocked';worker='IisStateUnknown';conflict='ExistingResources';identity='IisConflict'
            pending='InvalidState';backup='BackupInvalid';link='UnsafePath';hardlink='UnsafePath';overlap='IisConflict';'unexpected path'='IisConflict';'inbox file'='UnsafePath'}
        switch ($Case) {
            readonly { [IO.File]::SetAttributes($flat.hostRecord,'ReadOnly') }
            busy { $lock=Invoke-TestPrivate Open-ClcDeploymentLock @($flat) }
            worker { $runtime.workerCount=1 }
            conflict { $null=[IO.Directory]::CreateDirectory($layout.root) }
            identity { $site.Id=43 }
            backup { [IO.File]::WriteAllText("$backup\Config\application.json",'different') }
            link { $null=New-Item -ItemType Junction -Path "$($flat.root)\alias" -Target $sibling }
            hardlink { $null=New-Item -ItemType HardLink -Path "$sibling\other" -Target $flat.config }
            'unexpected path' { $directory.PhysicalPath=$sibling }
            'inbox file' {
                [IO.Directory]::Move($flat.inbox,"$($flat.inbox).saved")
                [IO.File]::WriteAllText($flat.inbox,'unexpected')
            }
            overlap { $manager.Sites=@(@{Name='other';Applications=@(@{ApplicationPoolName='other';Path='/';VirtualDirectories=@(@{PhysicalPath=$layout.keys;Path='/'})})}) }
        }
        $originalPath=$directory.PhysicalPath
        try {
            { & $move @inputs -Operation Preview } | Should -Throw -ErrorId "Clc.$($codes[$Case])*"
            { & $move @inputs -Operation Apply -MaintenanceConfirmed } | Should -Throw -ErrorId "Clc.$($codes[$Case])*"
            $flat.hostRecord | Should -Exist
            $manager.commits | Should -Be 0
            $directory.PhysicalPath | Should -BeExactly $originalPath
        } finally {
            if ($Case -eq 'readonly' -and [IO.File]::Exists($flat.hostRecord)) { [IO.File]::SetAttributes($flat.hostRecord,'Normal') }
            if ($lock) { $lock.Dispose() }
            if ($Case -eq 'link') { [IO.Directory]::Delete("$($flat.root)\alias") }
        }
    }

    It 'supports recovery at <Stage>' -ForEach @(@{Stage='parked'},@{Stage='moved'},@{Stage='committed'}) {
        Copy-Item $flat.root $backup -Recurse
        $parent=Get-TestSecurity $layout.parent
        $root=Get-TestSecurity $flat.root
        $stream=$null
        if ($Stage -eq 'parked') { $stream=[IO.File]::OpenRead($flat.config) }
        if ($Stage -eq 'moved') { Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment -ParameterFilter { $Path.StartsWith($layout.deployment) } { throw 'simulated interruption' } }
        if ($Stage -eq 'committed') { $manager.fail=$true }
        try { { & $move @inputs -Operation Apply -MaintenanceConfirmed } | Should -Throw -ErrorId 'Clc.MigrationFailed*' }
        finally { if ($stream) { $stream.Dispose() } }
        $flat.hostRecord | Should -Not -Exist
        $layout.hostRecord | Should -Not -Exist
        $current=if ($Stage -eq 'parked') { $flat } else { $layout }
        Assert-TestAddition $layout.parent $parent $sid 'Traverse, ReadAttributes'
        Assert-TestAddition $current.root $root $sid 'Traverse, ReadAttributes'
        $parent=Get-TestSecurity $layout.parent
        $root=Get-TestSecurity $current.root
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
            (Get-TestSecurity $flat.root) | Should -BeExactly $root
        } else {
            (& $move @inputs -Operation Apply -MaintenanceConfirmed).status | Should -Be Migrated
            $layout.hostRecord | Should -Exist
            (Get-TestSecurity $layout.root) | Should -BeExactly $root
        }
        (Get-TestSecurity $layout.parent) | Should -BeExactly $parent
    }
}
