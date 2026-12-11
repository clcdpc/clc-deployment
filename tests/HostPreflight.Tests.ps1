BeforeAll { . "$PSScriptRoot/Support.ps1" }

Describe 'Read-only native IIS preflight' {
    It 'previews without changing IIS or creating application storage' {
        if ($env:CLC_REQUIRE_NATIVE_PREVIEW -ne '1') {
            Write-Host 'Native Windows Server 2022 Preview: NOT RUN outside the disposable runner.'
            return
        }
        if ($env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or $env:GITHUB_ACTIONS -cne 'true') {
            throw 'Native IIS qualification requires a disposable GitHub-hosted runner.'
        }
        $id='clc-probe-'+[guid]::NewGuid().ToString('N').Substring(0,10)
        $config=Join-Path ([Environment]::SystemDirectory) 'inetsrv\config\applicationHost.config'
        $before=(Get-FileHash -LiteralPath $config).Hash
        $result=Initialize-ClcDeploymentHost -Operation Preview -ApplicationId $id -TargetId "$id-dev"
        $result.status | Should -Be 'Preview' -Because (($result.findings | ForEach-Object { $_.message }) -join ' ')
        $result.root | Should -Not -Exist
        (Get-FileHash -LiteralPath $config).Hash | Should -BeExactly $before
    }
}
