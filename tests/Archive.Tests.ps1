BeforeAll { . "$PSScriptRoot/Support.ps1" }

Describe 'Release archive trust boundary' {
    BeforeEach {
        $workspace=New-TestWorkspace
        $parameters=New-TestPublish $workspace
        $release=New-ClcRelease @parameters
        $entries=@(Get-TestZipEntries $release.archivePath)
        $testZip=Join-Path $workspace 'candidate.zip'
    }
    AfterEach { Remove-TestWorkspace $workspace }

    It 'refuses <Entry>' -ForEach @(
        @{Entry='../outside.txt'},@{Entry='application/../outside.txt'},@{Entry='application\outside.txt'},
        @{Entry='/application/outside.txt'},@{Entry='application/file.txt:stream'},@{Entry='application/CON.txt'},
        @{Entry='application/empty.txt.'},@{Entry='APPLICATION/empty.txt'},@{Entry='application/Probe.dll/nested.txt'}
    ) {
        New-TestZip $testZip ($entries+@{name=$Entry;bytes=[byte[]]@(1);attributes=0})
        { Test-ClcRelease -ArchivePath $testZip } | Should -Throw -ErrorId 'Clc.*'
    }

    It 'refuses ZIP metadata that describes <Type> links' -ForEach @(
        @{Type='Unix';Attributes=[int]([uint32]0xa0000000L - 4294967296L)},
        @{Type='Windows';Attributes=0x400}
    ) {
        ($entries | Where-Object name -ceq 'application/empty.txt').attributes=$Attributes
        New-TestZip $testZip $entries
        { Test-ClcRelease -ArchivePath $testZip } | Should -Throw -ErrorId 'Clc.UnsafeArchive*'
    }

    It 'rejects substituted bytes even when the archive file set is unchanged' {
        ($entries | Where-Object name -ceq 'application/Probe.dll').bytes=[Text.Encoding]::UTF8.GetBytes('other')
        New-TestZip $testZip $entries
        { Test-ClcRelease -ArchivePath $testZip } | Should -Throw -ErrorId 'Clc.HashMismatch*'
    }

    It 'verifies the same manifest and bytes using standard deflate' {
        New-TestZip $testZip $entries Optimal
        (Test-ClcRelease -ArchivePath $testZip).inventorySha256 | Should -BeExactly $release.inventorySha256
    }

    It 'rejects a verified inventory whose web.config disagrees with the manifest hosting model' {
        $config=$entries | Where-Object name -ceq 'application/web.config'
        $config.bytes=[Text.Encoding]::UTF8.GetBytes((Get-TestWebConfig).Replace('inprocess','outofprocess'))
        $manifest=$entries | Where-Object name -ceq 'manifest.json'
        $files=foreach ($entry in ($entries | Where-Object name -cne 'manifest.json')) {
            @{path=$entry.name;length=$entry.bytes.Length;sha256=(Invoke-TestPrivate Get-ClcBytesHash @(,$entry.bytes))}
        }
        $manifest.bytes=Invoke-TestPrivate ConvertTo-ClcManifestBytes @((Get-TestMetadata),$files)
        New-TestZip $testZip $entries
        { Test-ClcRelease -ArchivePath $testZip } | Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*in-process ASP.NET Core hosting*'
    }
}
