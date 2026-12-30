BeforeAll {
    $checker = Join-Path $PSScriptRoot '../Check-GitHubSetup.ps1'
    $repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
    function New-ApiFixture {
        $base = '/repos/example-org/example'
        @{
            "$base/branches?per_page=100&page=1" = @(@{name='master';protected=$true})
            "$base/branches/master/protection" = @{enforce_admins=@{enabled=$true};allow_force_pushes=@{enabled=$false};allow_deletions=@{enabled=$false};required_status_checks=@{contexts=@('build');checks=@()}}
            "$base/rules/branches/master?per_page=100&page=1" = @()
            "$base/rulesets?includes_parents=true&targets=tag&per_page=100&page=1" = @(@{id=1;name='release creators';source_type='Repository';source='example-org/example';enforcement='active'},@{id=3;name='immutable release tags';source_type='Repository';source='example-org/example';enforcement='active'})
            "$base/rulesets/1" = @{id=1;target='tag';enforcement='active';bypass_actors=@(@{actor_id=42;actor_type='Team';bypass_mode='always'});conditions=@{ref_name=@{include=@('refs/tags/v*');exclude=@()}};rules=@(@{type='creation'})}
            "$base/rulesets/3" = @{id=3;target='tag';enforcement='active';bypass_actors=@();conditions=@{ref_name=@{include=@('refs/tags/v*');exclude=@()}};rules=@(@{type='update'},@{type='deletion'})}
            "$base/environments?per_page=100&page=1" = @{total_count=1;environments=@(@{name='example-dev';deployment_branch_policy=@{protected_branches=$false;custom_branch_policies=$true};protection_rules=@(@{type='branch_policy'})})}
            '/orgs/example-org' = @{login='example-org';type='Organization'}
            '/orgs/example-org/actions/runner-groups?per_page=100&page=1' = @{total_count=1;runner_groups=@(@{id=5;name='clc-deployment-dev';inherited=$false;visibility='selected';allows_public_repositories=$false})}
            '/orgs/example-org/actions/runner-groups/5/repositories?per_page=100&page=1' = @{total_count=1;repositories=@(@{id=123;full_name='example-org/example';private=$true})}
            '/orgs/example-org/actions/runner-groups/5/runners?per_page=100&page=1' = @{total_count=1;runners=@(@{
                id=7;status='online';busy=$false;os='windows'
                labels=@('X64','Windows','self-hosted' | ForEach-Object { @{name=$_;type='read-only'} })
            })}
            '/orgs/example-org/actions/runner-groups/5/hosted-runners?per_page=100&page=1' = @{total_count=0;runners=@()}
            $base = @{id=123;full_name='example-org/example';private=$true;visibility='private'}
            "$base/environments/example-dev/deployment-branch-policies?per_page=100&page=1" = @{total_count=2;branch_policies=@(@{type='branch';name='master'},@{type='tag';name='v*.*.*-dev.*'})}
            "$base/environments/example-production/deployment-branch-policies?per_page=100&page=1" = @{total_count=2;branch_policies=@(@{type='branch';name='master'},@{type='tag';name='v*.*.*'})}
            "$base/environments/example-dev/variables?per_page=30&page=1" = @{total_count=1;variables=@(@{name='CLC_RUNTIME_ACCOUNT';value='PRIVATE-DO-NOT-PRINT'})}
            "$base/environments/example-production/variables?per_page=30&page=1" = @{total_count=1;variables=@(@{name='CLC_RUNTIME_ACCOUNT';value='PRIVATE-DO-NOT-PRINT'})}
            "$base/immutable-releases" = @{enabled=$true;enforced_by_owner=$false}
        }
    }
    function Add-TagFixture([int] $Id, [string[]] $Types, [object[]] $Bypass = @(), [string[]] $Include = @('refs/tags/v*'), [string[]] $Exclude = @(), [string] $Source = 'Repository') {
        $global:GitHubSetupTest.Api['/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=1'] += @{id=$Id;source_type=$Source;enforcement='active'}
        $global:GitHubSetupTest.Api["/repos/example-org/example/rulesets/$Id"] = @{id=$Id;target='tag';enforcement='active';bypass_actors=$Bypass;conditions=@{ref_name=@{include=$Include;exclude=$Exclude}};rules=@($Types | ForEach-Object { @{type=$_} })}
    }
    function Invoke-Check([hashtable] $Overrides = @{}) {
        $parameters = @{ApplicationId='example'}
        foreach ($key in $Overrides.Keys) { $parameters[$key] = $Overrides[$key] }
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary.md'
        $env:GITHUB_OUTPUT = Join-Path $TestDrive 'outputs.txt'
        [IO.File]::WriteAllText($env:GITHUB_STEP_SUMMARY,'')
        [IO.File]::WriteAllText($env:GITHUB_OUTPUT,'')
        $summary = & $checker @parameters
        $outputs = ConvertFrom-StringData ([IO.File]::ReadAllText($env:GITHUB_OUTPUT))
        @{Summary=$summary;Outputs=$outputs;File=[IO.File]::ReadAllText($env:GITHUB_STEP_SUMMARY)}
    }
    function Row($Result,[string] $Name) { @($Result.Summary -split "`n" | Where-Object { $_ -match ('\| \[' + [regex]::Escape($Name) + '\]') })[0] }
    $savedEnvironment = @{}
    foreach ($name in @('GITHUB_REPOSITORY_ID','CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID','GITHUB_REPOSITORY','GITHUB_SERVER_URL','GITHUB_TOKEN','CLC_INSPECTION_TOKEN','GITHUB_STEP_SUMMARY','GITHUB_OUTPUT')) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }
}
AfterAll {
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name,$savedEnvironment[$name]) }
    Remove-Variable GitHubSetupTest -Scope Global -ErrorAction SilentlyContinue
}

Describe 'GitHub setup inspection' {
    BeforeEach {
        $errors=@{}
        $global:GitHubSetupTest = @{Api=(New-ApiFixture);HttpStatus=@{};Errors=$errors;NextPages=@{};SeenHeaders=[Collections.Generic.List[string]]::new()}
        $api=$global:GitHubSetupTest.Api; $httpStatus=$global:GitHubSetupTest.HttpStatus
        $nextPages=$global:GitHubSetupTest.NextPages; $seenHeaders=$global:GitHubSetupTest.SeenHeaders
        $env:GITHUB_REPOSITORY_ID='123'; $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID=''
        $base='/repos/example-org/example'
        $org='/orgs/example-org'
        $unsupported='{"message":"GitHub hosted runners are not supported for this organization","status":"404"}'
        $groupsPath="$org/actions/runner-groups?per_page=100&page=1"
        $group=$api[$groupsPath].runner_groups[0]
        $repoAccess='/orgs/example-org/actions/runner-groups/5/repositories?per_page=100&page=1'
        $members='/orgs/example-org/actions/runner-groups/5/runners?per_page=100&page=1'
        $hosted='/orgs/example-org/actions/runner-groups/5/hosted-runners?per_page=100&page=1'
        $errors[$hosted]=$unsupported
        $tagList="$base/rulesets?includes_parents=true&targets=tag&per_page=100&page=1"
        $env:GITHUB_REPOSITORY='example-org/example'; $env:GITHUB_SERVER_URL='https://github.com'
        $env:GITHUB_TOKEN='DEFAULT-TEST-TOKEN'; $env:CLC_INSPECTION_TOKEN=''
        Mock Invoke-WebRequest {
            param($Uri,$Method,$Headers,$MaximumRedirection,$ConnectionTimeoutSeconds,$OperationTimeoutSeconds)
            $Method | Should -Be 'Get'; $MaximumRedirection | Should -Be 0
            $ConnectionTimeoutSeconds | Should -Be 20; $OperationTimeoutSeconds | Should -Be 20
            ([uri]$Uri).Host | Should -Be 'api.github.com'
            $global:GitHubSetupTest.SeenHeaders.Add($Headers.Authorization)
            $path = ([uri]$Uri).PathAndQuery
            $api=$global:GitHubSetupTest.Api; $httpStatus=$global:GitHubSetupTest.HttpStatus; $nextPages=$global:GitHubSetupTest.NextPages
            if ($httpStatus[$path] -eq 'timeout') { throw [TimeoutException]::new('PRIVATE-TIMEOUT') }
            if ($httpStatus.Contains($path)) { return @{StatusCode=$httpStatus[$path];Content=($global:GitHubSetupTest.Errors[$path] ?? 'PRIVATE-ERROR-DO-NOT-PRINT');Headers=@{}} }
            if (-not $api.Contains($path)) { throw "Unexpected mocked route: $path" }
            @{StatusCode=200;Content=(ConvertTo-Json -InputObject $api[$path] -Depth 30 -Compress);Headers=@{Link=$(if ($nextPages.Contains($path)) { '<https://api.github.com/unused>; rel="next"' } else { '' })}}
        }
    }
    It 'keeps seven concise categories and four outputs with policy inspection limits explicit' {
        $result = Invoke-Check
        $result.Outputs.status | Should -BeExactly 'CHECK MANUALLY'
        $result.Outputs.Keys.Count | Should -Be 4
        $result.Outputs.configured_count | Should -Be '4'
        $result.Outputs.needs_configuration_count | Should -Be '0'
        $result.Outputs.manual_count | Should -Be '3'
        $result.File | Should -BeExactly $result.Summary
        @($result.Summary -split "`n" | Where-Object { $_ -match '^\| (CONFIGURED|NEEDS CONFIGURATION|CHECK MANUALLY) \|' }).Count | Should -Be 7
        $result.Summary | Should -Not -Match '\[Commissioning environment\]'
        $result.Summary | Should -Not -Match 'PRIVATE-DO-NOT-PRINT|DEFAULT-TEST-TOKEN|"total_count"|DEPLOYMENT READY'
        Write-Host $result.Summary
    }
    It 'reports accepted private exemptions separately from verified controls and unrelated findings' {
        $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'
        $api["$base/branches?per_page=100&page=1"][0].protected=$false
        $httpStatus[$tagList]=403
        $errors[$tagList]='{"message":"Upgrade to GitHub Team or make this repository public to enable this feature."}'
        $result=Invoke-Check
        $result.Outputs.needs_configuration_count | Should -Be '0'
        $result.Outputs.configured_count | Should -Be '3'
        foreach ($name in 'Branch protection','Tag protection') {
            Row $result $name | Should -Match '^\| CHECK MANUALLY.*Accepted private repository exemption'
        }
        $api[$members].runners[0].status='offline'
        $api["$base/immutable-releases"].enabled=$false
        $api["$base/environments/example-dev/variables?per_page=30&page=1"]=@{total_count=0;variables=@()}
        $result=Invoke-Check
        $result.Outputs.needs_configuration_count | Should -Be '3'
        Row $result 'Environment' | Should -Match 'NEEDS CONFIGURATION.*RUNTIME'
        Row $result 'Workflow trigger' | Should -Match 'CHECK MANUALLY'
        $result.Summary | Should -Not -Match 'PRIVATE-DO-NOT-PRINT'
    }
    It 'retains visible enforcement and blockers with opt-in' {
        $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'
        $api["$base/rulesets/1"].bypass_actors=@()
        $result=Invoke-Check
        Row $result 'Branch protection' | Should -Match '^\| CONFIGURED'
        Row $result 'Tag protection' | Should -Match 'NEEDS CONFIGURATION.*blocks all'
        $api[$tagList]=@()
        $api["$base/branches?per_page=100&page=1"]=@()
        $result=Invoke-Check
        Row $result 'Branch protection' | Should -Match 'NEEDS CONFIGURATION.*does not exist'
        Row $result 'Tag protection' | Should -Match 'CHECK MANUALLY.*Accepted private'
    }
    It 'does not excuse <Case>' -ForEach @(
        @{Case='public'},@{Case='conflict'},@{Case='wrong ID'},@{Case='metadata denial'},@{Case='no opt-in'},@{Case='wrong opt-in'}
    ) {
        $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'
        switch ($Case) {
            public { $api[$base].private=$false; $api[$base].visibility='public' }
            conflict { $api[$base].visibility='public' }
            'wrong ID' { $api[$base].id=456 }
            'metadata denial' { $httpStatus[$base]=403 }
            'no opt-in' { $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='' }
            'wrong opt-in' { $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='0123' }
        }
        $api["$base/branches?per_page=100&page=1"][0].protected=$false
        $httpStatus["$base/branches/master/protection"]=404
        $api[$tagList]=@()
        $result=Invoke-Check
        $result.Outputs.needs_configuration_count | Should -Be '2'
        $result.Summary | Should -Not -Match 'Accepted private'
        if ($Case -eq 'metadata denial') { $result.Summary | Should -Match 'verification failed.*HTTP 403' }
    }
    It 'keeps generic tag error <Code> visible on eligible repositories' -ForEach @(@{Code=401},@{Code=403},@{Code=500}) {
        $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'
        $httpStatus[$tagList]=$Code
        $result=Invoke-Check
        Row $result 'Tag protection' | Should -Match "CHECK MANUALLY.*HTTP $Code"
        $result.Summary | Should -Not -Match 'Accepted private|PRIVATE-ERROR'
    }
    It 'retains typed environment restrictions and independent variable diagnostics' {
        $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'
        $httpStatus["$base/environments/example-dev/variables?per_page=30&page=1"]=403
        Row (Invoke-Check) 'Environment' | Should -Match 'CHECK MANUALLY.*HTTP 403'
        $api["$base/environments/example-dev/deployment-branch-policies?per_page=100&page=1"].branch_policies[1].type='branch'
        Row (Invoke-Check) 'Environment' | Should -Match 'NEEDS CONFIGURATION.*tag rule.*HTTP 403'
        $api["$base/environments?per_page=100&page=1"].environments[0].deployment_branch_policy=$null
        Row (Invoke-Check) 'Environment' | Should -Match 'NEEDS CONFIGURATION.*Select deployment'
    }
    It 'reports missing branch controls: <Control>' -ForEach @(@{Control='checks'},@{Control='force push'},@{Control='deletion'}) {
        $classic = $api['/repos/example-org/example/branches/master/protection']
        switch ($Control) { 'checks' { $classic.required_status_checks=$null }; 'force push' { $classic.allow_force_pushes.enabled=$true }; 'deletion' { $classic.allow_deletions.enabled=$true } }
        Row (Invoke-Check) 'Branch protection' | Should -Match 'NEEDS CONFIGURATION.*Missing enforced'
    }
    It 'supports active effective branch rules, while treating hidden bypass as manual' {
        $httpStatus['/repos/example-org/example/branches/master/protection']=403
        $api['/repos/example-org/example/rules/branches/master?per_page=100&page=1']=@(@{type='required_status_checks';ruleset_id=2;parameters=@{required_status_checks=@(@{context='build'})}},@{type='non_fast_forward';ruleset_id=2},@{type='deletion';ruleset_id=2})
        $api['/repos/example-org/example/rulesets/2']=@{id=2;target='branch';enforcement='active';bypass_actors=@()}
        Row (Invoke-Check) 'Branch protection' | Should -Match 'CONFIGURED'
        $api['/repos/example-org/example/rulesets/2'].Remove('bypass_actors')
        Row (Invoke-Check) 'Branch protection' | Should -Match 'CHECK MANUALLY.*bypass'
    }
    It 'preserves branch API denial reasons and confirms an explicitly unprotected branch' {
        $httpStatus['/repos/example-org/example/branches/master/protection']=404
        Row (Invoke-Check) 'Branch protection' | Should -Match 'CHECK MANUALLY.*Classic protection: GitHub HTTP 404'
        $api['/repos/example-org/example/branches?per_page=100&page=1'][0].protected=$false
        Row (Invoke-Check) 'Branch protection' | Should -Match 'NEEDS CONFIGURATION.*no effective branch protection'
    }
    It 'treats malformed classic and ruleset check contexts as missing evidence' {
        $classic=$api['/repos/example-org/example/branches/master/protection']
        $classic.required_status_checks.contexts=@('')
        Row (Invoke-Check) 'Branch protection' | Should -Match 'CHECK MANUALLY.*Malformed required status-check context'
        $classic.required_status_checks.contexts=@(); $classic.required_status_checks.checks=@(@{})
        Row (Invoke-Check) 'Branch protection' | Should -Match 'CHECK MANUALLY.*fields are unavailable'
        $api['/repos/example-org/example/rules/branches/master?per_page=100&page=1']=@(@{type='required_status_checks';ruleset_id=2;parameters=@{required_status_checks=@(@{})}})
        Row (Invoke-Check) 'Branch protection' | Should -Match 'CHECK MANUALLY.*Effective rules: Required API fields'
    }
    It 'reports known broad branch bypass' {
        $api['/repos/example-org/example/branches/master/protection'].enforce_admins.enabled=$false
        Row (Invoke-Check) 'Branch protection' | Should -Match 'NEEDS CONFIGURATION.*Broad administrator/role bypass'
    }
    It 'reports missing release-tag restriction: <Control>' -ForEach @(@{Control='creation'},@{Control='update'},@{Control='deletion'}) {
        $id=if ($Control -ceq 'creation') {1} else {3}
        $set=$api["/repos/example-org/example/rulesets/$id"]; $set.rules=@($set.rules | Where-Object type -NE $Control)
        Row (Invoke-Check) 'Tag protection' | Should -Match "NEEDS CONFIGURATION.*$Control"
    }
    It 'distinguishes creator authorization from independently protected immutability' {
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| CHECK MANUALLY.*designated release creators.*exact permitted creators'
        $row | Should -Match 'Independent update/deletion restrictions without tag bypass are visible'
        $row | Should -Not -Match 'blocks all|Creation bypass also permits|Confirm independent (update|deletion)'
        $api['/repos/example-org/example/rulesets/1'].bypass_actors=@()
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| NEEDS CONFIGURATION.*no tag-creation bypass.*blocks all'
        $row | Should -Match 'Independent update/deletion restrictions without tag bypass are visible'
    }
    It 'rejects a combined no-bypass ruleset despite all three restriction types being present' {
        $set=$api['/repos/example-org/example/rulesets/1']
        $set.rules=@(@{type='creation'},@{type='update'},@{type='deletion'}); $set.bypass_actors=@()
        $api['/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=1']=@(@{id=1})
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| NEEDS CONFIGURATION.*ruleset 1 has no tag-creation bypass'
        $row | Should -Not -Match 'Missing.*restriction'
    }
    It 'requires independent protection when the same creator bypass covers all three rules: <Actor>' -ForEach @(@{Actor='Team'},@{Actor='Integration'},@{Actor='OrganizationAdmin'}) {
        $set=$api['/repos/example-org/example/rulesets/1']
        $set.rules=@(@{type='creation'},@{type='update'},@{type='deletion'})
        $set.bypass_actors=@(@{actor_id=42;actor_type=$Actor;bypass_mode='always'})
        $api['/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=1']=@(@{id=1})
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| NEEDS CONFIGURATION.*Creation bypass also permits update'
        $row | Should -Match 'Creation bypass also permits deletion'
        $row | Should -Not -Match 'no tag-creation bypass'
    }
    It 'accepts independently visible immutability while leaving creator-specific bypass manual: <Actor>/<Mode>' -ForEach @(@{Actor='Team';Mode='always'},@{Actor='Integration';Mode='always'},@{Actor='Team';Mode='exempt'},@{Actor='RepositoryRole';Mode='always'}) {
        $api['/repos/example-org/example/rulesets/1'].bypass_actors=@(@{actor_id=42;actor_type=$Actor;bypass_mode=$Mode})
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| CHECK MANUALLY.*effective permissions'
        $row | Should -Match 'Independent update/deletion restrictions without tag bypass are visible'
        $row | Should -Not -Match 'blocks all|Creation bypass also permits'
    }
    It 'does not mistake pull-request-only bypass for permission to create tags' {
        $api['/repos/example-org/example/rulesets/1'].bypass_actors[0].bypass_mode='pull_request'
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| NEEDS CONFIGURATION.*no tag-creation bypass'
        $api['/repos/example-org/example/rulesets/1'].bypass_actors+=@{actor_id=43;actor_type='Integration';bypass_mode='always'}
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*designated release creators'
    }
    It 'does not mistake hidden or partial bypass evidence for creator authority: <Kind>' -ForEach @(@{Kind='hidden'},@{Kind='null'},@{Kind='partial'},@{Kind='mode'}) {
        $set=$api['/repos/example-org/example/rulesets/1']
        switch ($Kind) {
            hidden {$set.Remove('bypass_actors')}
            null {$set.bypass_actors=$null}
            partial {$set.bypass_actors=@(@{actor_type='Team'})}
            mode {$set.bypass_actors[0].bypass_mode='unsupported'}
        }
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| CHECK MANUALLY'
        $row | Should -Not -Match 'blocks all|Creation bypass also permits'
    }
    It 'requires manual review of hidden immutability bypass despite visible creator bypass' {
        $api['/repos/example-org/example/rulesets/3'].Remove('bypass_actors')
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| CHECK MANUALLY.*Confirm independent update.*Confirm independent deletion'
        $row | Should -Not -Match 'restrictions without tag bypass are visible'
    }
    It 'retains an overlapping creation blocker regardless of source or rule order: <Source>/<First>' -ForEach @(@{Source='Repository';First=$false},@{Source='Organization';First=$false},@{Source='Organization';First=$true}) {
        Add-TagFixture 4 @('creation') -Source $Source
        $path='/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=1'
        if ($First) { $api[$path]=@($api[$path][2],$api[$path][0],$api[$path][1]) }
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| NEEDS CONFIGURATION.*ruleset 4 has no tag-creation bypass'
        $row | Should -Match 'Independent update/deletion restrictions without tag bypass are visible'
    }
    It 'detects known partial creation blockers instead of dropping narrower scopes: <Pattern>' -ForEach @(@{Pattern='refs/tags/v1*'},@{Pattern='refs/tags/v1.2.3'},@{Pattern='~ALL'}) {
        Add-TagFixture 4 @('creation') -Include @($Pattern)
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| NEEDS CONFIGURATION.*ruleset 4 has no tag-creation bypass'
    }
    It 'ignores provably disjoint or fully excluded creation blockers: <Kind>' -ForEach @(@{Kind='other-prefix'},@{Kind='case'},@{Kind='excluded'},@{Kind='narrow-excluded'},@{Kind='literal-excluded'}) {
        switch ($Kind) {
            other-prefix {Add-TagFixture 4 @('creation') -Include @('refs/tags/other*')}
            case {Add-TagFixture 4 @('creation') -Include @('refs/tags/V*')}
            excluded {Add-TagFixture 4 @('creation') -Include @('~ALL') -Exclude @('refs/tags/v*')}
            narrow-excluded {Add-TagFixture 4 @('creation') -Include @('refs/tags/v1*') -Exclude @('refs/tags/v1*')}
            literal-excluded {Add-TagFixture 4 @('creation') -Include @('refs/tags/v1.2.3') -Exclude @('refs/tags/v1.2.3')}
        }
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| CHECK MANUALLY.*designated release creators'
        $row | Should -Not -Match 'blocks all|overlapping tag scopes'
    }
    It 'keeps uncertain include/exclude coverage manual: <Kind>' -ForEach @(@{Kind='include'},@{Kind='exclude'},@{Kind='partial-exclude'}) {
        switch ($Kind) {
            include {Add-TagFixture 4 @('creation') -Include @('refs/tags/v[12]*')}
            exclude {Add-TagFixture 4 @('creation') -Exclude @('refs/tags/v[12]*')}
            partial-exclude {Add-TagFixture 4 @('creation') -Exclude @('refs/tags/v1*')}
        }
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| CHECK MANUALLY.*overlapping tag scopes and exclusions'
        $row | Should -Not -Match 'blocks all'
    }
    It 'does not infer a common permitted creator from overlapping selected-actor rulesets' {
        Add-TagFixture 4 @('creation') -Bypass @(@{actor_id=99;actor_type='Team';bypass_mode='always'}) -Source Organization
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*every applicable repository and inherited organization ruleset'
    }
    It 'retains proven blockers when another ruleset cannot be inspected: <Kind>' -ForEach @(@{Kind='hidden'},@{Kind='denied'},@{Kind='malformed'}) {
        $api['/repos/example-org/example/rulesets/1'].bypass_actors=@()
        switch ($Kind) {
            hidden {$api['/repos/example-org/example/rulesets/3'].Remove('bypass_actors')}
            denied {$httpStatus['/repos/example-org/example/rulesets/3']=403}
            malformed {$api['/repos/example-org/example/rulesets/3'].Remove('enforcement')}
        }
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| NEEDS CONFIGURATION.*ruleset 1 has no tag-creation bypass'
    }
    It 'does not let a broad or combined bypass defeat independent no-bypass immutability' {
        $set=$api['/repos/example-org/example/rulesets/1']
        $set.rules=@(@{type='creation'},@{type='update'},@{type='deletion'})
        $set.bypass_actors=@(@{actor_type='OrganizationAdmin';bypass_mode='always'})
        $row=Row (Invoke-Check) 'Tag protection'
        $row | Should -Match '^\| CHECK MANUALLY.*Independent update/deletion restrictions without tag bypass are visible'
        $row | Should -Not -Match 'Creation bypass also permits|Broad administrator/role bypass defeats'
    }
    It 'does not count inactive rules as creation authority or immutability: <Enforcement>/<Id>' -ForEach @(@{Enforcement='disabled';Id=1},@{Enforcement='evaluate';Id=1},@{Enforcement='disabled';Id=3},@{Enforcement='evaluate';Id=3}) {
        $set=$api["/repos/example-org/example/rulesets/$Id"]; $set.enforcement=$Enforcement
        $row=Row (Invoke-Check) 'Tag protection'
        if ($Id -eq 1) { $row | Should -Match '^\| NEEDS CONFIGURATION.*Missing enforced creation' }
        else { $row | Should -Match '^\| NEEDS CONFIGURATION.*Missing independently enforced update.*Missing independently enforced deletion' }
        $set.enforcement='active'
        Add-TagFixture 4 @('creation'); $api['/repos/example-org/example/rulesets/4'].enforcement=$Enforcement
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*designated release creators'
    }
    It 'evaluates tag details from documented summaries without target, including inherited rulesets' {
        $path='/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=1'
        $api[$path][0].Contains('target') | Should -BeFalse
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*designated release creators'
        $api[$path][0].source_type='Organization'; $api[$path][0].source='example-org'
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*designated release creators'
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly -ParameterFilter { $Uri -like '*rulesets?includes_parents=true&targets=tag&per_page=100&page=1' }
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly -ParameterFilter { $Uri -eq 'https://api.github.com/repos/example-org/example/rulesets/1' }
    }
    It 'does not trust summary enforcement over the authoritative detail' {
        $api['/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=1'][0].enforcement='disabled'
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*designated release creators'
    }
    It 'keeps wrong-target and missing enforcement details manual' {
        $set=$api['/repos/example-org/example/rulesets/1']; $set.target='branch'
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*Contradictory tag ruleset'
        $set.target='tag'; $set.Remove('enforcement')
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*fields are unavailable'
    }
    It 'keeps inaccessible tag details manual: <Code>' -ForEach @(@{Code=403},@{Code=404}) {
        $httpStatus['/repos/example-org/example/rulesets/1']=$Code
        Row (Invoke-Check) 'Tag protection' | Should -Match "^\| CHECK MANUALLY.*HTTP $Code"
    }
    It 'keeps incomplete tag pagination and malformed details manual' {
        $path='/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=1'
        $nextPages[$path]=$true
        $api['/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=2']=@()
        $nextPages['/repos/example-org/example/rulesets?includes_parents=true&targets=tag&per_page=100&page=2']=$true
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*Incomplete API pagination'
        $nextPages.Clear(); $api['/repos/example-org/example/rulesets/1']=@{}
        Row (Invoke-Check) 'Tag protection' | Should -Match '^\| CHECK MANUALLY.*fields are unavailable'
    }
    It 'does not accept evaluation-only tag rules, hidden bypass or complex exclusions' {
        $api['/repos/example-org/example/rulesets/1'].enforcement='evaluate'
        Row (Invoke-Check) 'Tag protection' | Should -Match 'NEEDS CONFIGURATION'
        $global:GitHubSetupTest.Api=New-ApiFixture; $api=$global:GitHubSetupTest.Api; $api['/repos/example-org/example/rulesets/1'].Remove('bypass_actors')
        Row (Invoke-Check) 'Tag protection' | Should -Match 'CHECK MANUALLY'
        $global:GitHubSetupTest.Api=New-ApiFixture; $api=$global:GitHubSetupTest.Api; $api['/repos/example-org/example/rulesets/1'].conditions.ref_name.exclude=@('refs/tags/v1*')
        Row (Invoke-Check) 'Tag protection' | Should -Match 'CHECK MANUALLY'
    }
    It 'reports only missing registration on clcdpc Free, then accepts the online <Channel> service' -ForEach @(
        @{Channel='DEV';Id=5;Count=9},@{Channel='Production';Id=6;Count=8}
    ) {
        $env:GITHUB_REPOSITORY='clcdpc/example'
        foreach ($key in @($api.Keys)) { $api[$key.Replace('example-org','clcdpc')]=$api[$key] }
        $api['/orgs/clcdpc']=@{login='CLCdpC';type='Organization';plan=@{name='Free'}}
        $prod=$group.Clone()
        $prod.id=6
        $prod.name='clc-deployment-production'
        $prod.hosted_runners_url='https://example.invalid/'
        $api[$groupsPath.Replace('example-org','clcdpc')]=@{total_count=2;runner_groups=@($group,$prod)}
        $path="/orgs/clcdpc/actions/runner-groups/$Id"
        $repos=@(@{id=123;full_name='clcdpc/example';private=$true})
        $repos+=@(2..$Count | ForEach-Object { @{id=$_;full_name="clcdpc/app-$_";private=$true} })
        $api["$path/repositories?per_page=100&page=1"]=@{total_count=$Count;repositories=$repos}
        $registration="$path/runners?per_page=100&page=1"
        $api[$registration]=@{total_count=0;runners=@()}
        $httpStatus["$path/hosted-runners?per_page=100&page=1"]=404
        $api["$base/environments?per_page=100&page=1"].environments[0].name='example-'+$Channel.ToLowerInvariant()
        $result=Invoke-Check @{Channel=$Channel}
        $row=Row $result 'Runner group'
        $row | Should -Match '^\| NEEDS CONFIGURATION.*No self-hosted runner.*Register'
        $row | Should -Not -Match 'HTTP [0-9]|Check for additional|Check repository|Check group runners'
        $result.Outputs.needs_configuration_count | Should -Be 1
        $api[$registration]=$api[$members]
        Row (Invoke-Check @{Channel=$Channel}) 'Runner group' | Should -Match '^\| CONFIGURED.*online Windows x64.*Free'
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly -ParameterFilter { ([uri]$Uri).AbsolutePath -eq '/orgs/clcdpc' }
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri -match 'hosted-runners|example\.invalid' }
    }
    It 'checks group membership without repository runner labels, variables or workflow inputs' {
        $api[$org].plan=@{name='free'}
        $api[$members].runners[0].busy=$true
        $result=Invoke-Check
        Row $result 'Runner group' | Should -Match '^\| CONFIGURED.*clc-deployment-dev.*online Windows x64'
        Row $result 'Runner group' | Should -Match 'busy'
        Should -Invoke Invoke-WebRequest -Times 0 -ParameterFilter { $Uri -match '/actions/runners|/actions/variables|/contents/|/collaborators/' }
        { Invoke-Check @{RunnerGroup='untrusted'} } | Should -Throw
        { Invoke-Check @{Channel='dev'} } | Should -Throw
    }
    It 'leaves native Restrict actors and workflow review manual with direct links' {
        $result=Invoke-Check
        Row $result 'Restrict actors' | Should -Match 'CHECK MANUALLY.*settings/actions/policies'
        Row $result 'Workflow trigger' | Should -Match 'CHECK MANUALLY.*tagged consumer workflow'
    }
    It 'reports <Kind> in the channel group' -ForEach @(
        @{Kind='wrong group';Expected='Missing organization group'}
        @{Kind='inherited';Expected='organization-owned'}
        @{Kind='duplicate';Expected='Ambiguous group'}
        @{Kind='all';Expected='too broad'}
        @{Kind='private';Expected='too broad'}
        @{Kind='missing repository';Expected='missing from the group'}
        @{Kind='public';Expected='blocks this public'}
        @{Kind='empty';Expected='No self-hosted'}
        @{Kind='multiple';Expected='ambiguous routing'}
        @{Kind='hosted';Expected='unexpected GitHub-hosted'}
        @{Kind='offline';Expected='offline'}
        @{Kind='linux';Expected='OS is not Windows'}
        @{Kind='arm';Expected='not x64'}
    ) {
        $api[$org].plan=@{name=$(if ($Kind -eq 'hosted') { 'team' } else { 'free' })}
        switch ($Kind) {
            'wrong group' { $group.name='clc-deployment-production' }
            'inherited' { $group.inherited=$true }
            'duplicate' { $api[$groupsPath].runner_groups+=@{id=6;name=$group.name}; $api[$groupsPath].total_count++ }
            'all' { $group.visibility='all' }
            'private' { $group.visibility='private' }
            'missing repository' { $api[$repoAccess].repositories[0].full_name='example-org/other' }
            'public' { $api[$repoAccess].repositories[0].private=$false }
            'empty' { $api[$members]=@{total_count=0;runners=@()} }
            'multiple' { $api[$members].runners+=@{id=8;status='offline'}; $api[$members].total_count++ }
            'hosted' { $api[$hosted]=@{total_count=1;runners=@(@{id=9})} }
            'offline' { $api[$members].runners[0].status='offline' }
            'linux' { $api[$members].runners[0].os='linux' }
            'arm' { $api[$members].runners[0].labels[0].name='ARM64' }
        }
        Row (Invoke-Check) 'Runner group' | Should -Match "^\| NEEDS CONFIGURATION.*$Expected"
    }
    It 'accepts explicit initial hosted non-support with hidden plan and <Status> status' -ForEach @(
        @{Status='"404"'},@{Status='404'}
    ) {
        $httpStatus[$hosted]=404
        $errors[$hosted]=$unsupported.Replace('"404"',$Status)
        $group.restricted_to_workflows=$true
        $row=Row (Invoke-Check) 'Runner group'
        $row | Should -Match '^\| CONFIGURED.*selects this repository.*online Windows x64.*unsupported.*workflow restrictions'
        $row | Should -Not -Match 'HTTP [0-9]|Check for additional'
        $httpStatus[$members]=404
        $errors[$members]=$unsupported
        Row (Invoke-Check) 'Runner group' | Should -Match 'CHECK MANUALLY.*group runners.*HTTP 404.*unsupported'
    }
    It 'inspects unadvertised inventory with <Kind> plan evidence' -ForEach @(
        @{Kind='team'},@{Kind='hidden'},@{Kind='denied'},@{Kind='wrong login'},@{Kind='wrong type'},
        @{Kind='array'},@{Kind='malformed'},@{Kind='duplicate'},@{Kind='missing login'}
    ) {
        $api[$org].plan=@{name='free'}
        switch ($Kind) {
            team { $api[$org].plan.name='team' }
            hidden { $api[$org].Remove('plan') }
            denied { $httpStatus[$org]=403 }
            'wrong login' { $api[$org].login='elsewhere' }
            'wrong type' { $api[$org].type='User' }
            'missing login' { $api[$org].Remove('login') }
            array { $api[$org].plan.name=@('free') }
            malformed { $httpStatus[$org]=200 }
            duplicate {
                $httpStatus[$org]=200
                $errors[$org]='{"login":"example-org","type":"Organization","plan":{"name":"team","name":"free"}}'
            }
        }
        Row (Invoke-Check) 'Runner group' | Should -Match '^\| CONFIGURED'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { ([uri]$Uri).PathAndQuery -eq $hosted }
    }
    It 'does not accept unsupported inventory for <_>' -ForEach 'team','business','enterprise' {
        $api[$org].plan=@{name=$_}
        $httpStatus[$hosted]=404
        Row (Invoke-Check) 'Runner group' | Should -Match 'CHECK MANUALLY.*HTTP 404'
    }
    It 'reports organization authentication or rate limiting (HTTP <_>)' -ForEach 401,429 {
        $httpStatus[$org]=$_
        Row (Invoke-Check) 'Runner group' | Should -Match "CHECK MANUALLY.*HTTP $_.*online Windows x64"
    }
    It 'keeps hosted <Kind> unresolved without losing membership, runner or workflow evidence' -ForEach @(
        @{Kind='generic';Code=404},@{Kind='wrong HTTP';Code=403},@{Kind='authentication';Code=401},
        @{Kind='rate limit';Code=429},@{Kind='server';Code=503},@{Kind='timeout';Code='timeout'},
        @{Kind='malformed JSON';Code=200},@{Kind='missing total';Code=200},@{Kind='incomplete';Code=200},
        @{Kind='wrong status';Code=404},@{Kind='missing status';Code=404},@{Kind='array';Code=404},
        @{Kind='duplicate';Code=404},@{Kind='oversize';Code=404},@{Kind='ambiguous';Code=404},
        @{Kind='network';Code=0},@{Kind='conflicting inventory';Code=404},@{Kind='malformed denial';Code=404}
        @{Kind='duplicate inventory';Code=200},@{Kind='trailing comma';Code=200}
    ) {
        $httpStatus[$hosted]=$Code
        switch ($Kind) {
            generic { $errors[$hosted]='{"message":"Not Found","status":"404"}' }
            'malformed JSON' { $errors[$hosted]='{PRIVATE-RESPONSE' }
            'missing total' { $errors[$hosted]='{"runners":[]}' }
            incomplete { $errors[$hosted]='{"total_count":1,"runners":[]}' }
            'wrong status' { $errors[$hosted]=$unsupported.Replace('"404"','"403"') }
            'missing status' { $errors[$hosted]=$unsupported.Replace(',"status":"404"','') }
            array { $errors[$hosted]="[$unsupported]" }
            duplicate { $errors[$hosted]=$unsupported.Replace('{"message"','{"message":"Not Found","message"') }
            oversize { $errors[$hosted]=$unsupported.PadRight(65537) }
            ambiguous { $errors[$hosted]=$unsupported.Replace('organization','organization PRIVATE-DETAIL') }
            'conflicting inventory' { $errors[$hosted]=$unsupported.Replace('{','{"total_count":1,') }
            'malformed denial' { $errors[$hosted]=$unsupported.TrimEnd('}') }
            'duplicate inventory' { $errors[$hosted]='{"total_count":1,"runners":[{"id":4}],"total_count":0,"runners":[]}' }
            'trailing comma' { $errors[$hosted]='{"total_count":0,"runners":[],}' }
            network { $httpStatus.Remove($hosted); $api.Remove($hosted) }
        }
        $row=Row (Invoke-Check) 'Runner group'
        $row | Should -Match '^\| CHECK MANUALLY.*additional hosted runners.*selects this repository.*online Windows x64.*workflow restrictions'
        $row | Should -Not -Match 'PRIVATE-|DEFAULT-TEST-TOKEN|unsupported for this organization'
    }
    It 'rejects a later unsupported page after hosted capacity was observed' {
        $api[$hosted]=@{total_count=2;runners=@(@{id=99})}
        $nextPages[$hosted]=$true
        $second=$hosted.Replace('&page=1','&page=2')
        $httpStatus[$second]=404
        $errors[$second]=$unsupported
        Row (Invoke-Check) 'Runner group' | Should -Match 'CHECK MANUALLY.*additional hosted runners.*HTTP 404'
    }
    It 'keeps <Kind> unresolved on Free' -ForEach @(
        @{Kind='repository denial';Expected='HTTP 404'},@{Kind='partial membership';Expected='pagination'},
        @{Kind='runner denial';Expected='HTTP 404'},@{Kind='visibility';Expected='Unknown repository'},
        @{Kind='conflict';Expected='visibility'},@{Kind='Windows';Expected='default labels'},
        @{Kind='self-hosted';Expected='default labels'}
        @{Kind='duplicate runner list';Expected='Malformed GitHub JSON'}
    ) {
        $api[$org].plan=@{name='free'}
        switch ($Kind) {
            'repository denial' { $httpStatus[$repoAccess]=404; $errors[$repoAccess]=$unsupported }
            'partial membership' { $api[$repoAccess].total_count++ }
            'runner denial' { $httpStatus[$members]=404 }
            visibility { $group.visibility='unknown' }
            conflict { $api[$repoAccess].repositories[0].visibility='public' }
            'duplicate runner list' {
                $httpStatus[$members]=200
                $errors[$members]='{"total_count":0,"runners":[],"runners":[]}'
            }
            default { ($api[$members].runners[0].labels | Where-Object name -eq $Kind).type='custom' }
        }
        Row (Invoke-Check) 'Runner group' | Should -Match "^\| CHECK MANUALLY.*$Expected"
    }
    It 'preserves both mandatory conflicts on hosted denial' {
        $httpStatus[$hosted]=403
        $api[$members].runners[0].status='offline'
        $api[$repoAccess].repositories[0].private=$false
        Row (Invoke-Check) 'Runner group' | Should -Match 'NEEDS CONFIGURATION.*blocks this public.*offline.*HTTP 403'
    }
    It 'accepts a selected public repository with public access enabled' {
        $api[$repoAccess].repositories[0].private=$false
        $group.allows_public_repositories=$true
        Row (Invoke-Check) 'Runner group' | Should -Match '^\| CONFIGURED'
    }
    It 'keeps known group conflicts despite partial visibility' {
        $httpStatus[$repoAccess]=403
        $api[$members].runners[0].status='offline'
        Row (Invoke-Check) 'Runner group' | Should -Match 'NEEDS CONFIGURATION.*offline.*HTTP 403'
        $api[$members].runners[0].status='online'
        Row (Invoke-Check) 'Runner group' | Should -Match 'CHECK MANUALLY.*HTTP 403.*clc-github-policies'
        $httpStatus.Remove($repoAccess)
        $api[$repoAccess].repositories[0].private=$false
        $httpStatus[$members]=404
        Row (Invoke-Check) 'Runner group' | Should -Match 'NEEDS CONFIGURATION.*public.*HTTP 404'
    }
    It 'does not infer architecture from custom labels or access from a stale repository name' {
        $api[$members].runners[0].labels[0].type='custom'
        Row (Invoke-Check) 'Runner group' | Should -Match 'CHECK MANUALLY.*architecture'
        $api[$repoAccess].repositories[0].id=124
        Row (Invoke-Check) 'Runner group' | Should -Match 'CHECK MANUALLY.*identity'
    }
    It 'reports missing environments, branch restrictions and human gates' -ForEach @(@{Kind='missing'},@{Kind='branch'},@{Kind='reviewer'},@{Kind='timer'}) {
        $environment=$api['/repos/example-org/example/environments?per_page=100&page=1'].environments[0]
        switch ($Kind) {
            missing {$api['/repos/example-org/example/environments?per_page=100&page=1']=@{total_count=0;environments=@()}}
            branch {$environment.deployment_branch_policy=@{protected_branches=$true;custom_branch_policies=$false}}
            reviewer {$environment.protection_rules=@(@{type='required_reviewers'})}
            timer {$environment.protection_rules=@(@{type='wait_timer';wait_timer=10})}
        }
        Row (Invoke-Check) 'Environment' | Should -Match '^\| NEEDS CONFIGURATION'
    }
    It 'accepts the actual DEV master and version-tag allowlist' {
        $environment=$api['/repos/example-org/example/environments?per_page=100&page=1'].environments[0]
        $environment.deployment_branch_policy=@{protected_branches=$false;custom_branch_policies=$true}
        $api['/repos/example-org/example/environments/example-dev/deployment-branch-policies?per_page=100&page=1']=@{
            total_count=2;branch_policies=@(@{name='master';type='branch'},@{name='v*.*.*-dev.*';type='tag'})
        }
        Row (Invoke-Check) 'Environment' | Should -Match '^\| CONFIGURED'
    }
    It 'checks the ordinary <Channel> environment even when a legacy commissioning environment is listed' -ForEach @(
        @{Channel='DEV';Target='example-dev'},@{Channel='Production';Target='example-production'}
    ) {
        $inventory=$api['/repos/example-org/example/environments?per_page=100&page=1']
        $inventory.environments[0].name=$Target
        $group.name='clc-deployment-'+$Channel.ToLowerInvariant()
        $result=Invoke-Check @{Channel=$Channel}
        Row $result 'Environment' | Should -Match '^\| CONFIGURED.*automatic version-tag deployment'
        Row $result 'Runner group' | Should -Match '^\| CONFIGURED'
        $inventory.environments+=@(@{name="$Target-commissioning";deployment_branch_policy=@{protected_branches=$true;custom_branch_policies=$false}})
        $inventory.total_count++
        (Invoke-Check @{Channel=$Channel}).Summary | Should -BeExactly $result.Summary
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { ([uri]$Uri).AbsolutePath -like '*/environments/*-commissioning/*' }
    }
    It 'keeps the ordinary environment manual when <Evidence> is unavailable' -ForEach @(
        @{Evidence='environment inventory';Expected='HTTP 403'},
        @{Evidence='deployment branch policy';Expected='protection settings unavailable'}
    ) {
        $path='/repos/example-org/example/environments?per_page=100&page=1'
        if ($Evidence -ceq 'environment inventory') { $httpStatus[$path]=403 }
        else { $api[$path].environments[0].Remove('deployment_branch_policy') }
        $result=Invoke-Check
        Row $result 'Environment' | Should -Match "^\| CHECK MANUALLY.*$Expected"
        $result.Summary | Should -Not -Match 'allows automatic version-tag deployment|PRIVATE-ERROR'
    }
    It 'keeps denied read APIs manual without disclosing responses or tokens' -ForEach @(@{Code=401},@{Code=403},@{Code=404}) {
        $httpStatus[$groupsPath]=$Code
        $result=Invoke-Check
        Row $result 'Runner group' | Should -Match "CHECK MANUALLY.*HTTP $Code"
        $result.Summary | Should -Not -Match 'PRIVATE-ERROR|DEFAULT-TEST-TOKEN'
    }
    It 'uses an optional read-only inspection token without printing it' {
        $env:CLC_INSPECTION_TOKEN='OPTIONAL-TEST-TOKEN'
        $result=Invoke-Check
        @($seenHeaders | Where-Object {$_ -cne 'Bearer OPTIONAL-TEST-TOKEN'}).Count | Should -Be 0
        $result.Summary | Should -Not -Match 'OPTIONAL-TEST-TOKEN'
    }
    It 'checks owner enforcement and unresolved release settings independently of private eligibility' {
        $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID='123'
        $api[$tagList]=@()
        $api["$base/immutable-releases"].enforced_by_owner=$true
        Row (Invoke-Check) 'Release immutability' | Should -Match '^\| CONFIGURED'
        $api["$base/immutable-releases"].enabled=$false
        Row (Invoke-Check) 'Release immutability' | Should -Match 'CHECK MANUALLY.*Contradictory'
        $httpStatus["$base/immutable-releases"]=404
        Row (Invoke-Check) 'Release immutability' | Should -Match 'CHECK MANUALLY.*HTTP 404'
    }
    It 'checks the supported immutability setting and can omit that optional category' {
        $api['/repos/example-org/example/immutable-releases'].enabled=$false
        Row (Invoke-Check) 'Release immutability' | Should -Match 'NEEDS CONFIGURATION.*not enabled'
        $result=Invoke-Check @{CheckReleaseImmutability=$false}
        $result.Summary | Should -Not -Match '\| \[Release immutability\]'
        $result.Outputs.configured_count | Should -Be '3'
    }
    It 'formats deterministically and gives discrepancies precedence over manual checks' {
        (Invoke-Check).Summary | Should -BeExactly (Invoke-Check).Summary
        $api['/repos/example-org/example/environments?per_page=100&page=1']=@{total_count=0;environments=@()}
        $result=Invoke-Check
        $result.Outputs.status | Should -BeExactly 'NEEDS CONFIGURATION'
    }
    It 'fails unexpected execution errors instead of returning a successful report' {
        $env:GITHUB_SERVER_URL='https://unsupported.invalid'
        { Invoke-Check } | Should -Throw '*Only GitHub.com*'
    }
}

Describe 'Workflow and guide contract' {
    It 'uses a fixed own-source commit, hosted infrastructure, read permissions and only four outputs' {
        $workflow=Get-Content -LiteralPath (Join-Path $repositoryRoot '.github/workflows/check-github-setup.yml') -Raw
        $workflow | Should -Match 'workflow_call:'
        $workflow | Should -Match ([regex]::Escape('          CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID: ${{ vars.CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID }}'))
        $workflow | Should -Match 'runs-on: windows-2022'
        $workflow | Should -Match 'repository: clcdpc/clc-deployment\r?\n.*\r?\n\s+ref: [a-f0-9]{40}'
        $workflow | Should -Match 'contents: read\r?\n  actions: read'
        $workflow | Should -Not -Match 'id-token:|: write|report_json|ready:|host_status|self-hosted|(?m)^\s+environment:|Invoke-Clc|secrets: inherit'
        foreach ($name in @('status','configured_count','needs_configuration_count','manual_count')) { $workflow | Should -Match "steps.check.outputs.$name" }
        $example=Get-Content -LiteralPath (Join-Path $repositoryRoot 'docs/examples/check-github-setup.yml') -Raw
        $example | Should -Match 'workflow_dispatch:'
        $example | Should -Match 'check-github-setup.yml@[a-f0-9]{40}'
        $workflow | Should -Match 'application_id:'
        $workflow | Should -Not -Match 'expected_workflows:|runner_labels:|runner_group|RunnerGroup|additional_variable_names:'
        $example | Should -Not -Match 'needs:|runs-on:|push:|pull_request:'
    }
    It 'keeps every reported setup-guide anchor valid and retains host and deployment instructions' {
        $source=Get-Content -LiteralPath $checker -Raw
        $guide=Get-Content -LiteralPath (Join-Path $repositoryRoot 'docs/github-setup.md') -Raw
        $anchors=@([regex]::Matches($guide,'(?m)^#{1,6} (.+?)\r?$') | ForEach-Object { ($_.Groups[1].Value.ToLowerInvariant() -replace '[^a-z0-9 -]','') -replace ' ','-' })
        foreach ($match in [regex]::Matches($source,"Add-Category '[^']+' '([^']+)'")) { $match.Groups[1].Value | Should -BeIn $anchors }
        foreach ($text in @('Restrict GitHub Actions','Protect release tags','Register deployment runners','Configure the release workflow')) { $guide | Should -Match ([regex]::Escape($text)) }
    }
}
