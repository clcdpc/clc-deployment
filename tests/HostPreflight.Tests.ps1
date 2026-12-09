BeforeAll { . "$PSScriptRoot/Support.ps1" }

Describe 'Sanitized host preflight findings' {
    BeforeEach { Mock Assert-ClcPlatform -ModuleName Clc.Deployment {} }

    It 'distinguishes a missing IIS assembly from failing native validation' -ForEach @(
        @{ Exists=$false; Message='*assembly is missing*' }
        @{ Exists=$true; Message='*validate the native IIS management assembly*Reparse points*' }
    ) {
        Mock Assert-ClcInitializationAccess -ModuleName Clc.Deployment {}
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment { $false }
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment -ParameterFilter { $Path -like '*\Microsoft.Web.Administration.dll' } { $Exists }
        Mock Get-ClcPathObservation -ModuleName Clc.Deployment {
            & (Get-Module Clc.Deployment) { Stop-ClcError Clc.UnsafePath 'Reparse points are not allowed in the path.' }
        }
        $result=Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev
        $result.status | Should -BeExactly 'Blocked'
        $result.findings[0].code | Should -BeExactly 'Clc.IisUnavailable'
        $result.findings[0].message | Should -BeLike $Message
    }

    It 'does not surface raw exception details from an IIS assembly observation' {
        Mock Assert-ClcInitializationAccess -ModuleName Clc.Deployment {}
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment { $false }
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment -ParameterFilter { $Path -like '*\Microsoft.Web.Administration.dll' } { $true }
        Mock Get-ClcPathObservation -ModuleName Clc.Deployment { throw [IO.IOException]::new('private exception sentinel') }
        $result=Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev
        $result.findings[0].code | Should -BeExactly 'Clc.IisUnavailable'
        $result.findings[0].message | Should -BeLike '*validate the native IIS management assembly*read access*'
        ($result | ConvertTo-Json -Depth 5) | Should -Not -Match 'private exception sentinel'
    }

    It 'reports a sanitized native I/O finding for a missing IIS configuration file' {
        $finding = & (Get-Module Clc.Deployment) {
            param($Path)
            try { Assert-ClcStoragePath $Path -Policy TrustedSystemDependency -Resource 'IIS configuration file' }
            catch { Get-ClcSafeFinding $_ }
        } (Join-Path $TestDrive 'private-config-sentinel.config')
        $finding.code | Should -BeExactly 'Clc.UnsafePath'
        $finding.message | Should -BeExactly 'IIS configuration file. Could not open or inspect the native path. Check that it exists and is readable.'
    }

    It 'names the ACL check and keeps administrator failures distinct' -ForEach @(
        @{ AclFailure=$true; Code='Clc.HostPreflightFailed'; Message='*verify whether deployment account*create the application namespace*ProgramData*' }
        @{ AclFailure=$false; Code='Clc.InsufficientAccess'; Message='*deployment account*write local IIS configuration*applicationHost.config*' }
    ) {
        Mock Assert-ClcStoragePath -ModuleName Clc.Deployment {}
        Mock Assert-ClcStoragePath -ModuleName Clc.Deployment -ParameterFilter { $Path -like '*\applicationHost.config' } { @{Attributes=0} }
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment { $false }
        Mock Get-ClcSecurityDescriptor -ModuleName Clc.Deployment {
            if ($AclFailure) { throw [IO.IOException]::new('private ACL sentinel') }
            return ,([byte[]]@())
        }
        Mock Get-ClcEffectiveAccess -ModuleName Clc.Deployment { 4 }
        $result=Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev
        $result.findings[0].code | Should -BeExactly $Code
        $result.findings[0].message | Should -BeLike $Message
        ($result | ConvertTo-Json -Depth 5) | Should -Not -Match 'private ACL sentinel'
    }

    It 'reports the hosting registration or trusted native executable failure' -ForEach @(
        @{ Image=''; Message='*register exactly one AspNetCoreModuleV2*'; Reads=0 }
        @{ Image='C:\private-registration-sentinel\aspnetcorev2.dll'; Message='*point to the x64 Hosting Bundle DLL*'; Reads=0 }
        @{ Image='%ProgramFiles%\IIS\Asp.Net Core Module\V2\aspnetcorev2.dll'; Message='*.NET runtime executable*canonical native name*'; Reads=1 }
    ) {
        $modules=if ($Image) { @(@{name='AspNetCoreModuleV2';image=$Image}) }
        $manager=[pscustomobject]@{Modules=$modules}
        $manager | Add-Member ScriptMethod GetApplicationHostConfiguration { $this }
        $manager | Add-Member ScriptMethod GetSection { $this }
        $manager | Add-Member ScriptMethod GetCollection { $this.Modules }
        Mock Read-ClcHeldFile -ModuleName Clc.Deployment {
            & (Get-Module Clc.Deployment) { Stop-ClcError Clc.UnsafePath 'The path does not match its canonical native name.' }
        }
        $finding=& (Get-Module Clc.Deployment) {
            param($Manager)
            try { Get-ClcHostingRuntime $Manager }
            catch { Get-ClcSafeFinding $_ }
        } $manager
        $finding.code | Should -BeExactly 'Clc.HostingUnavailable'
        $finding.message | Should -BeLike $Message
        $finding.message | Should -Not -Match 'private-registration-sentinel'
        Should -Invoke Read-ClcHeldFile -ModuleName Clc.Deployment -Times $Reads -Exactly
        Should -Invoke Read-ClcHeldFile -ModuleName Clc.Deployment -Times $Reads -Exactly -ParameterFilter {
            $Policy -ceq 'TrustedSystemDependency' -and $Path -like '*\dotnet\dotnet.exe'
        }
    }
}

Describe 'Read-only native IIS preflight' {
    $requireNativePreview=$env:CLC_REQUIRE_NATIVE_PREVIEW -ceq '1'
    $iisDirectory=Join-Path ([Environment]::SystemDirectory) 'inetsrv'
    $iisConfig=Join-Path $iisDirectory 'config\applicationHost.config'
    $iisAssembly=Join-Path $iisDirectory 'Microsoft.Web.Administration.dll'
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    try { $elevated=[Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    finally { $identity.Dispose() }
    if (-not $requireNativePreview -and (-not $elevated -or [Environment]::OSVersion.Version.Build -ne 20348 -or
        -not [IO.File]::Exists($iisConfig) -or -not [IO.File]::Exists($iisAssembly))) {
        Write-Information 'Native IIS preflight and public Preview NOT RUN. Windows Server 2022, an elevated token and native IIS management are required.' -InformationAction Continue
        return
    }

    Context 'Public native Preview' {
        $programFiles=[Environment]::GetFolderPath('ProgramFiles')
        $ancm=Join-Path $programFiles 'IIS\Asp.Net Core Module\V2\aspnetcorev2.dll'
        $dotnet=Join-Path $programFiles 'dotnet\dotnet.exe'
        $stableFrameworks=@(foreach ($name in 'Microsoft.NETCore.App','Microsoft.AspNetCore.App') {
            $shared=Join-Path $programFiles ('dotnet\shared\'+$name)
            if (Get-ChildItem -LiteralPath $shared -Directory -ErrorAction SilentlyContinue | Where-Object Name -Match '^10\.0\.[0-9]+$') { $name }
        })
        if (-not $requireNativePreview -and (-not [IO.File]::Exists($ancm) -or [Diagnostics.FileVersionInfo]::GetVersionInfo($ancm).FileMajorPart -ne 20 -or
            -not [IO.File]::Exists($dotnet) -or $stableFrameworks.Count -ne 2)) {
            Write-Information 'Native hosting runtime inspection and public Preview NOT RUN. The runner lacks the supported x64 ANCM V2 20.x and .NET 10 shared runtimes.' -InformationAction Continue
            return
        }

        It 'runs public Preview using actual IIS and the .NET 10 Hosting Bundle' -TestCases @{ ConfigPath=$iisConfig; AncmPath=$ancm } {
            param($ConfigPath,$AncmPath)
            $id='clc-ci-'+[guid]::NewGuid().ToString('N').Substring(0,12)
            $layout=& (Get-Module Clc.Deployment) {
                param($Id)
                $layout=Get-ClcHostLayout $Id
                (Test-ClcStorageEntry $layout.root) | Should -BeFalse
                return $layout
            } $id
            $before=(Get-FileHash -LiteralPath $ConfigPath).Hash
            $results=@(Initialize-ClcDeploymentHost -Operation Preview -ApplicationId $id -TargetId "$id-dev")
            $results.Count | Should -Be 1
            $result=$results[0]
            $result | Should -BeOfType ([pscustomobject])
            $findings=($result.findings | ForEach-Object { $_.message }) -join ' '
            $result.status | Should -BeExactly 'Preview' -Because "this runner has the required IIS and runtime components. $findings"
            $result.findings | Should -BeNullOrEmpty
            $result.present | Should -BeNullOrEmpty
            $result.created | Should -BeNullOrEmpty
            $result.planned.Count | Should -Be 11
            $result.root | Should -BeExactly $layout.root
            $result.iis.physicalPath | Should -BeExactly $layout.application
            foreach ($resource in @($layout.root,$layout.application,$layout.keys,$layout.logs,$layout.inbox,$layout.deployment,
                [IO.Path]::GetDirectoryName($layout.config),$layout.hostRecord,$layout.state,"IIS site $id","IIS pool $id")) {
                $result.planned | Should -Contain $resource
            }
            (ConvertTo-Json -InputObject $result -Depth 8 -Compress) | Should -Match '^\{"status":"Preview"'
            (Get-FileHash -LiteralPath $ConfigPath).Hash | Should -BeExactly $before
            & (Get-Module Clc.Deployment) {
                param($Id)
                $layout=Get-ClcHostLayout $Id
                (Test-ClcStorageEntry $layout.root) | Should -BeFalse
                $manager=Open-ClcIis
                try {
                    ($null -eq $manager.Sites[$Id]) | Should -BeTrue
                    ($null -eq $manager.ApplicationPools[$Id]) | Should -BeTrue
                } finally { $manager.Dispose() }
            } $id
            $version=[Diagnostics.FileVersionInfo]::GetVersionInfo($AncmPath)
            Write-Information "Native public Preview returned one result and planned 11 resources with ANCM V2 $($version.FileMajorPart).$($version.FileMinorPart).$($version.FileBuildPart).$($version.FilePrivatePart) and both stable .NET 10 shared runtimes. IIS configuration and the unused application namespace stayed unchanged." -InformationAction Continue
        }
    }

    It 'checks the native host, IIS configuration and ServerManager without changes' {
        & (Get-Module Clc.Deployment) {
            Assert-ClcPlatform
            Assert-ClcInitializationAccess (Get-ClcHostLayout 'native-iis-check')
            $path=Join-Path ([Environment]::SystemDirectory) 'inetsrv\Microsoft.Web.Administration.dll'
            $probe=[Clc.Foundation.NativePaths]::Open($path)
            try { $linkCount=[Clc.Foundation.NativePaths]::Observe($probe).LinkCount }
            finally { $probe.Dispose() }
            Write-Information "Native IIS preflight: System32\inetsrv\Microsoft.Web.Administration.dll, $linkCount hard link(s)." -InformationAction Continue
            $manager=Open-ClcIis
            try {
                $manager.GetType().Assembly.Location | Should -Be $path
                $manager.Sites.Count | Should -BeGreaterOrEqual 0
            } finally { $manager.Dispose() }
        }
    }
}

Describe 'Deployment token ACL inheritance' {
    It 'uses the deployment token owner and primary group for new directories' {
        $parent=[Security.AccessControl.RawSecurityDescriptor]::new('O:SYG:SYD:P(D;CIIO;0x20;;;CG)(A;OICI;0x1200a9;;;WD)')
        $bytes=[byte[]]::new($parent.BinaryLength)
        $parent.GetBinaryForm($bytes,0)
        $projected=[Security.AccessControl.RawSecurityDescriptor]::new([Clc.Host.Native]::InheritedDescriptor($bytes,$true),0)
        $actual=Get-Acl -LiteralPath ([IO.Directory]::CreateDirectory((Join-Path $TestDrive 'creator-group')).FullName)
        $primaryGroup=$actual.GetGroup([Security.Principal.SecurityIdentifier])
        $projected.Group | Should -Be $primaryGroup
        $projected.Owner | Should -Be $actual.GetOwner([Security.Principal.SecurityIdentifier])
        @($projected.DiscretionaryAcl | Where-Object AceQualifier -EQ AccessDenied).SecurityIdentifier | Should -Contain $primaryGroup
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
