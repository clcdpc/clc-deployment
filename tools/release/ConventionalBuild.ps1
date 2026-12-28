# Called by both the hosted producer and offline consumer integration verification.
. "$PSScriptRoot/../Sdk.Common.ps1"
. "$PSScriptRoot/Restore.Common.ps1"

function Invoke-ClcConventionalBuild {
    param($Configuration,$Source,[string] $SourceRoot,[string] $OutputDirectory,[string] $DotnetPath)
    $c=$Configuration
    $project=Join-Path $SourceRoot $c.project
    $route=Get-ClcDeploymentRoute $c $Source
    $properties=@('-p:RuntimeIdentifier=win-x64','-p:SelfContained=false','-p:UseAppHost=false','-p:Configuration=Release',
        '-p:RestoreLockedMode=true','-p:ClcIdentityKind=Release',"-p:ClcExpectedApplicationId=$($c.applicationId)",
        "-p:ClcReleaseId=$($Source.identity.releaseId)","-p:ClcSourceCommit=$($Source.identity.sourceCommit)",
        "-p:ClcReleaseTag=$($Source.identity.tag)","-p:ClcTargetId=$($route.targetId)")
    Push-Location $SourceRoot
    try {
        $sdk=& $DotnetPath --version
        Assert-ClcSdkVersion $sdk $LASTEXITCODE
        $evaluation=& $DotnetPath msbuild $project -nologo -getProperty:ClcApplicationId,NETCoreSdkVersion,ProjectAssetsFile @properties
        if ($LASTEXITCODE) { throw 'Cannot evaluate the consumer application with the pinned SDK. Check global.json.' }
        $values=($evaluation | ConvertFrom-Json).Properties
        Assert-ClcSdkVersion $values.NETCoreSdkVersion
        if (-not $values.ClcApplicationId) {
            # beta.20 projects may use this input to emit their own attributes.
            $properties+="-p:ClcApplicationId=$($c.applicationId)"
        } elseif ($values.ClcApplicationId -cne $c.applicationId) {
            throw 'Project ClcApplicationId differs from .clc/release.json.'
        }

        $tests=@()
        if ($c.Contains('testProject')) { $tests+= $c.testProject }
        if ($c.Contains('testProjects')) { $tests+= $c.testProjects }
        $roots=@($project)+@(foreach ($test in $tests) { Join-Path $SourceRoot $test })
        $restore=@('-p:RestoreForce=true')+$properties
        $digests=@{}
        $selected=@{}
        $owners=@{}
        $capture="$PSScriptRoot/Get-ClcDependencyLockSha256.ps1"
        # Resolve every graph before the first restore can create an absent lock.
        for ($index=0; $index -lt $roots.Count; $index++) {
            $graph=Join-Path $OutputDirectory "project-$index.dg.json"
            $locks=Get-ClcRestoreLockPath $DotnetPath $sdk $roots[$index] $graph $restore -AllProjects
            foreach ($item in $locks.GetEnumerator()) {
                $relative=[IO.Path]::GetRelativePath($SourceRoot,$item.Value).Replace('\','/')
                if (($selected.ContainsKey($item.Key) -and $selected[$item.Key] -ine $relative) -or
                    ($owners.ContainsKey($relative) -and $owners[$relative] -ine $item.Key)) {
                    throw 'Inconsistent lock selection across application and test restore graphs.'
                }
                if (-not [IO.File]::Exists($item.Value)) {
                    $label=if ($item.Key -ieq $project) { 'Application' } elseif ($item.Key -in $roots) { 'Test project' } else { 'Referenced project' }
                    throw "$label dependency lock is required."
                }
                $selected[$item.Key]=$relative
                $owners[$relative]=$item.Key
                if (-not $digests.ContainsKey($relative)) { $digests[$relative]=& $capture $SourceRoot $relative }
            }
        }
        foreach ($root in $roots) {
            & $DotnetPath restore $root @restore | Out-Host
            if ($LASTEXITCODE) {
                if ($root -eq $project) { throw 'Locked application restore failed.' }
                throw 'Locked test restore failed.'
            }
        }
        & $DotnetPath build $project --no-restore @properties | Out-Host
        if ($LASTEXITCODE) { throw 'Application build failed.' }
        for ($index=1; $index -lt $roots.Count; $index++) {
            $results=Join-Path $OutputDirectory "test-results-$index"
            if ([IO.Path]::Exists($results)) { throw 'Test evidence directory must be new.' }
            $null=[IO.Directory]::CreateDirectory($results)
            Write-Host "Qualifying $($tests[$index-1])"
            & $DotnetPath test $roots[$index] --no-restore --logger trx --results-directory $results @properties | Out-Host
            if ($LASTEXITCODE) { throw 'Application qualification failed.' }
            $passed=Get-ChildItem -LiteralPath $results -Filter '*.trx' -File | ForEach-Object {
                Select-Xml -LiteralPath $_.FullName -Namespace @{t='http://microsoft.com/schemas/VisualStudio/TeamTest/2010'} -XPath '/t:TestRun/t:ResultSummary/t:Counters[number(@passed) > 0]'
            }
            if (-not $passed) { throw 'No application tests passed.' }
        }
        $publish=Join-Path $OutputDirectory 'publish'
        & $DotnetPath publish $project --no-build --no-restore --output $publish @properties | Out-Host
        if ($LASTEXITCODE) { throw 'Application publish failed.' }
        $assembly=& $DotnetPath msbuild $project -nologo -getProperty:AssemblyName @properties
        if ($LASTEXITCODE -or $assembly -isnot [string] -or $assembly -cnotmatch '^[A-Za-z0-9_-][A-Za-z0-9_.-]*$') { throw 'Application assembly identity is invalid.' }
        foreach ($relative in $digests.Keys) {
            if ((& $capture $SourceRoot $relative) -cne $digests[$relative]) { throw 'Qualification changed a selected dependency lock.' }
        }
        $lock=$selected[$project]
        return @{publishRoot=$publish;entryPoint=$assembly+'.dll';sdkVersion=$sdk;lockHash=$digests[$lock];lockPath=(Join-Path $SourceRoot $lock);assets=$values.ProjectAssetsFile}
    } finally { Pop-Location }
}
