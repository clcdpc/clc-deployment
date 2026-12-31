BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    $shell=Join-Path $PSHOME 'pwsh.exe'
    $helper=Join-Path $TestDrive 'helper.ps1'
    $child=Join-Path $TestDrive 'child.ps1'
    [IO.File]::WriteAllText($child,@'
param($IdentityPath)
$ErrorActionPreference='Stop'
$process=[Diagnostics.Process]::GetCurrentProcess()
[Console]::WriteLine('child-output')
[IO.File]::WriteAllText($IdentityPath+'.tmp',"$PID,$($process.StartTime.ToUniversalTime().Ticks)")
[IO.File]::Move($IdentityPath+'.tmp',$IdentityPath)
Start-Sleep -Seconds 20
'@)
    [IO.File]::WriteAllText($helper,@'
param($Shell,$Child,$ParentIdPath,$ChildIdPath,$Action)
$ErrorActionPreference='Stop'
$process=[Diagnostics.Process]::GetCurrentProcess()
[IO.File]::WriteAllText($ParentIdPath,"$PID,$($process.StartTime.ToUniversalTime().Ticks)")
$info=[Diagnostics.ProcessStartInfo]::new($Shell)
$info.UseShellExecute=$false
$info.CreateNoWindow=$true
$info.RedirectStandardInput=$true
if ($Action -ceq 'separate-output') {
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
}
foreach ($arg in @('-NoLogo','-NoProfile','-NonInteractive','-File',$Child,$ChildIdPath)) { $info.ArgumentList.Add($arg) }
$descendant=[Diagnostics.Process]::Start($info)
try {
    $descendant.StandardInput.Close()
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($ChildIdPath)) {
        if ($descendant.HasExited -or $clock.Elapsed.TotalSeconds -ge 8) { throw 'Test descendant did not start.' }
        Start-Sleep -Milliseconds 20
    }
    [Console]::WriteLine('parent-output')
    switch ($Action) {
        'separate-output' { exit 0 }
        'shared-output' { exit 0 }
        'failed' { exit 7 }
        'overflow' { [Console]::Error.Write('x'*16384) }
    }
    Start-Sleep -Seconds 20
} finally { $descendant.Dispose() }
'@)

    function Assert-FixtureExited([string] $IdentityPath) {
        $IdentityPath | Should -Exist
        $processId,$ticks=[IO.File]::ReadAllText($IdentityPath).Split(',')
        $process=Get-Process -Id ([int]$processId) -ErrorAction SilentlyContinue
        if ($null -ne $process) {
            try {
                if (-not $process.HasExited -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$ticks) {
                    $process.Kill()
                    $null=$process.WaitForExit(5000)
                    throw 'A fixture process was still running after the helper returned.'
                }
            } finally { $process.Dispose() }
        }
    }

    function Get-FixtureArguments([string] $Action) {
        return [string[]]@('-NoLogo','-NoProfile','-NonInteractive','-File',$helper,$shell,$child,$parentIdPath,$childIdPath,$Action)
    }
}

Describe 'Trusted validation directories' {
    It 'resolves the same machine layout in a fresh process with misleading inherited paths' {
        $probe=Join-Path $TestDrive 'layout.ps1'
        [IO.File]::WriteAllText($probe,@'
param($ModulePath,$Expected)
$ErrorActionPreference='Stop'
Import-Module $ModulePath
$layout=& (Get-Module Clc.Deployment) { Get-ClcHostLayout example }
if ($layout.programData -cne $Expected) { exit 1 }
'@)
        $expected=Invoke-TestPrivate Get-ClcProgramDataRoot
        $start=[Diagnostics.ProcessStartInfo]::new($shell)
        $start.UseShellExecute=$false
        $start.CreateNoWindow=$true
        $start.Environment['ProgramData']=$TestDrive
        $start.Environment['ALLUSERSPROFILE']=$TestDrive
        $start.Environment['SystemDrive']=$TestDrive
        foreach ($value in '-NoLogo','-NoProfile','-NonInteractive','-File',$probe,$script:ModulePath,$expected) {
            $start.ArgumentList.Add($value)
        }
        $process=[Diagnostics.Process]::Start($start)
        try {
            if (-not $process.WaitForExit(15000)) { $process.Kill($true); throw 'Layout probe timed out.' }
            $process.ExitCode | Should -Be 0
        } finally { $process.Dispose() }
    }

    It 'rejects missing, unresolved, malformed or inaccessible machine settings without disclosing their contents' {
        Mock Get-ClcProgramDataSetting -ModuleName Clc.Deployment { $global:ClcDataSetting }
        try {
            foreach ($setting in $null,'','relative','%ProgramData%','%untrusted%\fixture-secret',
                "$TestDrive`0EXTRA=fixture-secret","$TestDrive\missing","$TestDrive\..",$helper) {
                $global:ClcDataSetting=$setting
                $failure={ Invoke-TestPrivate Get-ClcHostLayout @('example') } |
                    Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*machine ProgramData*' -PassThru
                $failure.Exception.Message | Should -Not -Match 'fixture-secret'
            }
        } finally { Remove-Variable -Scope Global -Name ClcDataSetting }
    }

    It 'rejects an absent or injected ProgramData before launching the validator' {
        $manifest=@{validateConfiguration=$true;entryPoint='example.dll'}
        foreach ($value in $null,'relative',"$TestDrive`0EXTRA=fixture-secret") {
            $context=@{dotnet=$shell;environment='Production';layout=@{programData=$value;config=$helper}}
            { Invoke-TestPrivate Invoke-ClcApplicationValidation @($context,$manifest,$TestDrive) } |
                Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*prepare the validator environment*'
        }
    }
}

Describe 'Windows helper process lifetime' {
    BeforeEach {
        $root=[IO.Directory]::CreateTempSubdirectory('clc-process-fixture-').FullName
        $parentIdPath=Join-Path $root 'parent.txt'
        $childIdPath=Join-Path $root 'child.txt'
    }
    AfterEach {
        try {
            foreach ($path in @($childIdPath,$parentIdPath)) {
                if ([IO.File]::Exists($path)) { Assert-FixtureExited $path }
            }
        } finally {
            foreach ($path in @($parentIdPath,$childIdPath,($childIdPath+'.tmp'))) { [IO.File]::Delete($path) }
            [IO.Directory]::Delete($root)
        }
    }

    It 'preserves helper output and exit <ExitCode> while terminating its <Action> child' -ForEach @(
        @{Action='separate-output';ExitCode=0},
        @{Action='shared-output';ExitCode=0},
        @{Action='failed';ExitCode=7}
    ) {
        $result=[Clc.Lifecycle.V2.NativeProcess]::Run($shell,(Get-FixtureArguments $Action),8192,12000)
        $result.Overflow | Should -BeFalse
        $result.ExitCode | Should -Be $ExitCode
        $output=[Text.Encoding]::UTF8.GetString($result.Bytes)
        $output | Should -Match 'parent-output'
        if ($Action -eq 'shared-output') { $output | Should -Match 'child-output' }
        Assert-FixtureExited $parentIdPath
        Assert-FixtureExited $childIdPath
    }

    It 'terminates a timed-out parent and its child before returning' {
        { [Clc.Lifecycle.V2.NativeProcess]::Run($shell,(Get-FixtureArguments 'timeout'),8192,5000) } |
            Should -Throw -ExpectedMessage '*exceeded its time limit*'
        Assert-FixtureExited $parentIdPath
        Assert-FixtureExited $childIdPath
    }

    It 'contains a child even when its parent floods a redirected stream' {
        $result=[Clc.Lifecycle.V2.NativeProcess]::Run($shell,(Get-FixtureArguments 'overflow'),8192,12000)
        $result.Overflow | Should -BeTrue
        $result.Bytes.Count | Should -Be 0
        Assert-FixtureExited $parentIdPath
        Assert-FixtureExited $childIdPath
    }

    It 'waits for process cleanup on cancellation' {
        $cancel=[Threading.CancellationTokenSource]::new()
        try {
            $run=[Clc.Lifecycle.V2.NativeProcess]::RunValidationAsync($shell,(Get-FixtureArguments 'cancel'),$root,8192,12000,$cancel.Token)
            $clock=[Diagnostics.Stopwatch]::StartNew()
            while (-not [IO.File]::Exists($childIdPath) -and -not $run.IsCompleted -and $clock.Elapsed.TotalSeconds -lt 8) {
                Start-Sleep -Milliseconds 20
            }
            $cancel.Cancel()
            $canceled=$false
            try { $null=$run.GetAwaiter().GetResult() }
            catch { $canceled=$_.Exception.GetBaseException() -is [OperationCanceledException] }
            $canceled | Should -BeTrue
        } finally { $cancel.Dispose() }
        Assert-FixtureExited $parentIdPath
        Assert-FixtureExited $childIdPath
    }

    It 'runs inside an existing containing job without breaking away' {
        $nested=Join-Path $TestDrive 'nested.ps1'
        [IO.File]::WriteAllText($nested,@'
param($NativeSource,$Shell)
$ErrorActionPreference='Stop'
. $NativeSource
$inner=[Clc.Lifecycle.V2.NativeProcess]::Run($Shell,[string[]]@('-NoLogo','-NoProfile','-NonInteractive','-Command','[Console]::WriteLine(42)'),8192,8000)
if ($inner.ExitCode -ne 0 -or $inner.Overflow) { throw 'Nested helper failed.' }
[Console]::Write([Text.Encoding]::UTF8.GetString($inner.Bytes))
'@)
        $source=Join-Path $script:RepositoryRoot 'src/Clc.Deployment/Private/NativeProcess.ps1'
        $arguments=[string[]]@('-NoLogo','-NoProfile','-NonInteractive','-File',$nested,$source,$shell)
        $outer=[Clc.Lifecycle.V2.NativeProcess]::Run($shell,$arguments,8192,12000)
        $outer.ExitCode | Should -Be 0
        [Text.Encoding]::UTF8.GetString($outer.Bytes).Trim() | Should -BeExactly '42'
    }
}
