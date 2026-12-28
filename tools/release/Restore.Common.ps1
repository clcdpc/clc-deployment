function Get-ClcRestoreLockPath {
    param(
        [string] $DotnetPath,
        [string] $SdkVersion,
        [string] $ProjectPath,
        [string] $GraphPath,
        [string[]] $RestoreProperties,
        [switch] $AllProjects
    )
    $sdkDirectory=Join-Path (Split-Path $DotnetPath) "sdk/$SdkVersion"
    $null=[Reflection.Assembly]::LoadFrom((Join-Path $sdkDirectory 'NuGet.ProjectModel.dll'))
    & $DotnetPath msbuild $ProjectPath -nologo -t:GenerateRestoreGraphFile "-p:RestoreGraphOutputPath=$GraphPath" @RestoreProperties | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Cannot evaluate the restore graph for $ProjectPath." }
    $graph=[NuGet.ProjectModel.DependencyGraphSpec]::Load($GraphPath)
    $project=$graph.GetProjectSpec([IO.Path]::GetFullPath($ProjectPath))
    if ($null -eq $project) { throw 'Selected project is absent from its restore graph.' }
    if ($AllProjects) {
        $locks=@{}
        foreach ($spec in $graph.Projects) {
            $locks.Add([IO.Path]::GetFullPath($spec.FilePath),[NuGet.ProjectModel.PackagesLockFileUtilities]::GetNuGetLockFilePath($spec))
        }
        return $locks
    }
    return [NuGet.ProjectModel.PackagesLockFileUtilities]::GetNuGetLockFilePath($project)
}
