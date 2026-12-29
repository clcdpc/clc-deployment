function Resolve-ClcDependencyLockPath([string] $SourceRoot,[string] $RelativePath) {
    if ([IO.Path]::IsPathRooted($RelativePath)) { throw 'Dependency lock path must be relative to the source root.' }
    # Preserve dot segments so the canonical path check rejects traversal before using the lock's directory.
    $path=[IO.Path]::Combine($SourceRoot,$RelativePath.Replace('/','\'))
    Assert-DistLocalPath $path
    return $path
}

function Import-ClcNuGetProjectModel([string] $DotnetPath,[string] $SdkVersion) {
    if (-not $DotnetPath) { $DotnetPath=(Get-Command dotnet -CommandType Application | Select-Object -First 1).Source }
    $sdkDirectory=Join-Path (Split-Path $DotnetPath) "sdk/$SdkVersion"
    $null=[Reflection.Assembly]::LoadFrom((Join-Path $sdkDirectory 'NuGet.ProjectModel.dll'))
    return $sdkDirectory
}

function Get-ClcRestoreLockPath {
    param(
        [string] $DotnetPath,
        [string] $SdkVersion,
        [string] $ProjectPath,
        [string] $GraphPath,
        [string[]] $RestoreProperties,
        [switch] $AllProjects
    )
    $null=Import-ClcNuGetProjectModel $DotnetPath $SdkVersion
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
