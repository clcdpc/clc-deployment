BeforeAll { . "$PSScriptRoot/Support.ps1" }
Describe 'Ordinal streamed inventory identity' {
    It 'matches published SHA-256 vectors including an empty file' {
        & (Get-Module Clc.Deployment) {
            Get-ClcBytesHash ([byte[]]::new(0)) | Should -Be 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
            Get-ClcBytesHash ([Text.Encoding]::UTF8.GetBytes('abc')) | Should -Be 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
            Get-ClcInventoryHash @() | Should -Be 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
        }
    }
    It 'uses ordinal paths, NUL separators, invariant decimal lengths and LF without BOM' {
        $files = @(
            @{ path='application/a.txt'; length=0L; sha256='e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' },
            @{ path='application/Z.txt'; length=3L; sha256='ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' }
        )
        $oldCulture = [Threading.Thread]::CurrentThread.CurrentCulture
        try {
            foreach ($culture in @('en-US','tr-TR','ar-SA')) {
                [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo($culture)
                $digest = & (Get-Module Clc.Deployment) { param($Inventory) Get-ClcInventoryHash $Inventory } $files
                $digest | Should -Be '1f66dcfbe7c8bef583eb46ffb7d6345f2bf800cb3955e614bdb6343bf63f079a'
            }
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $oldCulture }
    }
    It 'rejects unsorted, duplicate, case-colliding and file/prefix inventories' {
        $raw = [IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'release-manifest.json'))
        foreach ($mode in @('unsorted','duplicate','case','prefix','negative','oversized','hash')) {
            $record = $raw | ConvertFrom-Json -AsHashtable
            switch ($mode) {
                unsorted { [Array]::Reverse($record.files) }
                duplicate { $record.files += $record.files[0] }
                case { $copy = $record.files[0].Clone(); $copy.path = $copy.path.ToUpperInvariant(); $record.files += $copy }
                prefix { $copy = $record.files[0].Clone(); $copy.path += '/child.txt'; $record.files += $copy }
                negative { $record.files[0].length = -1 }
                oversized { $record.files[0].length = 268435457 }
                hash { $record.inventorySha256 = '0' * 64 }
            }
            Test-TestRejection { Invoke-TestRecord ([Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json -Depth 10))) 'release-manifest' }
        }
    }
    It 'enforces actual stream lengths and standard CRC-32 independently of declarations' {
        & (Get-Module Clc.Deployment) {
            $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes('123456789'))
            try {
                $digest = Read-ClcZipPayload $stream 9 ([Diagnostics.Stopwatch]::StartNew())
                $digest.crc | Should -Be ([uint32]3421780262)
                $stream.Position = 0
                { Read-ClcStream $stream 8 ([Diagnostics.Stopwatch]::StartNew()) } | Should -Throw -ErrorId 'Clc.UnsafeArchive*'
                $stream.Position = 0
                { Read-ClcZipPayload $stream 8 ([Diagnostics.Stopwatch]::StartNew()) } | Should -Throw -ErrorId 'Clc.UnsafeArchive*'
            } finally { $stream.Dispose() }
        }
    }
    It 'hashes <Size> binary bytes in reads of up to <Chunk> bytes' -ForEach @(
        # CRC-32 values from zlib.crc32 over the repeating byte sequence 0..255.
        @{Size=0; Chunk=65536; Crc='00000000'}, @{Size=1; Chunk=65536; Crc='d202ef8d'},
        @{Size=256; Chunk=65536; Crc='29058c73'}, @{Size=65536; Chunk=65536; Crc='b11de6a1'},
        @{Size=131089; Chunk=65536; Crc='95c0f45c'}, @{Size=131089; Chunk=997; Crc='95c0f45c'}
    ) {
        if ($null -eq ('Clc.Test.ShortReadStream' -as [type])) {
            Add-Type -TypeDefinition @'
namespace Clc.Test {
    public sealed class ShortReadStream : System.IO.MemoryStream {
        private readonly int chunk;
        public ShortReadStream(byte[] bytes, int chunk) : base(bytes) { this.chunk = chunk; }
        public override int Read(byte[] buffer, int offset, int count) =>
            base.Read(buffer, offset, System.Math.Min(count, chunk));
    }
}
'@
        }
        $bytes = [byte[]]::new($Size)
        $pattern = [byte[]](0..255)
        for ($i = 0; $i -lt $Size; $i += $pattern.Length) {
            [Array]::Copy($pattern,0,$bytes,$i,[Math]::Min($pattern.Length,$Size-$i))
        }
        $stream = [Clc.Test.ShortReadStream]::new($bytes,$Chunk)
        try {
            foreach ($capture in @($false,$true)) {
                $stream.Position = 0
                $digest = & (Get-Module Clc.Deployment) {
                    param($Source,$Capture)
                    Read-ClcZipPayload $Source $Source.Length ([Diagnostics.Stopwatch]::StartNew()) -Capture:$Capture
                } $stream $capture
                $digest.crc | Should -BeOfType ([uint32])
                $digest.crc.ToString('x8') | Should -BeExactly $Crc
                $digest.length | Should -Be $Size
                $digest.sha256 | Should -BeExactly ([Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes)))
                if ($capture) {
                    ($digest.bytes -is [byte[]]) | Should -BeTrue
                    [Linq.Enumerable]::SequenceEqual[byte]($bytes,$digest.bytes) | Should -BeTrue
                } else {
                    ($null -eq $digest.bytes) | Should -BeTrue
                }
            }
        } finally { $stream.Dispose() }
    }
    It 'rejects a ZIP payload when its deadline has expired, including at EOF' {
        & (Get-Module Clc.Deployment) {
            $seconds = $script:ClcLimits.Seconds
            try {
                $script:ClcLimits.Seconds = 0
                foreach ($size in @(0,1)) {
                    $stream = [IO.MemoryStream]::new([byte[]]::new($size))
                    try {
                        { Read-ClcZipPayload $stream $size ([Diagnostics.Stopwatch]::StartNew()) } | Should -Throw -ErrorId 'Clc.UnsafeArchive*'
                    } finally { $stream.Dispose() }
                }
            } finally { $script:ClcLimits.Seconds = $seconds }
        }
    }
}
