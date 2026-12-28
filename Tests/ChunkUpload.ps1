#requires -Version 7.3
<#
.SYNOPSIS
    以獨立的本機 IIS 測試站驗證分塊上傳。請使用測試用密碼與專用的上傳目錄。
.DESCRIPTION
    使用預設分塊設定與至少 4 路並行。測試會改動本次產生的暫存檔，
    並將 qa_ 開頭的完成檔留在測試用 UploadPath 供比對。
.EXAMPLE
    .\Tests\ChunkUpload.ps1 -BaseUrl http://localhost:43897/ -Password $testPassword -TestUploadRoot $testUploadPath
#>
param(
    [Parameter(Mandatory)] [Uri]$BaseUrl,
    [Parameter(Mandatory)] [string]$Password,
    [Parameter(Mandatory)] [string]$TestUploadRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$BaseUrl.IsLoopback -or $BaseUrl.Scheme -notin 'http','https') {
    throw 'Use the isolated, local IIS Express instance only.'
}
$root = (Resolve-Path -LiteralPath $TestUploadRoot).Path
$prefix = 'qa_' + [guid]::NewGuid().ToString('N')
$common = @{ pwd = $Password; mode = 'prohibit'; uploadKind = 'file' }
$handler = [Net.Http.HttpClientHandler]::new()
$handler.UseProxy = $false
$handler.AllowAutoRedirect = $false
$handler.MaxConnectionsPerServer = 4
$client = [Net.Http.HttpClient]::new($handler)
$client.BaseAddress = [uri]($BaseUrl.AbsoluteUri.TrimEnd('/') + '/Upload/')
$random = [Random]::new(93856)

function Assert-Condition([bool]$Condition, [string]$Description) {
    if (!$Condition) { throw $Description }
}

function Start-UploadPost([string]$Action, [hashtable]$Fields, [byte[]]$Data) {
    $form = [Net.Http.MultipartFormDataContent]::new()
    foreach ($pair in $Fields.GetEnumerator()) {
        $form.Add([Net.Http.StringContent]::new([string]$pair.Value), ('"' + $pair.Key + '"'))
    }
    if ($null -ne $Data) {
        $part = [Net.Http.ByteArrayContent]::new($Data)
        $part.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
        $form.Add($part, '"chunk"', '"data.bin"')
    }
    [pscustomobject]@{ Action = $Action; Form = $form; Task = $client.PostAsync($Action, $form) }
}

function Receive-UploadPost($Pending, [int[]]$Expected = 200) {
    $response = $null
    try {
        $response = $Pending.Task.GetAwaiter().GetResult()
        $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $actual = [int]$response.StatusCode
        if ($actual -notin $Expected) {
            throw "$($Pending.Action) gave HTTP $actual, expected $Expected. $($text.Substring(0,[Math]::Min(400,$text.Length)))"
        }
        if ($Pending.Action -eq 'ValidatePermission') {
            Assert-Condition ($text -ceq 'OK') 'Validation failed'
        } elseif ($actual -eq 200) {
            ConvertFrom-Json -InputObject $text -AsHashtable
        }
    } finally {
        if ($response) { $response.Dispose() }
        $Pending.Form.Dispose()
    }
}

function Open-TestUpload([string]$Label, [int]$Size) {
    $id = "${prefix}_$Label"
    $name = "$id.bin"
    $fields = $common + @{ uploadId = $id; fileName = $name; relativePath = $name; fileSize = $Size }
    $session = Receive-UploadPost (Start-UploadPost InitializeUpload $fields)
    Assert-Condition ($session.uploadId -ceq $id -and !!$session.uploadToken) "Invalid initialization for $Label"
    Assert-Condition ($session.chunkHashes -is [Collections.IDictionary]) "Missing chunkHashes for $Label"
    [pscustomobject]@{
        Id = $id
        Fields = $common + @{ uploadId = $id; uploadToken = $session.uploadToken }
        FilePath = Join-Path $root $name
        Info = $session
        Count = [int][Math]::Ceiling($Size / $session.chunkSize)
    }
}

function Get-ChunkDigest([byte[]]$Data) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Data)).ToLowerInvariant()
}

function Start-TestChunk($Upload, [int]$Index, [byte[]]$Data, [hashtable]$Override = @{}) {
    $fields = $Upload.Fields + @{
        chunkIndex = $Index
        totalChunks = $Upload.Count
        chunkStart = $Index * $Upload.Info.chunkSize
        chunkHash = Get-ChunkDigest $Data
    }
    foreach ($key in $Override.Keys) { $fields[$key] = $Override[$key] }
    Start-UploadPost UploadChunk $fields $Data
}

function Complete-TestUpload($Upload, [byte[]]$Expected) {
    $result = Receive-UploadPost (Start-UploadPost CompleteUpload $Upload.Fields)
    Assert-Condition ($result.action -eq 'created') "Unexpected completion action $($result.action)"
    $actual = [IO.File]::ReadAllBytes($Upload.FilePath)
    Assert-Condition ([Linq.Enumerable]::SequenceEqual[byte]($actual,$Expected)) "Binary mismatch in $($Upload.FilePath)"
    $leftovers = @(Get-ChildItem -LiteralPath $root -Force -Filter "$($Upload.Id).upload*")
    Assert-Condition ($leftovers.Count -eq 0) "Session files remain for $($Upload.Id)"
    Write-Host "PASS $($Upload.Id) [$($actual.Length) bytes, exact match, session removed]"
}

$validated = $false
try {
    Receive-UploadPost (Start-UploadPost ValidatePermission ($common + @{ parallelThreads = 4 }))
    $validated = $true
    $empty = Open-TestUpload empty 0
    Complete-TestUpload $empty ([byte[]]::new(0))
    $size = $empty.Info.chunkSize
    Assert-Condition ($size -ge 2 -and $size -le 32MB) "Unexpected test chunk size $size"
    foreach ($sample in @{ small = [Math]::Min(117, $size - 1); boundary = $size }.GetEnumerator()) {
        $upload = Open-TestUpload $sample.Key $sample.Value
        $data = [byte[]]::new($sample.Value)
        $random.NextBytes($data)
        $null = Receive-UploadPost (Start-TestChunk $upload 0 $data)
        Complete-TestUpload $upload $data
    }

    $tail = [Math]::Min(71, $size - 1)
    $length = 4 * $size + $tail
    $upload = Open-TestUpload parallel $length
    $expected = [byte[]]::new($length)
    $random.NextBytes($expected)
    $pieces = [byte[][]]::new(5)
    foreach ($i in 0..4) {
        $pieces[$i] = [byte[]]::new([Math]::Min($size, $length - $i * $size))
        [Array]::Copy($expected, $i * $size, $pieces[$i], 0, $pieces[$i].Length)
    }
    $corrupt = $pieces[4].Clone()
    $corrupt[0] = $corrupt[0] -bxor 1
    $tailHash = Get-ChunkDigest $pieces[4]
    $null = Receive-UploadPost (Start-TestChunk $upload 4 $corrupt @{chunkHash=$tailHash}) 422
    Assert-Condition (!(Test-Path -LiteralPath (Join-Path $root "$($upload.Id).upload.tmp"))) 'Failed data written to disk'
    $null = Receive-UploadPost (Start-TestChunk $upload 1 $pieces[4]) 422
    $null = Receive-UploadPost (Start-TestChunk $upload 4 $pieces[4] @{chunkStart=0}) 400
    $null = Receive-UploadPost (Start-TestChunk $upload 4 $pieces[4] @{totalChunks=6}) 400
    $null = Receive-UploadPost (Start-TestChunk $upload 5 $pieces[4]) 400
    $upload = Open-TestUpload parallel $length
    Assert-Condition ($upload.Info.chunkHashes.Count -eq 0 -and $upload.Info.uploadedBytes -eq 0) 'Invalid data was credited'
    Write-Host 'PASS corrupted content, truncation, invalid offset, count and index rejected without credit'

    $null = Receive-UploadPost (Start-TestChunk $upload 4 $pieces[4])
    $null = Receive-UploadPost (Start-TestChunk $upload 4 $pieces[4])
    $null = Receive-UploadPost (Start-TestChunk $upload 4 $corrupt @{chunkHash=$tailHash}) 422
    $null = Receive-UploadPost (Start-UploadPost CompleteUpload $upload.Fields) 409
    Assert-Condition (!(Test-Path -LiteralPath $upload.FilePath)) 'Incomplete file was published'
    $resume = Open-TestUpload parallel $length
    Assert-Condition ($resume.Info.uploadToken -cne $upload.Info.uploadToken) 'Token not rotated'
    Assert-Condition ($resume.Info.isResuming -and $resume.Info.uploadedBytes -eq $tail) 'Bad resume byte count'
    Assert-Condition ($resume.Info.chunkHashes.Count -eq 1 -and $resume.Info.chunkHashes['4'] -ceq $tailHash) 'Wrong resumed hash map'
    $null = Receive-UploadPost (Start-TestChunk $upload 4 $pieces[4]) 409
    Write-Host 'PASS tail first, duplicate, gap, resume count, hash map and token rotation'

    # Post on one authenticated HttpClient before awaiting any response.
    $pending = foreach ($i in 2,0,3,1) { Start-TestChunk $resume $i $pieces[$i] }
    $failures = foreach ($post in $pending) {
        try { $null = Receive-UploadPost $post }
        catch { $_.Exception.Message }
    }
    if ($failures) { throw ($failures -join [Environment]::NewLine) }
    Complete-TestUpload $resume $expected
    Write-Host 'PASS four asynchronous chunk posts in one session'

    # Manipulate only this run's uniquely named test session, never an existing upload.
    $repair = Open-TestUpload repair ($size + $tail)
    $tmp = Join-Path $root "$($repair.Id).upload.tmp"
    $null = Receive-UploadPost (Start-TestChunk $repair 0 $pieces[0])
    $stream = [IO.File]::OpenWrite($tmp)
    try { $stream.SetLength($size - 1) } finally { $stream.Dispose() }
    $null = Receive-UploadPost (Start-TestChunk $repair 1 $pieces[4]) 409
    $repair = Open-TestUpload repair ($size + $tail)
    Assert-Condition ($repair.Info.uploadedBytes -eq 0) 'Truncated range trusted on resume'
    $null = Receive-UploadPost (Start-TestChunk $repair 0 $pieces[0])
    Remove-Item -LiteralPath $tmp
    $null = Receive-UploadPost (Start-TestChunk $repair 1 $pieces[4]) 409
    $repair = Open-TestUpload repair ($size + $tail)
    Assert-Condition ($repair.Info.uploadedBytes -eq 0) 'Missing file trusted on resume'
    $null = Receive-UploadPost (Start-TestChunk $repair 0 $pieces[0])
    $null = Receive-UploadPost (Start-TestChunk $repair 1 $pieces[4])
    $stream = [IO.File]::OpenWrite($tmp)
    try { $stream.SetLength($size + $tail + 10) } finally { $stream.Dispose() }
    $repair = Open-TestUpload repair ($size + $tail)
    Assert-Condition ($repair.Info.uploadedBytes -eq ($size + $tail)) 'Correct ranges lost when removing trailing data'
    # Same metadata, new contents. A valid replacement must not double-count the tail.
    $replacement = Receive-UploadPost (Start-TestChunk $repair 1 $corrupt)
    Assert-Condition ($replacement.uploadedBytes -eq ($size + $tail)) 'Replacement counted twice'
    $complete = [byte[]]::new($size + $tail)
    $pieces[0].CopyTo($complete,0)
    $corrupt.CopyTo($complete,$size)
    Complete-TestUpload $repair $complete
    Write-Host 'PASS recovery of truncated, missing and oversized temp files'
} finally {
    try {
        if ($validated) { Receive-UploadPost (Start-UploadPost ClearValidatedUploadSession @{}) 204 }
    } finally {
        $client.Dispose()
    }
}
