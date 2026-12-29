# Read the current repository only when the administrator opted in for this
# exact Actions repository. A transfer, visibility change or API failure must
# never turn missing protection into authorization for another repository.
function Test-ClcPrivateRefExemption {
    param([string] $Repository, $Context, [scriptblock] $Api)
    $id=$Context['GITHUB_REPOSITORY_ID']
    $optIn=$Context['CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID']
    if ($id -isnot [string] -or $id -cnotmatch '\A[1-9][0-9]*\z' -or
        $optIn -isnot [string] -or $optIn -cne $id -or
        $Context['GITHUB_REPOSITORY'] -isnot [string] -or $Context['GITHUB_REPOSITORY'] -cne $Repository) {
        return $false
    }
    $repo=& $Api GET "/repos/$Repository" $null
    return ($repo -is [Collections.IDictionary] -and
        ($repo['id'] -is [long] -or $repo['id'] -is [int]) -and [string]$repo['id'] -ceq $id -and
        $repo['full_name'] -is [string] -and $repo['full_name'] -ceq $Repository -and
        $repo['private'] -is [bool] -and $repo['private'] -and
        $repo['visibility'] -is [string] -and $repo['visibility'] -ceq 'private')
}
