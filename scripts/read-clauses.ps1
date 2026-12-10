#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $BasisPath,
    [Parameter(Mandatory)] [string] $StandardsReport,
    [Parameter(Mandatory)] [string] $OutputPath
)
$ErrorActionPreference='Stop'
$file=Get-Item -LiteralPath $BasisPath
$basis=Get-Content -Raw -Encoding UTF8 -LiteralPath $file.FullName | ConvertFrom-Json
$cards=Get-Content -Raw -Encoding UTF8 -LiteralPath $StandardsReport | ConvertFrom-Json
$day=[datetime]::ParseExact($basis.projectDate,'yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
if (-not $basis.project -or -not @($basis.decisions).Count -or -not $basis.decisions) {throw 'Missing project or decisions.'}
$utf8=[Text.UTF8Encoding]::new($false,$true)
$rows=foreach($d in $basis.decisions) {
    foreach($field in 'code','edition','effectiveFrom','clause','sourceUrl','textFile','sha256','basis','adopted','modelField') {
        if ([string]::IsNullOrWhiteSpace([string]$d.$field)) {throw "Missing $field for $($d.code)."}
    }
    $from=[datetime]::ParseExact($d.effectiveFrom,'yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
    if ($from -gt $day) {throw "Future edition: $($d.code)"}
    if ($d.effectiveThrough) {
        $through=[datetime]::ParseExact($d.effectiveThrough,'yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
        if($through -lt $day){throw "Edition expired before project date: $($d.code)"}
    }
    $match=@($cards.documents | Where-Object code -eq $d.code)
    if($match.Count -ne 1 -or $match[0].status -ne 'card_matches'){throw "Unverified card: $($d.code)"}
    $stamp=[datetimeoffset]::Parse($match[0].checkedUtc,[Globalization.CultureInfo]::InvariantCulture)
    if ($stamp.UtcDateTime.Date -ne [datetime]::UtcNow.Date) {throw "Refresh card for this run: $($d.code)"}
    if (([uri]$d.sourceUrl).Scheme -notin 'http','https') {throw 'Expected a source URL.'}
    if ([IO.Path]::IsPathRooted($d.textFile) -or [IO.Path]::GetExtension($d.textFile) -ine '.txt') {throw 'Use a relative UTF-8 text file.'}
    $src=Get-Item -LiteralPath (Join-Path $file.DirectoryName $d.textFile)
    $bytes=[IO.File]::ReadAllBytes($src.FullName)
    $sha=[Security.Cryptography.SHA256]::Create()
    try { $hash=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','') } finally { $sha.Dispose() }
    if ($hash -ine $d.sha256) {throw "Text hash mismatch: $($d.textFile)"}
    $lines=($utf8.GetString($bytes).TrimStart([char]0xFEFF)) -split '\r?\n'
    $first=[int]$d.firstLine; $last=[int]$d.lastLine
    if ($first -lt 1 -or $last -lt $first -or $last -gt $lines.Count) {throw "Invalid excerpt range for $($d.code)"}
    $passage=($lines[($first-1)..($last-1)] -join [Environment]::NewLine).Trim()
    if (-not $passage) {throw 'Empty clause text.'}
    [ordered]@{code=$d.code;edition=$d.edition;effectiveFrom=$d.effectiveFrom;effectiveThrough=$d.effectiveThrough;clause=$d.clause;source=$d.sourceUrl
        sha256=$hash;lines=@($first,$last);text=$passage;basis=$d.basis;adopted=$d.adopted;modelField=$d.modelField;cardChecked=$match[0].checkedUtc}
}
$target=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$json=[ordered]@{project=$basis.project;projectDate=$basis.projectDate;assembledUtc=[datetime]::UtcNow.ToString('o')
    status='excerpts_read_for_engineering_review';decisions=@($rows)} | ConvertTo-Json -Depth 7
$parent=[IO.Path]::GetDirectoryName($target)
$null=[IO.Directory]::CreateDirectory($parent)
$tmp=Join-Path $parent ([IO.Path]::GetRandomFileName())
try {
    [IO.File]::WriteAllText($tmp,$json,$utf8)
    [IO.File]::Move($tmp,$target)
} finally { if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)} }
Write-Output $target
