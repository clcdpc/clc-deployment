BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    if ($null -eq ('Clc.Test.ShortPaths' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
namespace Clc.Test {
    public static class ShortPaths {
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern uint GetShortPathNameW(string path, StringBuilder value, uint size);
        public static string Get(string path) {
            var value = new StringBuilder(1024);
            uint size = GetShortPathNameW(path,value,1024);
            if (size == 0 || size >= 1024) throw new System.IO.IOException("Short-name fixture unavailable.");
            return value.ToString();
        }
    }
}
'@
    }
}
Describe 'Actual Windows NTFS path scope and identity' {
    BeforeEach { $workspace = New-TestWorkspace; $publishArgs = New-TestPublish $workspace }
    AfterEach { Remove-TestWorkspace $workspace }

    It 'verifies record bytes at the 240-character path limit for create-only and replacement' -Tag ClosureRecords {
        $parent=Join-Path $workspace ('a' * (237-$workspace.Length))
        [void][IO.Directory]::CreateDirectory($parent)
        $path=Join-Path $parent 'r'
        $path.Length | Should -Be 240
        & (Get-Module Clc.Deployment) {
            param($Path)
            Write-ClcLocalBytes $Path ([byte[]]@(42))
            [IO.File]::ReadAllBytes($Path) | Should -Be 42
            Write-ClcLocalBytes $Path ([byte[]]@(43,44)) -Replace
            [IO.File]::ReadAllBytes($Path) | Should -Be @(43,44)
            { Write-ClcLocalBytes ($Path+'x') ([byte[]]@(45)) } | Should -Throw -ErrorId 'Clc.UnsafePath*'
            { Assert-ClcPathSpelling (Join-Path ([IO.Path]::GetDirectoryName($Path)) '.clc-12345678-1234-1234-1234-123456789abc.tmp') } |
                Should -Throw -ErrorId 'Clc.UnsafePath*'
        } $path
        [IO.Directory]::GetFileSystemEntries($parent) | Should -Be $path
    }
    It 'observes physical file/volume IDs and allows casing aliases without losing identity' {
        & (Get-Module Clc.Deployment) {
            param($Path)
            $handles = [Collections.Generic.List[IDisposable]]::new()
            try {
                $first = Get-ClcPathObservation $Path $handles -Directory
                $second = Get-ClcPathObservation $Path.ToUpperInvariant() $handles -Directory
                $first.VolumeId | Should -BeExactly $second.VolumeId
                $first.FileId | Should -BeExactly $second.FileId
                $first.LinkCount | Should -Be 1
            } finally { foreach ($handle in $handles) { $handle.Dispose() } }
        } $publishArgs.PublishRoot
        $publishArgs.PublishRoot = $publishArgs.PublishRoot.ToUpperInvariant()
        (New-ClcRelease @publishArgs).fileCount | Should -Be 4
    }
    It 'allows prefix siblings and rejects containment in both ancestry directions' {
        $sibling = $publishArgs.PublishRoot + '-sibling'
        [void][IO.Directory]::CreateDirectory($sibling)
        $publishArgs.OutputPath = Join-Path $sibling 'release.zip'
        $null = New-ClcRelease @publishArgs
        $inside = Join-Path $publishArgs.PublishRoot 'nested'
        [void][IO.Directory]::CreateDirectory($inside)
        $publishArgs.OutputPath = Join-Path $inside 'release.zip'
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
        $publishArgs.OutputPath = Join-Path $workspace 'release.zip'
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
    }
    It 'rejects metadata inside the source or output parent' {
        $copy = Join-Path $publishArgs.PublishRoot 'metadata.json'
        [IO.File]::Copy($publishArgs.MetadataPath,$copy)
        $publishArgs.MetadataPath = $copy
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
        $copy = Join-Path (Split-Path $publishArgs.OutputPath) 'metadata.json'
        Write-TestJson $copy (Get-TestMetadata)
        $publishArgs.MetadataPath = $copy
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
        [IO.File]::Exists($publishArgs.OutputPath) | Should -BeFalse
    }
    It 'rejects unsafe rooted/UNC/device/ADS/relative/traversal spellings without touching them' -ForEach @(
        @{Path='C:\'},@{Path='\\synthetic.invalid\share\x.zip'},@{Path='\\?\C:\x.zip'},@{Path='\\.\C:\x.zip'},
        @{Path='C:\x.zip:stream'},@{Path='C:x.zip'},@{Path='relative.zip'},@{Path='C:\some\..\x.zip'},@{Path='C:\some\NUL.txt'},@{Path='C:\some\trailing.'}
    ) {
        $publishArgs.OutputPath = $Path
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
    }
    It 'rejects protected OS/program/config roots by read-only guards' {
        foreach ($root in @([Environment]::GetFolderPath('Windows'),[Environment]::GetFolderPath('ProgramFiles'),[Environment]::GetFolderPath('CommonApplicationData'))) {
            $publishArgs.OutputPath = Join-Path $root 'clc-never-written.zip'
            Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
        }
    }
    It 'rejects a real junction ancestor' {
        $alias = Join-Path $workspace 'alias'
        $null = New-Item -ItemType Junction -Path $alias -Target $publishArgs.PublishRoot
        try {
            $publishArgs.PublishRoot = $alias
            Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
            [IO.File]::Exists($publishArgs.OutputPath) | Should -BeFalse
        } finally { Remove-Item -LiteralPath $alias -Force }
    }
    It 'rejects a real junction descendant while preserving its target' {
        $target = Join-Path $workspace 'link-target'
        [void][IO.Directory]::CreateDirectory($target)
        $sentinel = Join-Path $target 'sentinel.txt'
        [IO.File]::WriteAllText($sentinel,'junction-target-sentinel')
        $alias = Join-Path $publishArgs.PublishRoot 'alias'
        $null = New-Item -ItemType Junction -Path $alias -Target $target
        try {
            Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
            [IO.File]::ReadAllText($sentinel) | Should -Be 'junction-target-sentinel'
        } finally { Remove-Item -LiteralPath $alias -Force }
    }
    It 'rejects actual hard links in a source tree and on inspected archives' {
        $original = Join-Path $publishArgs.PublishRoot 'Probe.dll'
        $alias = Join-Path $workspace 'hardlink.dll'
        $null = New-Item -ItemType HardLink -Path $alias -Target $original
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
        Remove-Item -LiteralPath $alias
        $result = New-ClcRelease @publishArgs
        $archiveAlias = Join-Path $workspace 'hardlink.zip'
        $null = New-Item -ItemType HardLink -Path $archiveAlias -Target $result.archivePath
        Test-TestRejection { Test-ClcRelease $archiveAlias } 'Clc.UnsafePath*'
        [IO.File]::ReadAllText($original) | Should -Be 'synthetic fixture bytes; never executable'
    }
    It 'rejects alternate data streams attached to actual regular source files' {
        [IO.File]::WriteAllText((Join-Path $publishArgs.PublishRoot 'Probe.dll') + ':hidden','ads-sentinel')
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
        [IO.File]::ReadAllText((Join-Path $publishArgs.PublishRoot 'Probe.dll') + ':hidden') | Should -Be 'ads-sentinel'
    }
    It 'rejects an actual subst drive alias and removes only its own mapping' {
        $used = @([IO.DriveInfo]::GetDrives().Name.Substring(0,1))
        $letter = @('Z','Y','X','W','V','U','T','S','R') | Where-Object { $used -notcontains $_ } | Select-Object -First 1
        if (-not $letter) { Set-ItResult -Skipped -Because 'No isolated drive letter available for mandatory subst fixture.'; return }
        $drive = $letter + ':'
        & subst.exe $drive $workspace
        if ($LASTEXITCODE -ne 0) { Set-ItResult -Skipped -Because 'Mandatory subst fixture could not be provisioned.'; return }
        try {
            $publishArgs.PublishRoot = $drive + '\publish'
            Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
            [IO.File]::Exists($publishArgs.OutputPath) | Should -BeFalse
        } finally {
            if ([Clc.Foundation.NativePaths]::DriveTarget($drive) -cne ('\??\' + $workspace)) { throw 'Fixture mapping changed; refusing cleanup.' }
            & subst.exe $drive /D
            if ($LASTEXITCODE -ne 0) { throw 'Failed to remove isolated subst fixture.' }
        }
    }
    It 'rejects a real 8.3 alias in an isolated regular file fixture' {
        $file = Join-Path $workspace 'long-native-fixture-name.txt'
        [IO.File]::WriteAllText($file,'short-name-sentinel')
        $short = [Clc.Test.ShortPaths]::Get($file)
        if ($short -ceq $file) {
            $fixtureResult = & fsutil.exe file setshortname $file 'CLCPRO~1.TXT' 2>&1
            if ($LASTEXITCODE -ne 0) {
                Set-ItResult -Skipped -Because 'Mandatory isolated 8.3 fixture needs an elevated test token to assign a short name; no system volume setting was changed.'
                return
            }
            $short = [Clc.Test.ShortPaths]::Get($file)
        }
        $short | Should -Not -BeExactly $file
        & (Get-Module Clc.Deployment) {
            param($Path)
            $handles = [Collections.Generic.List[IDisposable]]::new()
            try { { Get-ClcPathObservation $Path $handles } | Should -Throw -ErrorId 'Clc.UnsafePath*' }
            finally { foreach ($handle in $handles) { $handle.Dispose() } }
        } $short
        [IO.File]::ReadAllText($file) | Should -Be 'short-name-sentinel'
    }
    It 'holds source read handles that prohibit byte replacement and delete' {
        & (Get-Module Clc.Deployment) {
            param($Path)
            $handles = [Collections.Generic.List[IDisposable]]::new()
            try {
                $facts = Get-ClcPathObservation $Path $handles
                $stream = Open-ClcReadFile $Path $facts $handles
                { [IO.File]::WriteAllText($Path,'changed') } | Should -Throw
                { [IO.File]::Delete($Path) } | Should -Throw
                $stream.Length | Should -BeGreaterThan 0
            } finally { foreach ($handle in $handles) { $handle.Dispose() } }
        } (Join-Path $publishArgs.PublishRoot 'Probe.dll')
        [IO.File]::ReadAllText((Join-Path $publishArgs.PublishRoot 'Probe.dll')) | Should -Be 'synthetic fixture bytes; never executable'
    }
    It 'rejects an actual source full path longer than 240 characters before output' {
        $nested = Join-Path $publishArgs.PublishRoot ('a' * 90)
        [void][IO.Directory]::CreateDirectory($nested)
        $leafLength = 241 - $nested.Length - 1
        $path = Join-Path $nested (('b' * ($leafLength - 4)) + '.txt')
        $path.Length | Should -Be 241
        [IO.File]::WriteAllText($path,'long-path-sentinel')
        Test-TestRejection { New-ClcRelease @publishArgs } 'Clc.UnsafePath*'
        [IO.File]::Exists($publishArgs.OutputPath) | Should -BeFalse
        [IO.File]::ReadAllText($path) | Should -Be 'long-path-sentinel'
    }
}

Describe 'Host storage path observations' {
    It 'forwards the <Kind> type and policy independently' -ForEach @(
        @{ Kind='ordinary file'; IsDirectory=$false; PolicyName='ManagedStorage' }
        @{ Kind='ordinary directory'; IsDirectory=$true; PolicyName='ManagedStorage' }
        @{ Kind='system file'; IsDirectory=$false; PolicyName='TrustedSystemDependency' }
        @{ Kind='system directory'; IsDirectory=$true; PolicyName='TrustedSystemDependency' }
    ) {
        Mock Get-ClcPathObservation -ModuleName Clc.Deployment {}
        & (Get-Module Clc.Deployment) {
            param($Directory,$PolicyName)
            Assert-ClcStoragePath 'C:\clc-observation-fixture' -Directory:$Directory -Policy $PolicyName
        } $IsDirectory $PolicyName
        Should -Invoke Get-ClcPathObservation -ModuleName Clc.Deployment -Exactly -Times 1 -ParameterFilter {
            [bool]$Directory -eq $IsDirectory -and $Policy -ceq $PolicyName
        }
    }
    It 'observes a native Windows file only as a system file' {
        & (Get-Module Clc.Deployment) {
            $path = Join-Path ([Clc.Foundation.NativePaths]::WindowsDirectory()) 'win.ini'
            { Assert-ClcStoragePath $path } | Should -Throw -ErrorId 'Clc.UnsafePath*'
            Assert-ClcStoragePath $path -Policy TrustedSystemDependency
        }
    }
    It 'observes native ProgramData and the volume root as system directories' {
        & (Get-Module Clc.Deployment) {
            $programData = Get-ClcProgramDataRoot
            { Assert-ClcStoragePath $programData -Directory } | Should -Throw -ErrorId 'Clc.UnsafePath*'
            Assert-ClcStoragePath $programData -Directory -Policy TrustedSystemDependency
            Assert-ClcStoragePath ([IO.Path]::GetPathRoot($programData)) -Directory -Policy TrustedSystemDependency
        }
    }
    It 'reserves temporary files and pinned directories for managed storage' {
        & (Get-Module Clc.Deployment) {
            $windows = [Clc.Foundation.NativePaths]::WindowsDirectory()
            $path = Join-Path $windows 'win.ini'
            $handles = [Collections.Generic.List[IDisposable]]::new()
            try {
                { Get-ClcPathObservation $path $handles -Policy ExternalReference } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*Conflicting options*'
                { Get-ClcPathObservation $windows $handles -Directory -PinnedDirectory -Policy ExternalReference } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*Conflicting options*'
                { Get-ClcPathObservation $path $handles -Temporary -Policy TrustedSystemDependency } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*Conflicting options*'
                $handles.Count | Should -Be 0
            } finally { foreach ($handle in $handles) { $handle.Dispose() } }
        }
    }

    It 'observes and reads a native system file with existing multiple hard links' {
        & (Get-Module Clc.Deployment) {
            $native=Join-Path ([Clc.Foundation.NativePaths]::WindowsDirectory()) 'System32'
            $linkCount=0
            foreach ($name in @('inetsrv\Microsoft.Web.Administration.dll','kernel32.dll','ntdll.dll','cmd.exe','notepad.exe')) {
                $path=Join-Path $native $name
                if (-not [IO.File]::Exists($path)) { continue }
                $probe=[Clc.Foundation.NativePaths]::Open($path)
                try { $linkCount=[Clc.Foundation.NativePaths]::Observe($probe).LinkCount }
                finally { $probe.Dispose() }
                if ($linkCount -gt 1) { break }
            }
            $linkCount | Should -BeGreaterThan 1
            Write-Information "Native system file regression: System32\$name, $linkCount hard links." -InformationAction Continue
            $handles=[Collections.Generic.List[IDisposable]]::new()
            try {
                { Get-ClcPathObservation $path $handles } | Should -Throw -ErrorId 'Clc.UnsafePath*'
                $facts=Get-ClcPathObservation $path $handles -Policy TrustedSystemDependency
                $facts.LinkCount | Should -Be $linkCount
                $stream=Open-ClcReadFile $path $facts $handles -Policy TrustedSystemDependency
                $stream.Length | Should -BeGreaterThan 0
                $stream.CanWrite | Should -BeFalse
                $held=Read-ClcHeldFile $path $handles -Policy TrustedSystemDependency -NoCapture
                $held.facts.FileId | Should -BeExactly $facts.FileId
                $held.facts.VolumeId | Should -BeExactly $facts.VolumeId
                $held.sha256 | Should -Match '^[a-f0-9]{64}$'
                $held.stream.Position | Should -Be 0
            } finally { foreach ($handle in $handles) { $handle.Dispose() } }
        }
    }

    It 'requires a single link for managed files and a matching policy for reads' {
        $workspace=New-TestWorkspace
        try {
            $path=Join-Path $workspace 'original.bin'
            [IO.File]::WriteAllText($path,'test bytes')
            $null=New-Item -ItemType HardLink -Path (Join-Path $workspace 'alias.bin') -Target $path
            & (Get-Module Clc.Deployment) {
                param($Path)
                $handles=[Collections.Generic.List[IDisposable]]::new()
                try {
                    { Get-ClcPathObservation $Path $handles } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*exactly one hard link*'
                    $facts=Get-ClcPathObservation $Path $handles -Policy TrustedSystemDependency
                    $facts.LinkCount | Should -Be 2
                    { Open-ClcReadFile $Path $facts $handles } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*matching native path and validation policy*'
                } finally { foreach ($handle in $handles) { $handle.Dispose() } }
            } $path
        } finally { Remove-TestWorkspace $workspace }
    }

    It 'verifies opened file identity under <PolicyName>' -ForEach @(
        @{ PolicyName='ManagedStorage' }, @{ PolicyName='TrustedSystemDependency' }
    ) {
        $workspace=New-TestWorkspace
        try {
            $original=Join-Path $workspace 'original.bin'
            $other=Join-Path $workspace 'different.bin'
            [IO.File]::WriteAllText($original,'test bytes')
            [IO.File]::WriteAllText($other,'test bytes')
            & (Get-Module Clc.Deployment) {
                param($Path,$Other,$PolicyName)
                $handles=[Collections.Generic.List[IDisposable]]::new()
                try {
                    $facts=Get-ClcPathObservation $Path $handles -Policy $PolicyName
                    $otherFacts=Get-ClcPathObservation $Other $handles -Policy $PolicyName
                    $facts.FileId | Should -Not -BeExactly $otherFacts.FileId
                    $facts.FileId=$otherFacts.FileId
                    { Open-ClcReadFile $Path $facts $handles -Policy $PolicyName } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*file identity changed*'
                } finally { foreach ($handle in $handles) { $handle.Dispose() } }
            } $original $other $PolicyName
        } finally { Remove-TestWorkspace $workspace }
    }

    It 'reads the default stream of a trusted file beneath a directory with streams' {
        $workspace=New-TestWorkspace
        $junction=Join-Path $workspace 'junction'
        try {
            $file=Join-Path $workspace 'fixture.bin'
            [IO.File]::WriteAllText($file,'test bytes')
            [IO.File]::WriteAllText($file+':fixture','alternate bytes')
            Set-Content -LiteralPath $workspace -Stream fixture -Value 'external directory metadata'
            $null=New-Item -ItemType Junction -Path $junction -Target $workspace
            & (Get-Module Clc.Deployment) {
                param($Directory,$Junction,$File)
                $handles=[Collections.Generic.List[IDisposable]]::new()
                try {
                    $cases=@(
                        @{Path=$Directory; Message='*regular file*'}
                        @{Path=(Join-Path $Junction 'fixture.bin'); Message='*Reparse points*'}
                        @{Path=($File+':fixture'); Message='*without a stream name*'}
                    )
                    foreach ($case in $cases) {
                        { Get-ClcPathObservation $case.Path $handles -Policy TrustedSystemDependency } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage $case.Message
                    }
                    { Read-ClcHeldFile $File $handles } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*alternate data streams*'
                    $read=Read-ClcHeldFile $File $handles -Policy TrustedSystemDependency
                    [Text.Encoding]::UTF8.GetString($read.bytes) | Should -BeExactly 'test bytes'
                    $read.stream.CanWrite | Should -BeFalse
                    { Open-ClcReadFile ($File+':fixture') $read.facts $handles -Policy TrustedSystemDependency } | Should -Throw -ErrorId 'Clc.UnsafePath*'
                } finally { foreach ($handle in $handles) { $handle.Dispose() } }
            } $workspace $junction $file
        } finally {
            if ([IO.Directory]::Exists($junction)) { Remove-Item -LiteralPath $junction -Force }
            Remove-TestWorkspace $workspace
        }
    }
}

Describe 'Managed ProgramData ancestry' {
    BeforeEach {
        $workspace=New-TestWorkspace
        $knownFolder=Join-Path $workspace 'NativeData'
        $root=Join-Path $knownFolder 'clc-probe'
        $child=Join-Path $root 'Application'
        $null=[IO.Directory]::CreateDirectory($child)
        Mock Get-ClcProgramDataRoot -ModuleName Clc.Deployment { $knownFolder }
    }
    AfterEach { Remove-TestWorkspace $workspace }

    It 'allows metadata on the native container and its ancestors' {
        Set-Content -LiteralPath $workspace -Stream fixture -Value 'external ancestor metadata'
        Set-Content -LiteralPath $knownFolder -Stream fixture -Value 'external container metadata'
        & (Get-Module Clc.Deployment) {
            param($Root,$Child)
            Assert-ClcStoragePath $Root -Directory
            Assert-ClcStoragePath $Child -Directory
        } $root $child
    }

    It 'rejects a stream on the managed <Location>' -ForEach @(@{Location='root'},@{Location='descendant'}) {
        $directory=if ($Location -eq 'root') { $root } else { $child }
        Set-Content -LiteralPath $directory -Stream fixture -Value 'managed directory stream'
        { & (Get-Module Clc.Deployment) { param($Path) Assert-ClcStoragePath $Path -Directory } $child } |
            Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*alternate data streams*'
    }

    It 'keeps a standalone archive strict beneath a directory spelled ProgramData' {
        $imitation=Join-Path $workspace 'ProgramData'
        $null=[IO.Directory]::CreateDirectory($imitation)
        $inputs=New-TestPublish $workspace
        $inputs.OutputPath=Join-Path $imitation 'fixture.zip'
        $null=New-ClcRelease @inputs
        Set-Content -LiteralPath $imitation -Stream fixture -Value 'standalone input ancestor stream'
        { Test-ClcRelease $inputs.OutputPath } | Should -Throw -ErrorId 'Clc.UnsafePath*'
    }

    It 'rejects an externally owned ancestor that redirects traversal' {
        $junction=Join-Path $workspace 'redirected-container'
        $null=New-Item -ItemType Junction -Path $junction -Target $knownFolder
        Mock Get-ClcProgramDataRoot -ModuleName Clc.Deployment { $junction }
        try {
            $redirected=Join-Path $junction 'clc-probe\Application'
            { & (Get-Module Clc.Deployment) { param($Path) Assert-ClcStoragePath $Path -Directory } $redirected } |
                Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*Reparse points*'
        } finally { Remove-Item -LiteralPath $junction -Force }
    }
}

Describe 'Canonical application namespaces from the native Windows known folder' {
    It 'rejects forged ProgramData and SystemDrive environment values without touching host resources' {
        $before=& (Get-Module Clc.Deployment) { Get-ClcProgramDataRoot }
        $oldData=$env:ProgramData;$oldDrive=$env:SystemDrive
        try {
            $env:ProgramData='Z:\forged-program-data'
            {& (Get-Module Clc.Deployment) {Get-ClcProgramDataRoot}} | Should -Throw -ErrorId 'Clc.UnsafePath*'
            $env:ProgramData=$oldData;$env:SystemDrive='Z:'
            {& (Get-Module Clc.Deployment) {Get-ClcProgramDataRoot}} | Should -Throw -ErrorId 'Clc.UnsafePath*'
            $env:SystemDrive=$oldDrive
            $layout=& (Get-Module Clc.Deployment) { Get-ClcHostLayout example-app  }
            $layout.root | Should -BeExactly (Join-Path $before 'clc-example-app')
            $layout.hostRecord | Should -BeExactly (Join-Path $before 'clc-example-app\Deployment\host.json')
        } finally {$env:ProgramData=$oldData;$env:SystemDrive=$oldDrive}
    }
    It 'refuses caller-selected paths and unsafe application IDs' -ForEach @(@{Id='../other'},@{Id='Other'},@{Id='a\b'},@{Id='a:b'}) {
        {& (Get-Module Clc.Deployment) {param($id) Get-ClcHostLayout $id } $Id} | Should -Throw
    }
}
