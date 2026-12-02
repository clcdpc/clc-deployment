function Get-ClcRestoreLockPath {
    param(
        [string] $DotnetPath,
        [string] $SdkVersion,
        [string] $ProjectPath,
        [string] $GraphPath,
        [string[]] $RestoreProperties
    )
    $sdkDirectory=Join-Path (Split-Path $DotnetPath) "sdk/$SdkVersion"
    $null=[Reflection.Assembly]::LoadFrom((Join-Path $sdkDirectory 'NuGet.ProjectModel.dll'))
    & $DotnetPath msbuild $ProjectPath -nologo -t:GenerateRestoreGraphFile "-p:RestoreGraphOutputPath=$GraphPath" @RestoreProperties | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Cannot evaluate the restore graph for $ProjectPath." }
    $graph=[NuGet.ProjectModel.DependencyGraphSpec]::Load($GraphPath)
    $project=$graph.GetProjectSpec([IO.Path]::GetFullPath($ProjectPath))
    return [NuGet.ProjectModel.PackagesLockFileUtilities]::GetNuGetLockFilePath($project)
}
