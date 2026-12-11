BeforeAll {
    . "$PSScriptRoot/Fixtures/ReleaseHttp.ps1"
    . "$PSScriptRoot/../tools/release/Release.Common.ps1"
    $script:repository = 'example/portal'
    $script:branchPath = '/repos/example/portal/branches/master'
}

Describe 'Application release GitHub REST responses' {
    BeforeEach {
        $script:handler = [ClcReleaseTests.RecordingHandler]::new()
        $script:previousToken = $env:GH_TOKEN
        $env:GH_TOKEN = 'fixture-token'
        Mock New-SharedReleaseHttpClient { [Net.Http.HttpClient]::new($script:handler, $false) }
    }

    AfterEach {
        $env:GH_TOKEN = $script:previousToken
        $script:handler.Dispose()
    }

    It 'parses a successful JSON GET and preserves timestamp strings' {
        $body = [Text.Encoding]::UTF8.GetBytes('{"protected":true,"created_at":"2026-11-13T00:00:00Z"}')
        $script:handler.Enqueue(200, $null, $body)
        $result = Invoke-ClcReleaseApi $script:repository GET $script:branchPath
        $result.protected | Should -BeTrue
        $result.created_at | Should -BeOfType ([string])
        $result.created_at | Should -BeExactly '2026-11-13T00:00:00Z'
        $script:handler.AcceptValues[0] | Should -BeExactly 'application/vnd.github+json'
        $script:handler.AuthorizationValues[0] | Should -BeExactly 'Bearer fixture-token'
    }

    It 'rejects a declared length beyond the JSON limit' {
        $content = [Net.Http.ByteArrayContent]::new([byte[]]::new(0))
        $content.Headers.ContentLength = 4194305
        $script:handler.EnqueueContent(200, $null, $content)
        { Invoke-ClcReleaseApi $script:repository GET $script:branchPath } | Should -Throw '*exceeds its byte bound*'
    }

    It 'enforces the JSON byte limit while reading even when the declared length is smaller' {
        $content = [Net.Http.ByteArrayContent]::new([byte[]]::new(4194305))
        $content.Headers.ContentLength = 1
        $script:handler.EnqueueContent(200, $null, $content)
        { Invoke-ClcReleaseApi $script:repository GET $script:branchPath } | Should -Throw '*exceeds its byte bound*'
    }

    It 'preserves direct and wrapped page shapes, order and query parameters for <Count> items' -ForEach @(
        @{Count=0}, @{Count=1}, @{Count=100}, @{Count=101}, @{Count=200}
    ) {
        foreach ($property in @('', 'jobs')) {
            $expectedPages=[int][Math]::Floor($Count/100)+1
            $path='/repos/example/portal/list?filter=all'
            $offset=$script:handler.RequestUris.Count
            for ($page=0; $page -lt $expectedPages; $page++) {
                $items=@(for ($i=$page*100; $i -lt [Math]::Min($Count,($page+1)*100); $i++) { @{id=$i} })
                $body=$items
                if ($property) { $body=@{jobs=$items} }
                $json=ConvertTo-Json -InputObject $body -Compress
                $script:handler.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes($json))
            }
            $api={param($method,$path,$body) Invoke-ClcReleaseApi $script:repository $method $path $body}
            $result=Get-ClcGitHubCollection $api $path $property
            $result.GetType() | Should -Be ([object[]])
            $result.Count | Should -Be $Count
            $expectedIds=@(for ($i=0;$i -lt $Count;$i++) { $i })
            ($result | ForEach-Object id) -join ',' | Should -Be ($expectedIds -join ',')
            for ($page=1; $page -le $expectedPages; $page++) {
                $script:handler.RequestUris[$offset+$page-1] | Should -BeExactly ("https://api.github.com$path&per_page=100&page=$page")
            }
        }
    }

    It 'rejects malformed collection envelopes and items' -ForEach @(
        @{Json='{}';Property='jobs'}, @{Json='{"jobs":null}';Property='jobs'},
        @{Json='{"jobs":{}}';Property='jobs'}, @{Json='{"jobs":[null]}';Property='jobs'},
        @{Json='{}';Property=''}, @{Json='null';Property=''}, @{Json='[42]';Property=''}
    ) {
        $script:handler.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes($Json))
        { Get-ClcGitHubCollection {param($m,$p,$b) Invoke-ClcReleaseApi $script:repository $m $p $b} $script:branchPath $Property } | Should -Throw '*GitHub collection*'
    }

    It 'stops after ten full pages' {
        $api={param($m,$p,$b) if ($p -match 'page=11$') { throw 'Unexpected page 11.' }; return ,(@(@{id=1})*100)}
        { Get-ClcGitHubCollection $api $script:branchPath } | Should -Throw '*page bound*'
    }

    It 'returns null for a missing resource' {
        $script:handler.Enqueue(404, $null, [byte[]]::new(0))
        $result = Invoke-ClcReleaseApi $script:repository GET $script:branchPath
        ($null -eq $result) | Should -BeTrue
    }
    It 'fails closed on a <Case> lookup response' -ForEach @(
        @{Case='successful null tag';Status=200;Json='null';Message='*empty JSON response*'},
        @{Case='partial collection';Status=206;Json='[]';Message='*status 206*'}
    ) {
        if ($Status -eq 206) { $script:handler.Enqueue(404,$null,[byte[]]::new(0)) }
        $script:handler.Enqueue($Status,$null,[Text.Encoding]::UTF8.GetBytes($Json))
        $get={param($path,$token) Invoke-ClcReleaseApi $script:repository GET $path -CancellationToken $token}
        { Get-SharedReleaseByTag $script:repository v1 $get } | Should -Throw $Message
    }

    It 'reports the API path and HTTP <Status> without sensitive data' -ForEach @(
        @{Status=401}, @{Status=403}, @{Status=429}, @{Status=500}
    ) {
        $script:handler.Enqueue($Status, $null, [Text.Encoding]::UTF8.GetBytes('response-body-sentinel'))
        $path = $script:branchPath + '?filter=query-sentinel'
        $failure = { Invoke-ClcReleaseApi $script:repository GET $path } | Should -Throw -PassThru
        $failure.Exception.Message | Should -BeExactly "GitHub request refused: GET $script:branchPath; status $Status."
    }

    It 'rejects malformed JSON after a successful status' {
        $script:handler.Enqueue(200, $null, [Text.Encoding]::UTF8.GetBytes('{"unclosed":'))
        { Invoke-ClcReleaseApi $script:repository GET $script:branchPath } | Should -Throw '*Conversion from JSON failed*'
    }

    It 'rejects invalid UTF-8 in a JSON response' {
        $script:handler.Enqueue(200, $null, [byte[]]@(255))
        { Invoke-ClcReleaseApi $script:repository GET $script:branchPath } | Should -Throw '*GetString*'
    }

    It 'cancels in-flight pagination <Stage> at the overall lookup deadline' -ForEach @(@{Stage='headers'},@{Stage='body'}) {
        $script:handler.Enqueue(404,$null,[byte[]]::new(0))
        if ($Stage -eq 'headers') { $script:handler.EnqueuePendingHeaders() }
        else {
            $stream=[ClcReleaseTests.FailingReadStream]::new([byte[]]::new(64),$true)
            $script:handler.EnqueueContent(200,$null,[Net.Http.StreamContent]::new($stream))
        }
        $get={param($path,$token) Invoke-ClcReleaseApi $script:repository GET $path -CancellationToken $token}
        { Get-SharedReleaseByTag $script:repository v1 $get -Timeout ([TimeSpan]::FromSeconds(1)) } | Should -Throw '*lookup deadline exceeded*'
        if ($Stage -eq 'headers') { $script:handler.HeadersCanceled | Should -BeTrue }
        else { $stream.ReadCanceled | Should -BeTrue }
        $script:handler.RequestUris.Count | Should -Be 2
    }

    It 'continues after a short release page with a next link' {
        $next='<https://api.github.com/repositories/123/releases?per_page=100&page=2>; rel="next"'
        $script:handler.Enqueue(404,$null,[byte[]]::new(0))
        $script:handler.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes('[{"id":1,"tag_name":"old"}]'),$next)
        $script:handler.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes('[{"id":2,"tag_name":"v1","draft":true}]'))
        $get={
            param($path,$token,$pageInfo)
            Invoke-ClcReleaseApi $script:repository GET $path -CancellationToken $token -PageInfo $pageInfo
        }
        $draft=Get-SharedReleaseByTag $script:repository v1 $get
        $draft.id | Should -Be 2
        $draft.draft | Should -BeTrue
        $script:handler.RequestUris[2] | Should -BeExactly 'https://api.github.com/repos/example/portal/releases?per_page=100&page=2'
    }

    It 'rejects malformed release pagination for <Case>' -ForEach @(
        @{Case='empty page with a next link';Page=2;Body='[]';Message='*empty page with a next link*'},
        @{Case='a self link';Page=1;Body='[{"id":1,"tag_name":"old"}]';Message='*unexpected next page*'}
    ) {
        $next='<https://api.github.com/repositories/123/releases?per_page=100&page='+$Page+'>; rel="next"'
        $script:handler.Enqueue(404,$null,[byte[]]::new(0))
        $script:handler.Enqueue(200,$null,[Text.Encoding]::UTF8.GetBytes($Body),$next)
        $get={
            param($path,$token,$pageInfo)
            Invoke-ClcReleaseApi $script:repository GET $path -CancellationToken $token -PageInfo $pageInfo
        }
        { Get-SharedReleaseByTag $script:repository v1 $get } | Should -Throw $Message
        $script:handler.RequestUris.Count | Should -Be 2
    }

    Context 'Streamed GitHub Release asset hashes' {
        BeforeEach { $assetClient=New-SharedReleaseHttpClient }
        AfterEach { $assetClient.Dispose() }

        It 'hashes exact binary bytes with Content-Length present=<Declared>' -ForEach @(@{Declared=$true},@{Declared=$false}) {
            $bytes=[byte[]]@(255,0,128)
            $content=[Net.Http.ByteArrayContent]::new($bytes)
            if (-not $Declared) { $content.Headers.ContentLength=$null }
            $script:handler.Enqueue(302,'https://release-assets.githubusercontent.com/asset',[byte[]]::new(0))
            $script:handler.EnqueueContent(200,$null,$content)
            $actual=Get-SharedReleaseGitHubAssetHash $assetClient $script:repository $env:GH_TOKEN @{id=42;size=3} 32
            $actual | Should -BeExactly ([Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes)))
            $script:handler.AcceptValues[0] | Should -BeExactly 'application/octet-stream'
            $script:handler.AuthorizationValues[0] | Should -BeExactly 'Bearer fixture-token'
            $script:handler.AuthorizationValues[1] | Should -BeNullOrEmpty
        }

        It 'verifies a 64 MiB file plus a partial final buffer using one 64 KiB read buffer' {
            $path=Join-Path $TestDrive 'large-asset'
            $writer=[IO.File]::Create($path)
            try { $writer.SetLength(64MB+17) } finally { $writer.Dispose() }
            $stream=[ClcReleaseTests.MeasuredFileStream]::new($path)
            $asset=@{id=42;size=$stream.Length}
            $script:handler.EnqueueContent(200,$null,[Net.Http.StreamContent]::new($stream))
            $actual=Get-SharedReleaseGitHubAssetHash $assetClient $script:repository $env:GH_TOKEN $asset $asset.size
            $actual | Should -BeExactly ((Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant())
            $stream.LargestRead | Should -Be 65536
            $stream.Reads | Should -BeGreaterThan 1024
            $stream.ReusedBuffer | Should -BeTrue
            $stream.CanRead | Should -BeFalse
        }

        It 'rejects <Case> while hashing and closes the response' -ForEach @(
            @{Case='header mismatch';Message='*Content-Length*'}, @{Case='oversized header';Message='*Content-Length*'},
            @{Case='actual overflow';Message='*exceeds its qualified size*'},
            @{Case='truncated';Message='*truncated*'}, @{Case='interrupted';Message='*fixture interruption*'},
            @{Case='timeout';Message='*cancel*'}
        ) {
            $size=64
            $stream=if ($Case -in @('interrupted','timeout')) { [ClcReleaseTests.FailingReadStream]::new([byte[]]::new($size),($Case -eq 'timeout')) }
                else { [IO.MemoryStream]::new([byte[]]::new($size)) }
            $content=[Net.Http.StreamContent]::new($stream)
            $content.Headers.ContentLength=$null
            switch ($Case) {
                'header mismatch' { $content.Headers.ContentLength=63 }
                'oversized header' { $content.Headers.ContentLength=65 }
                'actual overflow' { $size-- }
                truncated { $size++ }
            }
            $script:handler.EnqueueContent(200,$null,$content)
            { Get-SharedReleaseGitHubAssetHash $assetClient $script:repository $env:GH_TOKEN @{id=42;size=$size} $size -Timeout ([TimeSpan]::FromSeconds(1)) } | Should -Throw $Message
            $stream.CanRead | Should -BeFalse
            if ($Case -eq 'timeout') { $stream.ReadCanceled | Should -BeTrue }
        }

        It 'refuses an oversized asset before the request' {
            { Get-SharedReleaseGitHubAssetHash $assetClient $script:repository $env:GH_TOKEN @{id=42;size=65} 64 } | Should -Throw '*size exceeds its bound*'
            $script:handler.RequestUris.Count | Should -Be 0
        }
        It 'rejects a range response even when it contains the exact expected bytes' -ForEach @(@{Status=200},@{Status=206}) {
            $content=[Net.Http.ByteArrayContent]::new([byte[]]@(255,0,128))
            $content.Headers.ContentRange=[Net.Http.Headers.ContentRangeHeaderValue]::new(0,2,6)
            $script:handler.EnqueueContent($Status,$null,$content)
            { Get-SharedReleaseGitHubAssetHash $assetClient $script:repository $env:GH_TOKEN @{id=42;size=3} 32 } | Should -Throw '*complete GitHub Release asset response*'
        }
        It 'rejects <Endpoint> outside the default release host list' -ForEach @(
            @{Endpoint='fixture.blob.core.windows.net'},@{Endpoint='results-receiver.actions.githubusercontent.com'}
        ) {
            $script:handler.Enqueue(302,"https://$Endpoint/asset",[byte[]]::new(0))
            { Get-SharedReleaseGitHubAssetHash $assetClient $script:repository $env:GH_TOKEN @{id=42;size=4} 4 } | Should -Throw '*not allowlisted*'
            $script:handler.RequestUris.Count | Should -Be 1
        }
    }

    Context 'Streamed Actions artifact intake' {
        BeforeEach {
            $script:root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
            $script:destination=Join-Path $script:root 'artifact'
            $buffer=[IO.MemoryStream]::new()
            $zip=[IO.Compression.ZipArchive]::new($buffer,'Create',$true)
            $entry=$zip.CreateEntry('release.zip',[IO.Compression.CompressionLevel]::NoCompression)
            $entry.ExternalAttributes=0
            $writer=$entry.Open()
            $script:payload=[byte[]]::new(150000)
            [Random]::new(42).NextBytes($script:payload)
            $writer.Write($script:payload)
            $writer.Dispose()
            $zip.Dispose()
            $script:transport=$buffer.ToArray()
            $buffer.Dispose()
            $script:provenance=@{artifactId=456;transportSize=$script:transport.Length;transportSha256=[Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($script:transport))}
            $script:download={param($m,$p,$b,$ArtifactStream,$ExpectedSize) Invoke-ClcReleaseApi $script:repository $m $p $b -ArtifactStream $ArtifactStream -ExpectedSize $ExpectedSize}
        }

        It 'downloads and verifies the redirected artifact with Content-Length present=<Declared>' -ForEach @(@{Declared=$true},@{Declared=$false}) {
            $content=[Net.Http.ByteArrayContent]::new($script:transport)
            if (-not $Declared) { $content.Headers.ContentLength=$null }
            $script:handler.Enqueue(302,'https://fixture.blob.core.windows.net/archive',[byte[]]::new(0))
            $script:handler.EnqueueContent(200,$null,$content)
            $path=Save-ClcVerifiedArtifact $script:repository $script:provenance $script:destination $script:download
            $script:handler.AcceptValues[0] | Should -BeExactly 'application/vnd.github+json'
            (Get-FileHash $path).Hash | Should -Be ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($script:payload)))
            @(Get-ChildItem $script:root -Force).Count | Should -Be 1
            $script:handler.AuthorizationValues[0] | Should -BeExactly 'Bearer fixture-token'
            $script:handler.AuthorizationValues[1] | Should -BeNullOrEmpty
        }

        It 'reports the original artifact endpoint when a signed redirect fails' {
            $script:handler.Enqueue(302,'https://fixture.blob.core.windows.net/archive?sig=signature-sentinel',[byte[]]::new(0))
            $script:handler.Enqueue(403,$null,[Text.Encoding]::UTF8.GetBytes('response-body-sentinel'))
            $failure = { Save-ClcVerifiedArtifact $script:repository $script:provenance $script:destination $script:download } | Should -Throw -PassThru
            $failure.Exception.Message | Should -BeExactly 'GitHub request refused: GET /repos/example/portal/actions/artifacts/456/zip; status 403.'
        }

        It 'cleans up before extraction for <Case>' -ForEach @(
            @{Case='short-header';Message='*Content-Length*'}, @{Case='excessive-header';Message='*Content-Length*'},
            @{Case='overflow';Message='*exceeds its qualified size*'}, @{Case='truncated';Message='*truncated*'},
            @{Case='digest';Message='*digest differs*'}, @{Case='invalid ZIP';Message='*central directory*'},
            @{Case='interrupted';Message='*fixture interruption*'}, @{Case='timeout';Message='*cancel*'},
            @{Case='missing';Message='*digest differs*'}
        ) {
            $content=[Net.Http.ByteArrayContent]::new($script:transport)
            $content.Headers.ContentLength=$null
            $status=200
            switch ($Case) {
                short-header { $content.Headers.ContentLength=2 }
                excessive-header { $content.Headers.ContentLength=1073741825L }
                overflow { $script:provenance.transportSize-- }
                truncated { $script:provenance.transportSize++ }
                digest { $script:provenance.transportSha256='0'*64 }
                'invalid ZIP' {
                    $script:transport[-22]=0
                    $script:provenance.transportSha256=[Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($script:transport))
                }
                { $_ -in @('interrupted','timeout') } {
                    $content.Dispose()
                    $content=[Net.Http.StreamContent]::new([ClcReleaseTests.FailingReadStream]::new($script:transport,($Case -eq 'timeout')))
                    if ($Case -eq 'timeout') { $PSDefaultParameterValues=@{'Copy-SharedReleaseArtifactResponse:Timeout'=[TimeSpan]::FromMilliseconds(50)} }
                }
                missing { $status=404 }
            }
            $script:handler.EnqueueContent($status,$null,$content)
            { Save-ClcVerifiedArtifact $script:repository $script:provenance $script:destination $script:download } | Should -Throw $Message
            @(Get-ChildItem $script:root -Force).Count | Should -Be 0
        }

        It 'refuses an existing destination before downloading' {
            [void][IO.Directory]::CreateDirectory($script:destination)
            { Save-ClcVerifiedArtifact $script:repository $script:provenance $script:destination $script:download } | Should -Throw '*must be new*'
            $script:handler.RequestUris.Count | Should -Be 0
        }

        It 'rejects a digest mismatch before parsing malformed ZIP bytes' {
            $script:transport[-22]=0
            $script:handler.Enqueue(200,$null,$script:transport)
            { Save-ClcVerifiedArtifact $script:repository $script:provenance $script:destination $script:download } | Should -Throw '*digest differs*'
            @(Get-ChildItem $script:root -Force).Count | Should -Be 0
        }

        It 'deletes the partial output and closes the download when buffered writes fail on flush and disposal' {
            $script:handler.Enqueue(200,$null,$script:transport)
            $script:downloadStream=$null
            $script:outputOwner=$null
            $download={
                param($m,$p,$b,$ArtifactStream,$ExpectedSize)
                $script:downloadStream=$ArtifactStream
                & $script:download $m $p $b $ArtifactStream $ExpectedSize
            }
            Mock New-ClcArtifactOutputStream {
                # The real handle permits deletion. The FileStream buffers the payload until its first write to disk is denied.
                [IO.File]::WriteAllText($Path,'partial')
                $script:outputOwner=[IO.FileSystemAclExtensions]::Create([IO.FileInfo]$Path,'Open',
                    [Security.AccessControl.FileSystemRights]'Read, Delete','None',1,'None',$null)
                return [IO.FileStream]::new($script:outputOwner.SafeFileHandle,'Write',$script:payload.Length+1)
            }
            try {
                $failure={ Save-ClcVerifiedArtifact $script:repository $script:provenance $script:destination $download } | Should -Throw -PassThru
                [IO.File]::Exists((Join-Path $script:destination 'release.zip')) | Should -BeFalse
                $script:downloadStream.CanRead | Should -BeFalse
                @(Get-ChildItem $script:root -File -Force).Count | Should -Be 0
                $failure.Exception.Message | Should -Match '"Flush"'
            } finally {
                if ($null -ne $script:outputOwner) { $script:outputOwner.Dispose() }
                if ($null -ne $script:downloadStream) { $script:downloadStream.Dispose() }
            }
        }
    }

    It 'refuses to send without a GitHub token' {
        $env:GH_TOKEN = $null
        { Invoke-ClcReleaseApi $script:repository GET $script:branchPath } | Should -Throw '*authorization token is unavailable*'
        $script:handler.RequestUris.Count | Should -Be 0
    }

    It 'refuses paths outside the selected repository before sending' {
        { Invoke-ClcReleaseApi $script:repository GET '/repos/example/elsewhere/branches/master' } | Should -Throw '*outside the selected repository*'
        $script:handler.RequestUris.Count | Should -Be 0
    }
}
