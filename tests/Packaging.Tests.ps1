BeforeAll { . "$PSScriptRoot/Support.ps1" }

Describe 'Deterministic application packages' {
    BeforeEach { $workspace=New-TestWorkspace; $parameters=New-TestPublish $workspace }
    AfterEach { Remove-TestWorkspace $workspace }

    It 'round-trips the exact payload and deterministically reproduces the release ZIP' {
        $first=New-ClcRelease @parameters
        $parameters.OutputPath=Join-Path $workspace 'repeat.zip'
        $second=New-ClcRelease @parameters
        $second.archiveSha256 | Should -BeExactly $first.archiveSha256
        $inspection=Test-ClcRelease -ArchivePath $first.archivePath
        $inspection.packageContractVersion | Should -Be 4
        $inspection.manifestSha256 | Should -BeExactly $first.manifestSha256
        $inspection.fileCount | Should -Be 4
    }

    It 'does not replace an existing archive' {
        $first=New-ClcRelease @parameters
        { New-ClcRelease @parameters } | Should -Throw -ErrorId 'Clc.OutputExists*'
        (Test-ClcRelease -ArchivePath $first.archivePath).archiveSha256 | Should -BeExactly $first.archiveSha256
    }

    It 'cannot publish an archive into the published application' {
        $parameters.OutputPath=Join-Path $parameters.PublishRoot 'release.zip'
        { New-ClcRelease @parameters } | Should -Throw -ErrorId 'Clc.UnsafePath*'
        $parameters.OutputPath | Should -Not -Exist
    }

    It 'preserves existing streams and handles long paths on local NTFS' {
        $directory=$parameters.PublishRoot
        foreach ($segment in 1..5) { $directory=Join-Path $directory ("segment-$segment-"+('n'*43)) }
        $null=[IO.Directory]::CreateDirectory($directory)
        $file=Join-Path $directory 'payload.txt'
        [IO.File]::WriteAllText($file,'long-path')
        Set-Content -LiteralPath (Join-Path $parameters.PublishRoot 'Probe.dll') -Stream Zone.Identifier -Value 'test'
        (New-ClcRelease @parameters).fileCount | Should -Be 5
    }

    It 'refuses a malformed or external-entity web.config before publication' {
        [IO.File]::WriteAllText((Join-Path $parameters.PublishRoot 'web.config'),
            '<!DOCTYPE configuration [<!ENTITY example SYSTEM "file:///private.txt">]><configuration>&example;</configuration>')
        { New-ClcRelease @parameters } | Should -Throw -ErrorId 'Clc.UnsafeArchive*'
        $parameters.OutputPath | Should -Not -Exist
    }

    It 'rejects explicit out-of-process hosting in a root <Scope> before publishing' -ForEach @(
        @{Scope='web.config section';Start='';End=''},@{Scope='IIS location';Start='<location path=".">';End='</location>'}
    ) {
        [IO.File]::WriteAllText((Join-Path $parameters.PublishRoot 'web.config'),
            "<configuration>$Start<system.webServer><aspNetCore hostingModel='OutOfProcess'/></system.webServer>$End</configuration>")
        { New-ClcRelease @parameters } | Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*in-process ASP.NET Core hosting*'
        $parameters.OutputPath | Should -Not -Exist
    }

    It 'packages web.config that inherits its hosting model from IIS' {
        [IO.File]::WriteAllText((Join-Path $parameters.PublishRoot 'web.config'),(Get-TestWebConfig).Replace(' hostingModel="inprocess"',''))
        (New-ClcRelease @parameters).packageContractVersion | Should -Be 4
    }
}
