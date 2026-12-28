BeforeAll {
    $root=Split-Path $PSScriptRoot
    $pin=Get-Content "$root/tools/sdk.lock.json" -Raw | ConvertFrom-Json
}
Describe 'Pinned SDK resolution' {
    It 'keeps local SDK resolution on the reviewed servicing release' {
        $sdk=(Get-Content "$root/global.json" -Raw | ConvertFrom-Json).sdk
        $sdk.version | Should -BeExactly $pin.version
        $sdk.rollForward | Should -BeExactly 'disable'
        $sdk.allowPrerelease | Should -BeFalse
        $pin.url | Should -BeExactly "https://builds.dotnet.microsoft.com/dotnet/Sdk/$($sdk.version)/dotnet-sdk-$($sdk.version)-win-x64.zip"
    }
    It 'rejects another SDK or an unresolved global.json before building' {
        . "$root/tools/Sdk.Common.ps1"
        foreach ($output in @('10.0.100','')) {
            { Assert-ClcSdkVersion $output } | Should -Throw '*global.json*prequalified*'
        }
        { Assert-ClcSdkVersion $pin.version 1 } | Should -Throw '*global.json*prequalified*'
        { Assert-ClcSdkVersion $pin.version } | Should -Not -Throw
    }
}
