. "$PSScriptRoot/Distribution.Common.ps1"

function Get-SharedReleasePlan([string] $Root,[string] $Commit) {
    $path='tools/release-plan.json'
    $bytes=Read-DistFileBytes (Join-Path $Root $path) 4096
    Assert-DistGitBlobBytes $bytes (Get-DistGit $Root @('rev-parse',($Commit+':'+$path)))
    $plan=Read-DistJson $bytes
    Assert-DistFields $plan @('component','version')
    Assert-DistVersion $plan.version
    if ($plan.component -isnot [string] -or $plan.component -cnotin @('toolkit','companion')) {
        throw 'Declare exactly one release component.'
    }
    $prefix=if ($plan.component -ceq 'toolkit') { 'v' } else { 'v-companion-' }
    $plan.tag=$prefix+$plan.version
    return $plan
}

# Reconstruct every field from the protected source, producing job and actual
# artifact. No unverified manifest field selects an asset or a publication route.
function Get-SharedReleaseManifest($Identity,$Root,$Bundle,$ArtifactName,[long] $RunId,[int] $Attempt) {
    $commit=$Identity.sourceCommit
    $version=$Identity.version
    if ($ArtifactName -cne "clc-release-$commit-$Attempt") { throw 'Release artifact does not identify the exact producer attempt.' }
    $manifest=[ordered]@{
        formatVersion=2
        repository='clcdpc/clc-deployment'
        component=$Identity.component
        tag=$Identity.tag
        version=$version
        sourceCommit=$commit
        artifactName=$ArtifactName
        producer=[ordered]@{workflowPath='.github/workflows/build-test-publish.yaml';runId=$RunId;runAttempt=$Attempt;job='foundation'}
        qualification=[ordered]@{actualIis='NOT RUN';authorizedForDeployment=$false}
    }
    $toolkit=$Identity.component -ceq 'toolkit'
    $name=if ($toolkit) { "Clc.Deployment-$version.zip" } else { "Clc.Deployment.AspNetCore.$version.nupkg" }
    $path=Join-Path $Bundle $name
    $null=Get-DistPathFacts $path
    $hash=(Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant()
    if ($toolkit) {
        $verified=& "$PSScriptRoot/Test-ToolkitDistribution.ps1" -ArchivePath $path -ExpectedSha256 $hash -ExpectedSourceCommit $commit -ExpectedVersion $version
        $policy=Get-DistCompatibility $Root $commit
        if (($verified.compatibility | ConvertTo-Json -Depth 12 -Compress) -cne ($policy | ConvertTo-Json -Depth 12 -Compress)) {
            throw 'Distributed compatibility differs from the reviewed toolkit.'
        }
        $manifest.toolkit=[ordered]@{file=$name;moduleVersion=$version;sourceCommit=$commit;sha256=$hash
            inventorySha256=$verified.inventorySha256;sourceInventorySha256=$verified.sourceInventorySha256}
        $manifest.compatibility=$policy
    } else {
        $package=Get-DistNuGetPackageIdentity $path
        if ($package.id -cne 'Clc.Deployment.AspNetCore' -or $package.version -cne $version -or
            $package.licenseType -cne 'expression' -or $package.licenseExpression -cne 'MIT' -or
            $package.repositoryType -cne 'git' -or $package.repositoryUrl -cne 'https://github.com/clcdpc/clc-deployment' -or
            $package.repositoryCommit -cne $commit) {
            throw 'Packed companion identity differs from the reviewed release.'
        }
        $content=[Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData((Read-DistFileBytes $path 268435456)))
        $manifest.companion=[ordered]@{file=$name;packageId=$package.id;packageVersion=$version;licenseExpression='MIT'
            sourceCommit=$commit;sha256=$hash;nuGetContentHashSha512=$content}
    }
    return $manifest
}
