if (-not ('Clc.Deployment.Contracts.ReleaseTag' -as [type])) {
    Add-Type -Path "$PSScriptRoot/ReleaseTag.cs" -CompilerOptions '/define:CLC_MODULE'
}

function Get-ClcDeploymentTag {
    param($Tag)
    Assert-ClcText $Tag 64
    try { $parsed=[Clc.Deployment.Contracts.ReleaseTag]::Parse($Tag) }
    catch { Stop-ClcError Clc.InvalidContract }
    return @{tag=$Tag;channel=$parsed.Channel;releaseId=$parsed.ReleaseId;releaseSequence=$parsed.Sequence}
}
