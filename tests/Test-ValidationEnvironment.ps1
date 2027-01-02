param([string] $DotnetPath,[string] $Stage,[string] $Work)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/Support.ps1"
$manifest=@{validateConfiguration=$true;entryPoint='App.dll'}
$expected=Invoke-TestPrivate Get-ClcHostLayout @('webhook')

function Assert-ValidationDiagnostic([string] $Code) {
    try { Invoke-TestPrivate Invoke-ClcApplicationValidation @($context,$manifest,$Stage) }
    catch {
        if ($_.FullyQualifiedErrorId -notlike 'Clc.ConfigurationInvalid*' -or
            -not $_.Exception.Message.Contains("Application validation reported '$Code'") -or
            $_.Exception.Message.Contains('fixture-secret')) { throw 'Unexpected validation diagnostic.' }
        return
    }
    throw "Expected $Code."
}

$saved=@{}
try {
    foreach ($name in 'GITHUB_TOKEN','GH_TOKEN','ACTIONS_ID_TOKEN_REQUEST_TOKEN','DOTNET_STARTUP_HOOKS',
        'DOTNET_ADDITIONAL_DEPS','ASPNETCORE_ENVIRONMENT','ConnectionStrings__Example','PATH','ProgramData') {
        $saved[$name]=[Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name,'fixture-secret')
    }
    $env:ProgramData=$Work
    $layout=Invoke-TestPrivate Get-ClcHostLayout @('webhook')
    if ($layout.programData -cne $expected.programData) { throw 'Parent ProgramData redirected host layout.' }
    $context=@{layout=$layout;dotnet=$DotnetPath;environment='Staging'}
    # Runtime inventory still uses the original two-variable environment.
    $arguments=[string[]]@((Join-Path $Stage $manifest.entryPoint),'--validate-deployment','--configuration-path',$layout.config,'--environment','Staging')
    $control=[Clc.Lifecycle.V2.NativeProcess]::Run($DotnetPath,$arguments,8192,30000)
    if ($control.ExitCode -ne 1 -or $control.Overflow -or
        (Invoke-TestPrivate Read-ClcJson @($control.Bytes,'application-validation')).diagnostic -cne 'ProgramData.Unavailable') {
        throw 'The minimal helper environment did not reproduce the missing ProgramData failure.'
    }
    Invoke-TestPrivate Invoke-ClcApplicationValidation @($context,$manifest,$Stage)

    # Exercise the same callback with a disposable, non-default layout.
    $root=[IO.Directory]::CreateDirectory((Join-Path $Work 'Données 共用')).FullName
    $context.layout=& (Get-Module Clc.Deployment) {
        param($Root)
        function Get-ClcProgramDataSetting { return $Root }
        Get-ClcHostLayout webhook
    } $root
    $context.environment='Production'
    $path=$context.layout.config
    if ($path -cne (Join-Path $root 'clc-apps/webhook/Config/application.json')) { throw 'Unexpected fixture path.' }
    $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path,'{"allowed":true}')
    Invoke-TestPrivate Invoke-ClcApplicationValidation @($context,$manifest,$Stage)
    $context.layout.config=$path+'.other'
    Assert-ValidationDiagnostic Configuration.WrongPath
    $context.layout.config=$path
    [IO.File]::WriteAllText($path,'{"allowed":false}')
    Assert-ValidationDiagnostic Configuration.Disabled
    [IO.File]::WriteAllText($path,'fixture-secret')
    Assert-ValidationDiagnostic UnexpectedValidationFailure
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name,$saved[$name]) }
}
Write-Host 'Isolated native validation passed for machine and Unicode roots, environment isolation and callback failures.'
