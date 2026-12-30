[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $ApplicationId,
    [string] $Channel = 'DEV',
    [ValidateNotNullOrEmpty()][string] $IntegrationBranch = 'master',
    [string] $ReleaseTagPattern = 'v*',
    [bool] $CheckReleaseImmutability = $true
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../PrivateRepository.ps1"
. "$PSScriptRoot/../DeploymentRunner.ps1"

# The reusable workflow supplies repository identity from github.repository.
if ($env:GITHUB_REPOSITORY -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw 'Invalid Actions repository context.' }
if ($env:GITHUB_SERVER_URL -cne 'https://github.com') { throw 'Only GitHub.com is supported.' }
if ($ApplicationId -cnotmatch '^[a-z0-9][a-z0-9-]{0,52}$' -or $IntegrationBranch -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_/-]{0,99}$' -or
    $ReleaseTagPattern -cne 'v*') { throw 'Invalid setup input.' }
$EnvironmentName = $ApplicationId + '-' + $Channel.ToLowerInvariant()
$runnerGroup = Get-ClcDeploymentRunnerGroup $Channel
$repository = $env:GITHUB_REPOSITORY
$owner = $repository.Split('/')[0]
$repoPath = '/repos/' + $repository
$repoUrl = 'https://github.com/' + $repository
$groupUrl = 'https://github.com/organizations/' + $owner + '/settings/actions/runner-groups'
$guideUrl = 'https://github.com/clcdpc/clc-deployment/blob/' + (git -C $PSScriptRoot rev-parse HEAD) + '/docs/github-setup.md'
if ($LASTEXITCODE -ne 0) { throw 'Cannot identify reviewed checker source.' }
$token = if ($env:CLC_INSPECTION_TOKEN) { $env:CLC_INSPECTION_TOKEN } else { $env:GITHUB_TOKEN }
if (-not $token) { throw 'A GitHub read token is required.' }
$headers = @{ Authorization='Bearer ' + $token; Accept='application/vnd.github+json'; 'X-GitHub-Api-Version'='2026-03-10' }
$requestCount = 0
$clock = [Diagnostics.Stopwatch]::StartNew()
$rows = [Collections.Generic.List[object]]::new()

function Uncertain([string] $Message) { throw [IO.InvalidDataException]::new($Message) }
function Require-Fields($Object, [string[]] $Names) {
    if ($Object -isnot [Collections.IDictionary]) { Uncertain 'Malformed API object.' }
    foreach ($name in $Names) { if (-not $Object.Contains($name) -or $null -eq $Object[$name]) { Uncertain 'Required API fields are unavailable.' } }
}
function Require-Bools($Object, [string[]] $Names) {
    Require-Fields $Object $Names
    foreach ($name in $Names) { if ($Object[$name] -isnot [bool]) { Uncertain 'Malformed boolean API setting.' } }
}
function Require-Strings($Object, [string[]] $Names) {
    Require-Fields $Object $Names
    foreach ($name in $Names) { if ($Object[$name] -isnot [string] -or [string]::IsNullOrWhiteSpace($Object[$name])) { Uncertain 'Malformed string API setting.' } }
}
function Read-RunnerJson([string] $Content) {
    # ConvertFrom-Json alone silently accepts the last of two conflicting properties.
    $options = [System.Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties=$false; MaxDepth=50 }
    [System.Text.Json.JsonDocument]::Parse($Content,$options).Dispose()
    ConvertFrom-Json -InputObject $Content -AsHashtable -NoEnumerate -Depth 50
}
function Read-GitHub([string] $Path) {
    if (++$script:requestCount -gt 100 -or $clock.Elapsed.TotalSeconds -gt 240) { Uncertain 'API inspection request/time budget reached.' }
    try {
        $response = Invoke-WebRequest -Uri ('https://api.github.com' + $Path) -Method Get -Headers $headers -ConnectionTimeoutSeconds 20 -OperationTimeoutSeconds 20 -MaximumRedirection 0 -SkipHttpErrorCheck
    } catch { Uncertain 'GitHub request failed or timed out; response details are withheld.' }
    if ($response.StatusCode -ne 200) {
        if ($response.StatusCode -eq 404 -and $response.Content.Length -le 65536 -and
            $Path -cmatch '\A/orgs/[^/]+/actions/runner-groups/[1-9][0-9]*/hosted-runners\?per_page=100&page=1\z') {
            try { $body = Read-RunnerJson $response.Content } catch { $body = $null }
            if ($body -is [Collections.IDictionary] -and $body['message'] -is [string] -and
                $body.message.Equals('GitHub hosted runners are not supported for this organization') -and
                ($body['status'] -is [string] -or $body['status'] -is [long]) -and
                ([string]$body.status).Equals('404') -and !$body.Contains('errors') -and
                !$body.Contains('runners') -and !$body.Contains('total_count')) {
                $failure = [IO.InvalidDataException]::new('GitHub HTTP 404 contradicts the organization plan. Verify hosted runner support.')
                $failure.Data['HostedUnsupported'] = $true
                throw $failure
            }
        }
        # Only the first tag inventory request can establish a plan restriction.
        # A denied detail or later page must retain any visible blockers.
        if ($response.StatusCode -eq 403 -and $privateExemption -and
            $Path -ceq "$repoPath/rulesets?includes_parents=true&targets=tag&per_page=100&page=1" -and
            $response.Content.Length -le 65536) {
            try { $errorBody=ConvertFrom-Json -InputObject $response.Content -AsHashtable -NoEnumerate -Depth 10 }
            catch { $errorBody=$null }
            if ($errorBody -is [Collections.IDictionary] -and $errorBody['message'] -is [string] -and
                $errorBody.message -cmatch '\AUpgrade to GitHub (Team|Pro) or make this repository public to enable this feature\.\z') {
                Uncertain 'Accepted private repository exemption. GitHub reports a plan restriction on tag rulesets (HTTP 403). Enforcement is unverified.'
            }
        }
        $reason = switch ([int]$response.StatusCode) {
            401 { 'authentication denied' }
            403 { 'permission denied or rate limited' }
            404 { 'not found or concealed by permissions; absence is not established' }
            429 { 'rate limited. Retry after the limit resets' }
            default { 'API error or unsupported request' }
        }
        $failure = [IO.InvalidDataException]::new("GitHub HTTP $($response.StatusCode): $reason.")
        $failure.Data['AuthOrRateLimit'] = $response.StatusCode -in 401,429 -or
            ($response.StatusCode -eq 403 -and ($response.Headers['Retry-After'] -or $response.Headers['X-RateLimit-Remaining'] -eq '0'))
        throw $failure
    }
    if ($response.Content.Length -gt 4194304) { Uncertain 'API response exceeds inspection bound.' }
    try {
        if ($Path.StartsWith('/orgs/',[StringComparison]::Ordinal)) { $data = Read-RunnerJson $response.Content }
        else { $data = ConvertFrom-Json -InputObject $response.Content -AsHashtable -NoEnumerate -Depth 50 }
    } catch { Uncertain 'Malformed GitHub JSON response.' }
    @{ Data=$data; Next=([string]($response.Headers['Link'] -join ',') -match 'rel="?next"?') }
}
function Get-HostedCapability {
    try { $org = (Read-GitHub "/orgs/$owner").Data }
    catch [IO.InvalidDataException] {
        if ($_.Exception.Data['AuthOrRateLimit']) { throw }
        return 'Unknown'
    }
    if ($org -isnot [Collections.IDictionary] -or $org['login'] -isnot [string] -or
        !$org.login.Equals($owner,[StringComparison]::OrdinalIgnoreCase) -or
        $org['type'] -isnot [string] -or !$org.type.Equals('Organization') -or
        $org['plan'] -isnot [Collections.IDictionary] -or $org.plan['name'] -isnot [string]) { return 'Unknown' }
    if ($org.plan.name.Equals('free',[StringComparison]::OrdinalIgnoreCase)) { return 'Free' }
    if ($org.plan.name -in 'team','business','enterprise') { return 'Available' }
    return 'Unknown'
}
function Read-List([string] $Path, [string] $Key = '', [int] $PageSize = 100) {
    $items = [Collections.Generic.List[object]]::new()
    $identities = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $total = $null
    for ($page=1; $page -le 10; $page++) {
        $separator = if ($Path.Contains('?')) { '&' } else { '?' }
        $response = Read-GitHub ($Path + $separator + "per_page=$PageSize&page=$page")
        $part = $response.Data
        if ($Key) {
            Require-Fields $part @($Key,'total_count')
            if ($part.total_count -isnot [long] -and $part.total_count -isnot [int]) { Uncertain 'Malformed API list total.' }
            if ($part.total_count -lt 0 -or ($null -ne $total -and $total -ne $part.total_count)) { Uncertain 'Contradictory API list totals.' }
            $total = $part.total_count
            $part = $part[$Key]
        }
        if ($part -isnot [array] -or $part.Count -gt $PageSize) { Uncertain 'Malformed API list.' }
        foreach ($item in $part) {
            Require-Fields $item @()
            $identity = if ($item.Contains('id')) { 'id:' + $item.id } elseif ($item.Contains('name')) { 'name:' + $item.name } elseif ($item.Contains('full_name')) { 'repository:' + $item.full_name } else { ConvertTo-Json -InputObject $item -Depth 50 -Compress }
            if (-not $identities.Add($identity)) { Uncertain 'Contradictory API pagination: duplicate resource or record.' }
            $items.Add($item)
        }
        if ($null -ne $total -and ($items.Count -gt $total -or ($items.Count -eq $total -and $response.Next))) { Uncertain 'Contradictory API pagination.' }
        if (-not $response.Next -and ($part.Count -lt $PageSize -or $items.Count -eq $total)) {
            if ($null -ne $total -and $items.Count -ne $total) { Uncertain 'Incomplete API pagination.' }
            return ,$items.ToArray()
        }
        if ($part.Count -eq 0) { Uncertain 'Incomplete API pagination.' }
    }
    Uncertain 'API pagination exceeds ten pages; inspect the complete list in GitHub.'
}
function Observation([string[]] $Missing = @(), [string[]] $Manual = @(), [string] $Confirmed, [string[]] $Evidence = @()) {
    $status = if ($Missing.Count) { 'NEEDS CONFIGURATION' } elseif ($Manual.Count) { 'CHECK MANUALLY' } else { 'CONFIGURED' }
    $details = @($Missing) + @($Manual) + @($Evidence)
    @{ Status=$status; Details=$(if ($details.Count) { $details -join ' ' } else { $Confirmed }) }
}
function Add-Category([string] $Name, [string] $Anchor, [string] $Url, [string] $Navigation, [string] $Expected, [scriptblock] $Inspect) {
    try { $result = & $Inspect } catch [IO.InvalidDataException] { $result = Observation -Manual $_.Exception.Message }
    $rows.Add(@{ Name=$Name; Status=$result.Status; Details=$result.Details; Guide="$guideUrl#$Anchor"; Url=$Url; Navigation=$Navigation; Expected=$Expected })
}
# No bypass can establish immutability, but blocks creation. Pull-request-only
# bypass does not permit tag operations; actor identity/permissions need UI review.
function Rule-Bypass($RuleSet, [switch] $Tag) {
    if (-not $RuleSet.Contains('bypass_actors')) { return 'hidden' }
    if ($RuleSet.bypass_actors -isnot [array]) { Uncertain 'Malformed ruleset bypass settings.' }
    if (-not $RuleSet.bypass_actors.Count) { return 'none' }
    $effective = 0
    foreach ($actor in $RuleSet.bypass_actors) {
        Require-Strings $actor @('actor_type','bypass_mode')
        if ($actor.bypass_mode -cnotin @('always','pull_request','exempt')) { Uncertain 'Unsupported ruleset bypass mode.' }
        if ($Tag -and $actor.bypass_mode -ceq 'pull_request') { continue }
        $effective++
        if ($actor.actor_type -in @('RepositoryRole','OrganizationAdmin','EnterpriseRole') -and $actor.bypass_mode -in @('always','exempt')) { return 'broad' }
    }
    if (-not $effective) { return 'none' }
    'selected'
}

# Deliberately recognize only literal tag names, simple trailing-star prefixes
# and ~ALL. Complex fnmatch scopes stay manual; do not guess effective coverage.
function Tag-Pattern([string] $Pattern) {
    if ($Pattern -ceq '~ALL') { return @{ Prefix=''; Exact=$false } }
    if ($Pattern -cmatch '^refs/tags/([A-Za-z0-9._-]+)(\*)?$') { return @{ Prefix=$Matches[1]; Exact=(-not $Matches.ContainsKey(2)) } }
    $null
}
function Tag-Scope($Conditions) {
    Require-Fields $Conditions @('include','exclude')
    if ($Conditions.include -isnot [array] -or $Conditions.exclude -isnot [array]) { Uncertain 'Malformed tag ruleset conditions.' }
    $includes = @(); $excludes = @(); $unknownInclude = $false; $unknownExclude = $false
    foreach ($kind in @('include','exclude')) {
        foreach ($pattern in $Conditions[$kind]) {
            if ($pattern -isnot [string]) { Uncertain 'Malformed tag pattern.' }
            $scope = Tag-Pattern $pattern
            if ($kind -ceq 'include') { if ($null -eq $scope) { $unknownInclude=$true } else { $includes += $scope } }
            else { if ($null -eq $scope) { $unknownExclude=$true } else { $excludes += $scope } }
        }
    }
    $prefix = $ReleaseTagPattern.TrimEnd('*')
    # An exclusion covering v* makes every include irrelevant to release tags.
    foreach ($exclude in $excludes) {
        if (-not $exclude.Exact -and $prefix.StartsWith($exclude.Prefix,[StringComparison]::Ordinal)) { return 'none' }
    }
    $partial = $false; $unknown = $unknownInclude
    foreach ($include in $includes) {
        if ($include.Exact) {
            if (-not $include.Prefix.StartsWith($prefix,[StringComparison]::Ordinal)) { continue }
        } elseif ($prefix.StartsWith($include.Prefix,[StringComparison]::Ordinal)) { $include = @{Prefix=$prefix;Exact=$false} }
        elseif (-not $include.Prefix.StartsWith($prefix,[StringComparison]::Ordinal)) { continue }
        $excluded = $false; $overlap = $unknownExclude
        foreach ($exclude in $excludes) {
            if ((-not $exclude.Exact -and $include.Prefix.StartsWith($exclude.Prefix,[StringComparison]::Ordinal)) -or
                ($include.Exact -and $include.Prefix -ceq $exclude.Prefix)) { $excluded=$true; break }
            if (-not $include.Exact -and $exclude.Prefix.StartsWith($include.Prefix,[StringComparison]::Ordinal)) { $overlap=$true }
        }
        if ($excluded) { continue }
        if ($overlap) { $unknown=$true; continue }
        if (-not $include.Exact -and $include.Prefix -ceq $prefix) { return 'full' }
        $partial=$true
    }
    if ($partial) { return 'partial' }
    if ($unknown) { return 'unknown' }
    'none'
}
function Check-Controls([string[]] $Required, [string[]] $Present, [string[]] $Enforced, [bool] $Complete, [string[]] $Notes = @(), [string[]] $Bypassed = @(), [string[]] $UnknownBypass = @()) {
    $missing = @(); $manual = @()
    foreach ($control in $Required) {
        if ($control -in $Enforced) { continue }
        if ($control -notin $Present -and $Complete) { $missing += "Missing enforced $control restriction." }
        elseif ($Complete -and $control -in $Bypassed -and $control -notin $UnknownBypass) { $missing += "Broad administrator/role bypass defeats the $control restriction." }
        else { $manual += "Confirm $control enforcement and bypass in GitHub." }
    }
    if ($manual.Count) { $manual += $Notes }
    Observation -Missing $missing -Manual $manual -Confirmed 'Required restrictions and observable bypass confirmed.'
}

$privateExemption=$false
$optInNote=''
if ($env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID) {
    try {
        $privateExemption=Test-ClcPrivateRefExemption $repository ([Environment]::GetEnvironmentVariables()) {
            param($method,$path)
            return ,(Read-GitHub $path).Data
        }
        if (-not $privateExemption) { $optInNote='Strict checks apply. Verify the opt-in ID and current private repository identity in GitHub or with the clc-github-policies PrivateDeployment audit.' }
    } catch [IO.InvalidDataException] {
        $optInNote='Strict checks apply. Private repository verification failed. ' + $_.Exception.Message
    }
}

Add-Category 'Branch protection' '3-protect-master' "$repoUrl/settings/rules" 'Repository Settings > Rules > Rulesets / Settings > Branches' 'Existing integration branch; nonempty required status checks; force pushes and deletion restricted; no defeating bypass.' {
    $branches = Read-List "$repoPath/branches"
    foreach ($branch in $branches) { Require-Strings $branch @('name'); Require-Bools $branch @('protected') }
    $branchMatches = @($branches | Where-Object { $_.name -ceq $IntegrationBranch })
    if (-not $branchMatches.Count) { return Observation -Missing "Integration branch $IntegrationBranch does not exist." }
    if ($branchMatches.Count -ne 1) { Uncertain 'Contradictory branch list.' }
    if ($privateExemption -and $IntegrationBranch -ceq 'master' -and -not $branchMatches[0].protected) {
        return Observation -Manual 'Accepted private repository exemption. GitHub reports master is unprotected. Confirm trusted contributors and runner access.'
    }
    $present = @(); $enforced = @(); $classicComplete = $false; $rulesComplete = $false
    $notes = @(); $bypassed = @(); $unknownBypass = @()
    try {
        $classic = (Read-GitHub "$repoPath/branches/$([uri]::EscapeDataString($IntegrationBranch))/protection").Data
        Require-Fields $classic @('enforce_admins','allow_force_pushes','allow_deletions')
        foreach ($name in @('enforce_admins','allow_force_pushes','allow_deletions')) { Require-Bools $classic[$name] @('enabled') }
        if (-not $classic.Contains('required_status_checks')) { Uncertain 'Classic required checks unavailable.' }
        if ($classic.required_status_checks) {
            Require-Fields $classic.required_status_checks @('contexts','checks')
            if ($classic.required_status_checks.contexts -isnot [array] -or $classic.required_status_checks.checks -isnot [array]) { Uncertain 'Malformed required checks.' }
            foreach ($context in $classic.required_status_checks.contexts) { if ($context -isnot [string] -or [string]::IsNullOrWhiteSpace($context)) { Uncertain 'Malformed required status-check context.' } }
            foreach ($check in $classic.required_status_checks.checks) { Require-Strings $check @('context') }
            if ($classic.required_status_checks.contexts.Count -or $classic.required_status_checks.checks.Count) { $present += 'status checks' }
        }
        if (-not $classic.allow_force_pushes.enabled) { $present += 'force push' }
        if (-not $classic.allow_deletions.enabled) { $present += 'deletion' }
        if ($classic.enforce_admins.enabled) { $enforced += $present } else { $bypassed += $present }
        $classicComplete = $true
    } catch [IO.InvalidDataException] { $notes += 'Classic protection: ' + $_.Exception.Message } # Rules can independently supply all controls.
    try {
        $rules = Read-List "$repoPath/rules/branches/$([uri]::EscapeDataString($IntegrationBranch))"
        $cache = @{}
        foreach ($rule in $rules) {
            Require-Strings $rule @('type'); Require-Fields $rule @('ruleset_id')
            $control = switch ($rule.type) { 'required_status_checks' { 'status checks' }; 'non_fast_forward' { 'force push' }; 'deletion' { 'deletion' } }
            if (-not $control) { continue }
            if ($control -eq 'status checks') {
                Require-Fields $rule @('parameters'); Require-Fields $rule.parameters @('required_status_checks')
                if ($rule.parameters.required_status_checks -isnot [array]) { Uncertain 'Malformed ruleset status checks.' }
                foreach ($check in $rule.parameters.required_status_checks) { Require-Strings $check @('context') }
                if (-not $rule.parameters.required_status_checks.Count) { continue }
            }
            $present += $control
            $id = [string]$rule.ruleset_id
            if ($id -notmatch '^[1-9][0-9]*$') { Uncertain 'Malformed ruleset identity.' }
            if (-not $cache.Contains($id)) { $cache[$id] = (Read-GitHub "$repoPath/rulesets/$id").Data }
            Require-Fields $cache[$id] @('id','enforcement','target')
            if ($cache[$id].id -ne $rule.ruleset_id -or $cache[$id].enforcement -cne 'active' -or $cache[$id].target -cne 'branch') { Uncertain 'Contradictory effective branch rules.' }
            switch (Rule-Bypass $cache[$id]) {
                'none' { $enforced += $control }
                'broad' { $bypassed += $control }
                default { $unknownBypass += $control }
            }
        }
        $rulesComplete = $true
    } catch [IO.InvalidDataException] { $notes += 'Effective rules: ' + $_.Exception.Message }
    if (-not $branchMatches[0].protected -and $enforced.Count) { Uncertain 'Branch protection indicator contradicts observed controls.' }
    if (-not $branchMatches[0].protected -and $rulesComplete -and -not $present.Count) { return Observation -Missing "Integration branch $IntegrationBranch has no effective branch protection." }
    Check-Controls @('status checks','force push','deletion') $present $enforced ($classicComplete -and $rulesComplete) $notes $bypassed $unknownBypass
}

Add-Category 'Tag protection' '2-protect-release-tags' "$repoUrl/settings/rules" 'Repository Settings > Rules > Rulesets > release-tag rules' "Active creation restriction covering $ReleaseTagPattern with designated creator bypass; independent update/deletion restrictions without routine release-actor bypass." {
    $sets = Read-List "$repoPath/rulesets?includes_parents=true&targets=tag"
    if ($privateExemption -and -not $sets.Count) {
        return Observation -Manual 'Accepted private repository exemption. No tag rulesets were returned. Confirm release actor access.'
    }
    $present = @(); $enforced = @(); $complete = $true; $bypassed = @(); $unknownBypass = @(); $creatorBypass = @()
    $protectionSets = @{ update=0; deletion=0 }
    $missing = @(); $manual = @(); $notes = @()
    foreach ($set in $sets) {
        try {
            Require-Fields $set @('id')
            if ([string]$set.id -notmatch '^[1-9][0-9]*$') { Uncertain 'Unrecognized ruleset identity.' }
            $detail = (Read-GitHub "$repoPath/rulesets/$($set.id)").Data
            Require-Fields $detail @('id'); Require-Strings $detail @('target','enforcement')
            if ($detail.id -ne $set.id -or $detail.target -cne 'tag') { Uncertain 'Contradictory tag ruleset.' }
            if ($detail.enforcement -cin @('disabled','evaluate')) { continue }
            if ($detail.enforcement -cne 'active') { Uncertain 'Unrecognized ruleset enforcement.' }
            Require-Fields $detail @('conditions','rules'); Require-Fields $detail.conditions @('ref_name')
            if ($detail.rules -isnot [array]) { Uncertain 'Malformed tag ruleset rules.' }
            $scope = Tag-Scope $detail.conditions.ref_name
            if ($scope -ceq 'none') { continue }
            if ($scope -cne 'full') { $complete=$false; $notes += 'Review overlapping tag scopes and exclusions across all rulesets.' }
            if ($scope -ceq 'unknown') { continue }
            $types = @($detail.rules | ForEach-Object { Require-Strings $_ @('type'); $_.type })
            $bypass = Rule-Bypass $detail -Tag
            if ('creation' -in $types -and $bypass -ceq 'none') {
                # Every applicable creation rule must admit the creator. Another
                # ruleset's bypass cannot override this full or partial blocker.
                $missing += "Active creation restriction in ruleset $($set.id) has no tag-creation bypass and blocks all matching release tag creation."
            }
            if ($scope -cne 'full') { continue }
            foreach ($type in @('creation','update','deletion')) {
                if ($type -notin $types) { continue }
                $present += $type
                if ($type -ceq 'creation') { continue }
                $protectionSets[$type]++
                if ($bypass -ceq 'none') { $enforced += $type }
                elseif ($bypass -ceq 'broad') { $bypassed += $type }
                else { $unknownBypass += $type }
                if ('creation' -in $types -and $bypass -cin @('selected','broad')) { $creatorBypass += $type }
            }
        } catch [IO.InvalidDataException] { $complete=$false; $notes += $_.Exception.Message }
    }
    if ('creation' -notin $present -and $complete) { $missing += 'Missing enforced creation restriction covering release tags.' }
    else { $manual += 'Confirm designated release creators have usable tag-creation bypass through every applicable repository and inherited organization ruleset; the API cannot establish exact permitted creators and effective permissions.' }
    foreach ($control in @('update','deletion')) {
        if ($control -in $enforced) { continue }
        if ($control -notin $present -and $complete) { $missing += "Missing independently enforced $control restriction." }
        elseif ($control -in $creatorBypass -and $complete -and $protectionSets[$control] -eq 1) { $missing += "Creation bypass also permits $control; add independent protection without routine release-actor bypass." }
        elseif ($control -in $bypassed -and $complete -and $control -notin $unknownBypass) { $missing += "Broad administrator/role bypass defeats the $control restriction." }
        else { $manual += "Confirm independent $control enforcement without routine release-actor bypass in GitHub." }
    }
    if ('update' -in $enforced -and 'deletion' -in $enforced) { $manual += 'Independent update/deletion restrictions without tag bypass are visible.' }
    Observation -Missing $missing -Manual ($manual + $notes)
}

Add-Category 'Restrict actors' '1-restrict-github-actions' "$repoUrl/settings/actions/policies" 'Repository Settings > Actions > Policies > Restrict actors' 'An active policy covers all workflows. Allow release pushes and commissioning dispatches for an eligible human operator.' {
    Observation -Manual 'Review effective Restrict actors policies in GitHub or run the clc-github-policies Actions audit.'
}

Add-Category 'Workflow trigger' '6-configure-the-release-workflow' "$repoUrl/tree/$IntegrationBranch/.github/workflows" 'Repository > Code > .github/workflows > application release workflow' 'Version-tag push only; qualify and package before calling the pinned publication and deployment workflow; caller runs at the tag, including unmerged DEV commits.' {
    Observation -Manual 'Review the tagged consumer workflow and immutable shared pins. No workflow_run or manual release trigger; ordinary build/test jobs use hosted runners. This diagnostic does not analyze workflow code.'
}

Add-Category 'Environment' '4-create-deployment-environments' "$repoUrl/settings/environments" "Repository Settings > Environments > $EnvironmentName > Deployment branches and tags / Deployment protection rules" 'Allow commissioning from master and authorized release tags for this target.' {
    $environments = Read-List "$repoPath/environments" 'environments'
    foreach ($item in $environments) { Require-Strings $item @('name') }
    $found = @($environments | Where-Object { $_.name -ieq $EnvironmentName })
    if (-not $found.Count) { return Observation -Missing "Environment $EnvironmentName does not exist." }
    if ($found.Count -ne 1) { Uncertain 'Contradictory environment list.' }
    $environment = $found[0]
    Require-Fields $environment @('protection_rules')
    if ($environment.protection_rules -isnot [array] -or -not $environment.Contains('deployment_branch_policy')) { Uncertain 'Environment protection settings unavailable.' }
    $missing = @(); $manual = @()
    $environmentPath="$repoPath/environments/$([Uri]::EscapeDataString($EnvironmentName))"
    $policy=$environment.deployment_branch_policy
    if ($null -ne $policy) {
        Require-Bools $policy @('protected_branches','custom_branch_policies')
        if ($policy.custom_branch_policies -and -not $policy.protected_branches) {
            $policies=Read-List "$environmentPath/deployment-branch-policies" 'branch_policies' 100
            foreach ($entry in $policies) { Require-Strings $entry @('name','type') }
            $tagPattern=if ($Channel -ieq 'DEV') { 'v*.*.*-dev.*' } else { 'v*.*.*' }
            $branches=@($policies | Where-Object { $_.type -ceq 'branch' })
            $tags=@($policies | Where-Object { $_.type -ceq 'tag' })
            if (-not $branches.Count -or -not $tags.Count) {
                $missing += 'Select both a master branch rule and a release tag rule for this target.'
            } elseif ($branches.Count -ne 1 -or $tags.Count -ne 1 -or $policies.Count -ne 2 -or
                $branches[0].name -cne 'master' -or $tags[0].name -cne $tagPattern) {
                $manual += 'Verify that the custom policy admits only master and authorized release tags for this target.'
            }
        } elseif ($policy.protected_branches -eq $true) {
            $missing += 'Permit both master and release tags in the target environment policy.'
        } else {
            $manual += 'Verify that the environment allows master and the authorized release tags.'
        }
    } else {
        $missing += 'Select deployment branches and tags for this target.'
    }
    foreach ($rule in $environment.protection_rules) {
        Require-Strings $rule @('type')
        switch ($rule.type) {
            'required_reviewers' { $missing += 'Required reviewers prevent automatic tag deployment.' }
            'wait_timer' {
                Require-Fields $rule @('wait_timer')
                if (($rule.wait_timer -isnot [int] -and $rule.wait_timer -isnot [long]) -or $rule.wait_timer -lt 0 -or $rule.wait_timer -gt 43200) { Uncertain 'Malformed environment wait timer.' }
                if ($rule.wait_timer -gt 0) { $missing += 'Remove the deployment wait timer.' }
            }
            'branch_policy' { }
            default { $manual += 'Review custom environment protection behavior.' }
        }
    }
    try {
        $variables=Read-List "$environmentPath/variables" 'variables' 30
        foreach ($variable in $variables) { Require-Strings $variable @('name') }
        $accounts=@($variables | Where-Object { $_.name -ieq 'CLC_RUNTIME_ACCOUNT' })
        if ($accounts.Count) {
            Require-Fields $accounts[0] @('value')
            if ($accounts[0].value -isnot [string]) { Uncertain 'Malformed environment variable.' }
        }
        if (-not $accounts.Count -or [string]::IsNullOrWhiteSpace($accounts[0].value)) {
            $missing += 'Set CLC_RUNTIME_ACCOUNT in the target environment.'
        }
    } catch [IO.InvalidDataException] {
        $manual += 'Check CLC_RUNTIME_ACCOUNT in the target environment. ' + $_.Exception.Message
    }
    Observation -Missing $missing -Manual $manual -Confirmed "$EnvironmentName allows automatic version-tag deployment and defines CLC_RUNTIME_ACCOUNT."
}

Add-Category 'Runner group' '5-register-deployment-runners' $groupUrl "Organization Settings > Actions > Runner groups > $runnerGroup" 'Selected repository access and one online Windows x64 runner. Ask an administrator to verify the clc-github-policies organization audit.' {
    $groups = Read-List "/orgs/$owner/actions/runner-groups" 'runner_groups'
    foreach ($item in $groups) { Require-Strings $item @('name') }
    $found = @($groups | Where-Object { $_.name -ieq $runnerGroup })
    if (-not $found.Count) { return Observation -Missing "Missing organization group $runnerGroup." }
    if ($found.Count -ne 1) { return Observation -Missing "Ambiguous group name $runnerGroup. Investigate duplicate groups." }
    $group = $found[0]
    Require-Fields $group @('id')
    Require-Bools $group @('inherited')
    if ($group.inherited -or $group.name -cne $runnerGroup) { return Observation -Missing "Use the organization-owned group named exactly $runnerGroup." }
    if ([string]$group.id -cnotmatch '\A[1-9][0-9]*\z') { Uncertain 'Malformed runner group ID.' }
    $path = "/orgs/$owner/actions/runner-groups/$($group.id)"
    $missing = @()
    $manual = @()
    $evidence = @()
    try {
        Require-Strings $group @('visibility')
        if ($group.visibility -cin 'all','private') {
            $missing += 'Group access is too broad. Select individual repositories.'
        } elseif ($group.visibility -ceq 'selected') {
            $repos = Read-List "$path/repositories" 'repositories'
            foreach ($item in $repos) { Require-Strings $item @('full_name') }
            $selected = @($repos | Where-Object { $_.full_name -ieq $repository })
            if (-not $selected.Count) {
                $missing += 'Application repository is missing from the group allowlist.'
            } else {
                Require-Fields $selected[0] @('id')
                if ($selected.Count -ne 1 -or [string]$selected[0].id -cne $env:GITHUB_REPOSITORY_ID) { Uncertain 'Confirm selected repository identity.' }
                Require-Bools $selected[0] @('private')
                if ($selected[0].Contains('visibility')) {
                    Require-Strings $selected[0] @('visibility')
                    if ($selected[0].visibility -cnotin 'private','public' -or
                        $selected[0].private -ne ($selected[0].visibility -ceq 'private')) {
                        Uncertain 'Confirm selected repository visibility.'
                    }
                }
                $evidence += "$runnerGroup selects this repository."
                if (-not $selected[0].private) {
                    Require-Bools $group @('allows_public_repositories')
                    if (-not $group.allows_public_repositories) { $missing += 'Group blocks this public repository.' }
                }
            }
        } else { Uncertain 'Unknown repository access policy.' }
    } catch [IO.InvalidDataException] { $manual += 'Check repository access. ' + $_.Exception.Message }

    # Group-only routing makes every member eligible, even if it is currently busy or offline.
    try {
        $runners = Read-List "$path/runners" 'runners'
        if (-not $runners.Count) { $missing += 'No self-hosted runner in this group. Register one Windows x64 service on the designated server.' }
        elseif ($runners.Count -gt 1) { $missing += 'Multiple self-hosted runners. Investigate ambiguous routing.' }
        else {
            $runner = $runners[0]
            Require-Strings $runner @('status','os')
            if ($runner.status -ceq 'offline') { $missing += 'The deployment runner is offline.' }
            elseif ($runner.status -cne 'online') { $manual += 'Check runner status.' }
            if ($runner.os -ine 'windows') { $missing += 'Runner OS is not Windows.' }
            Require-Bools $runner @('busy')
            Require-Fields $runner @('labels')
            if ($runner.labels -isnot [array]) { Uncertain 'Malformed runner labels.' }
            foreach ($label in $runner.labels) { Require-Strings $label @('name','type') }
            $defaults = @($runner.labels | Where-Object type -CEQ 'read-only' | ForEach-Object { $_.name })
            $arch = @($defaults | Where-Object { $_ -in 'X64','ARM64','ARM','X86' })
            if ($arch.Count -ne 1) { $manual += 'Confirm runner architecture. Default architecture evidence is missing or ambiguous.' }
            elseif ($arch[0] -ine 'X64') { $missing += 'Runner architecture is not x64.' }
            elseif ('self-hosted' -notin $defaults -or 'Windows' -notin $defaults) { $manual += 'Confirm self-hosted and Windows default labels.' }
            elseif ($runner.status -ceq 'online' -and $runner.os -ieq 'windows') {
                $evidence += 'One online Windows x64 runner.'
                if ($runner.busy) { $evidence += 'Runner is busy.' }
            }
        }
    } catch [IO.InvalidDataException] { $manual += 'Check group runners. ' + $_.Exception.Message }
    # One channel per invocation. Only the first hosted page can establish non-support.
    try {
        $capability = Get-HostedCapability
        if ($capability -eq 'Free') {
            $evidence += 'GitHub-hosted larger runners are not applicable on the verified Free plan.'
        } else {
            $hosted = Read-List "$path/hosted-runners" 'runners'
            if ($hosted.Count) { $missing += 'Investigate unexpected GitHub-hosted runners in this group.' }
        }
    } catch [IO.InvalidDataException] {
        if ($_.Exception.Data['HostedUnsupported'] -and $capability -eq 'Unknown') {
            $evidence += 'GitHub reports that hosted runners are unsupported for this organization.'
        } else { $manual += 'Check for additional hosted runners. ' + $_.Exception.Message }
    }
    $evidence += 'Confirm effective workflow restrictions separately.'
    Observation -Missing $missing -Manual $manual -Evidence $evidence
}

if ($CheckReleaseImmutability) {
    Add-Category 'Release immutability' '2-protect-release-tags' "$repoUrl/settings#releases" 'Repository Settings > General > Releases > Release immutability' 'Verify repository or owner enforcement with the clc-github-policies ImmutableReleases audit or in GitHub.' {
        $setting = (Read-GitHub "$repoPath/immutable-releases").Data
        Require-Bools $setting @('enabled','enforced_by_owner')
        if (-not $setting.enabled -and $setting.enforced_by_owner) { Uncertain 'Contradictory immutability settings.' }
        if (-not $setting.enabled) { return Observation -Missing 'Release immutability is not enabled. Enable it before publication and repeat the audit.' }
        Observation -Confirmed 'Repository release immutability is enabled.'
    }
}

function Escape-Markdown([string] $Value) {
    $encoded = [Net.WebUtility]::HtmlEncode($Value)
    [regex]::Replace($encoded, '[\\`*{}_\[\]()|#!~\r\n]', { param($match) '&#' + [int][char]$match.Value[0] + ';' })
}
$configured = @($rows | Where-Object Status -CEQ 'CONFIGURED').Count
$needs = @($rows | Where-Object Status -CEQ 'NEEDS CONFIGURATION').Count
$manual = @($rows | Where-Object Status -CEQ 'CHECK MANUALLY').Count
$status = if ($needs) { 'NEEDS CONFIGURATION' } elseif ($manual) { 'CHECK MANUALLY' } else { 'CONFIGURED' }
$summary = [Collections.Generic.List[string]]::new()
$summary.Add('# GitHub Deployment Setup')
$summary.Add('')
foreach ($item in @(@('Repository',$repository),@('Branch',$IntegrationBranch),@('Environment',$EnvironmentName),@('Runner group',$runnerGroup))) { $summary.Add("$($item[0]): $(Escape-Markdown $item[1])  ") }
$summary.Add('')
if ($optInNote) { $summary.Add((Escape-Markdown $optInNote)) }
$summary.Add("Overall: **$status**  ")
$summary.Add("Configured: $configured | Needs configuration: $needs | Check manually: $manual")
$summary.Add('')
$summary.Add('| Status | Setting | Details |')
$summary.Add('| --- | --- | --- |')
foreach ($row in $rows) {
    $details = Escape-Markdown $row.Details
    if ($row.Status -cne 'CONFIGURED') { $details += ' Expected: ' + (Escape-Markdown $row.Expected) + ' GitHub UI: ' + (Escape-Markdown $row.Navigation) + ". [Open settings]($($row.Url))." }
    $summary.Add("| $($row.Status) | [$($row.Name)]($($row.Guide)) | $details |")
}
$summary.Add('')
$summary.Add('Optional GitHub configuration diagnostic. Follow the setup guide to initialize, configure and validate each host. Server and application owners coordinate live IIS acceptance.')
$text = ($summary -join "`n") + "`n"
if ($env:GITHUB_STEP_SUMMARY) { [IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY,$text) }
if ($env:GITHUB_OUTPUT) {
    [IO.File]::AppendAllText($env:GITHUB_OUTPUT,"status=$status`nconfigured_count=$configured`nneeds_configuration_count=$needs`nmanual_count=$manual`n")
}
$text
