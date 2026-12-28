function Get-ClcSdkPin {
    Get-Content -LiteralPath "$PSScriptRoot/sdk.lock.json" -Raw | ConvertFrom-Json -AsHashtable
}

function Assert-ClcSdkVersion([string] $Version) {
    $expected=(Get-ClcSdkPin).version
    if ($Version -cne $expected) {
        throw "Select the exact SDK $expected. Align global.json with the toolkit or use a prequalified producer with its own pinned SDK."
    }
}
