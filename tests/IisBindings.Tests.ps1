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
}
