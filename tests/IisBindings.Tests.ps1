BeforeAll { . "$PSScriptRoot/Support.ps1" }

Describe 'IIS target selection' {
    It 'uses available local HTTPS bindings alongside HTTP and ordinary SSL flags' {
        $site=@{Name='probe';Bindings=@(
            @{Protocol='http';Host='probe.example.org'},
            @{Protocol='https';Host='other.example.org';EndPoint=[Net.IPEndPoint]::new([ipaddress]'192.0.2.1',443);BindingInformation='192.0.2.1:443:other.example.org'},
            @{Protocol='https';Host='probe.example.org';EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,8443);BindingInformation='*:8443:probe.example.org';SslFlags=9}
        )}
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]::Loopback }
        $result=Invoke-TestPrivate Get-ClcIisBindingSnapshot @(@{Sites=@($site)},$site)
        $result.findings | Should -BeNullOrEmpty
        $result.valid | Should -Be 1
        $result.endpoints.Keys | Should -Contain 'https://probe.example.org:8443/health/ready'
    }

    It 'ignores an unrelated unavailable path but finds an actual shared <Conflict>' -ForEach @(
        @{Conflict='pool'},@{Conflict='content'},@{Conflict='junction'}
    ) {
        $root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'Application')).FullName
        $target=@{siteName='probe';applicationPoolName='probe';applicationRoot=$root}
        $app=@{Path='/';ApplicationPoolName='unrelated';VirtualDirectories=@(@{Path='/';PhysicalPath='\\unavailable\share'})}
        $manager=@{Sites=@(@{Name='unrelated';Applications=@($app)})}
        { Invoke-TestPrivate Assert-ClcIisPhysicalIsolation @($manager,$target) } | Should -Not -Throw
        $alias=$null
        switch ($Conflict) {
            pool { $app.ApplicationPoolName='probe' }
            content { $app.VirtualDirectories[0].PhysicalPath=$root }
            junction {
                $alias=Join-Path $TestDrive 'alias'
                $null=New-Item -ItemType Junction -Path $alias -Target $root
                $app.VirtualDirectories[0].PhysicalPath=$alias
            }
        }
        try {
            { Invoke-TestPrivate Assert-ClcIisPhysicalIsolation @($manager,$target) } | Should -Throw -ErrorId 'Clc.IisConflict*'
        } finally { if ($alias) { [IO.Directory]::Delete($alias) } }
    }

    It 'checks IIS content reached through <Case>' -ForEach @(
        @{Case='a named share at Application';Root='host\Application';Server='localhost';Suffix='';Conflict=$true;Lookups=1},
        @{Case='a named share at an ancestor';Root='host';Server='127.0.0.1';Suffix='';Conflict=$true;Lookups=1},
        @{Case='a relative path under a named share';Root='host';Server=[Environment]::MachineName;Suffix='\Application\assets';Conflict=$true;Lookups=1},
        @{Case='an unrelated named share';Root='exports';Server='localhost';Suffix='';Conflict=$false;Lookups=1},
        @{Case='an overlapping share at a local IPv4 address';Root='host\Application';Server='192.0.2.18';Suffix='';Conflict=$true;Lookups=1},
        @{Case='an unrelated share at a local IPv4 address';Root='exports';Server='192.0.2.18';Suffix='';Conflict=$false;Lookups=1},
        @{Case='a remote IPv4 address';Root='host\Application';Server='198.51.100.18';Suffix='';Conflict=$false;Lookups=0},
        @{Case='an administrative drive share';Root='';Server='localhost';Suffix='';Conflict=$true;Lookups=0},
        @{Case='an unrelated remote share';Root='';Server='unrelated.example.invalid';Suffix='';Conflict=$false;Lookups=0}
    ) {
        $application=[IO.Directory]::CreateDirectory((Join-Path $TestDrive 'host\Application')).FullName
        $null=[IO.Directory]::CreateDirectory((Join-Path $application 'assets'))
        if ($Root) { $sharePath=[IO.Directory]::CreateDirectory((Join-Path $TestDrive $Root)).FullName }
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]'192.0.2.18' }
        Mock Get-SmbShare -ModuleName Clc.Deployment { @{Name=$Name;Path=$sharePath} }
        $path=if ($Case -ceq 'an administrative drive share') {
            '\\localhost\'+$application.Substring(0,1)+'$\'+$application.Substring(3)
        } else { "\\$Server\content$Suffix" }
        $target=@{siteName='probe';applicationPoolName='probe';applicationRoot=$application}
        $app=@{Path='/';ApplicationPoolName='other';VirtualDirectories=@(@{Path='/';PhysicalPath=$path})}
        $manager=@{Sites=@(@{Name='other';Applications=@($app)})}
        if ($Conflict) {
            { Invoke-TestPrivate Assert-ClcIisPhysicalIsolation @($manager,$target) } |
                Should -Throw -ErrorId 'Clc.IisConflict*' -ExpectedMessage "*'other/'*'$path'*'$application'*"
        } else {
            { Invoke-TestPrivate Assert-ClcIisPhysicalIsolation @($manager,$target) } | Should -Not -Throw
        }
        Should -Invoke Get-SmbShare -ModuleName Clc.Deployment -Times $Lookups -Exactly
    }
}
