#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ReportPath,
    [string[]] $Code
)
$ErrorActionPreference = 'Stop'
$catalogPath = Join-Path $PSScriptRoot '../references/standards.json'
$catalog = Get-Content -Raw -Encoding UTF8 -LiteralPath $catalogPath | ConvertFrom-Json
$docs = @($catalog.documents)
if ($Code) {
    foreach ($id in $Code) { if ($docs.code -notcontains $id) { throw "Unknown document: $id" } }
    $docs = @($docs | Where-Object { $Code -contains $_.code })
}
$file = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportPath)
if (Test-Path -LiteralPath $file) { throw "Existing report: $file" }
$rows = foreach ($d in $docs) {
    $row = [ordered]@{code=$d.code; card=$d.card; checkedUtc=[DateTime]::UtcNow.ToString('o')
        status='unverified'; changes=@(); detail=''; comparison=''; title=''}
    try {
        $uri = [uri]$d.card
        if ($uri.Scheme -ne 'https' -or $uri.Host -ne 'protect.gost.ru') { throw 'Unexpected source' }
        $reply = Invoke-WebRequest -UseBasicParsing -Uri $uri -TimeoutSec 12 -MaximumRedirection 0 -ErrorAction Stop
        $html = [string]$reply.Content
        $heading = [regex]::Match($html, '(?is)<h1\b[^>]*>\s*([^<>]+?)\s*</h1>')
        if (-not $heading.Success -or $heading.Groups[1].Value.Trim() -ne $d.code) { throw 'Card identity mismatch' }
        $html = $html.Substring($heading.Index)
        $flat = [Net.WebUtility]::HtmlDecode(($html -replace '(?s)<[^>]+>', ' ')) -replace '\s+', ' '
        $row.title = $d.title
        if (-not $flat.Contains($d.title) -or $flat -notmatch ' Действует\s+Библиография') { throw 'Status or title changed; inspect card' }
        if ($html -notmatch 'data-tab-panel="viewer"' -or $flat -notmatch 'Изменения и поправки') { throw 'Incomplete card' }
        $links = @{}
        foreach ($a in [regex]::Matches($html,'(?is)<a\b[^>]*href="(/(?:sp|gost)/changesdetails/[a-f0-9-]+)"[^>]*>(.*?)</a>')) {
            $label = ([Net.WebUtility]::HtmlDecode(($a.Groups[2].Value -replace '(?s)<[^>]+>', ' ')) -replace '\s+',' ').Trim()
            $match = [regex]::Match($label, '^(Изменение\s*№\s*\d+|Поправка)\s+к\s+' + [regex]::Escape($d.code) + '(?:\s|$)')
            if (-not $match.Success) { throw "Unrecognized change label: $label" }
            $links[$a.Groups[1].Value] = $match.Groups[1].Value -replace '№\s+', '№'
        }
        $row.changes = @(foreach ($path in ($links.Keys | Sort-Object)) { [ordered]@{entry=$links[$path]; url="https://protect.gost.ru$path"} })
        $labels = @($links.Values | Sort-Object) -join '|'
        $expected = @($d.changeEntries | Sort-Object) -join '|'
        if ($labels -ne $expected) { throw 'List of changes differs from packaged snapshot' }
        if ($null -ne $d.changeUrls -and ((@($row.changes | ForEach-Object {$_.url} | Sort-Object) -join '|') -ne (@($d.changeUrls | Sort-Object) -join '|'))) { throw 'Change card identity differs' }
        $row.status = 'card_matches'
        $row.comparison = 'Card metadata only. Read applicable clauses and verify effective dates.'
    } catch { $row.detail = $_.Exception.Message }
    [pscustomobject]$row
}
$report = [ordered]@{baselineDate=$catalog.checkedOn; documents=@($rows)}
$json = $report | ConvertTo-Json -Depth 7
$parent = [IO.Path]::GetDirectoryName($file)
$null = [IO.Directory]::CreateDirectory($parent)
$tmp = Join-Path $parent ([IO.Path]::GetRandomFileName())
try {
    [IO.File]::WriteAllText($tmp,$json,[Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tmp,$file)
} finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
Write-Output $file
if (@($rows | Where-Object status -ne 'card_matches').Count) { exit 2 }
