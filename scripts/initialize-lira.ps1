#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $OutputDirectory,
    [string] $ProgId, [string] $DatabaseDirectory, [string] $SettingDirectory,
    [string] $DataDirectory, [string] $ResultDirectory,
    [string] $ReferenceEnvironment, [string[]] $RequiredCatalogue, [string[]] $MaterialFile
)
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop' -or -not [Environment]::Is64BitProcess) {
    throw 'Run this profile in x64 Windows PowerShell 5.1.'
}
$classes = 'Registry::HKEY_CLASSES_ROOT'
$validName = '^Lira(?:Sapr|Fem)\.Application(?:\.\d+)?$'
if ($ProgId -and $ProgId -notmatch $validName) { throw 'Unsupported VIZOR ProgID.' }
$names = if ($ProgId) { $ProgId } else { (Get-ChildItem -LiteralPath $classes -Name) -match $validName }
$servers = @(foreach ($name in $names) {
    $cls = (Get-Item -LiteralPath "$classes\$name\CLSID").GetValue('')
    $cmd = (Get-Item -LiteralPath "$classes\CLSID\$cls\LocalServer32").GetValue('')
    if ($cmd -notmatch '^\s*"?(.+?\.exe)"?(?:\s|$)') { throw "Invalid registration: $name" }
    [pscustomobject]@{progid=$name.ToString();clsid=$cls.ToString();exe=(Get-Item -LiteralPath $Matches[1]).FullName}
})
if ($servers.Count -eq 0) { throw 'No registered VIZOR automation server found.' }
if (@($servers | Group-Object clsid).Count -gt 1) { throw 'Multiple VIZOR servers: specify -ProgId.' }
$server = $servers | Sort-Object progid -Descending | Select-Object -First 1
$bin = Split-Path $server.exe -Parent
$resFile = Get-Item -LiteralPath (Join-Path $bin 'LiraResAPI.dll')
$configKeys = @(foreach ($brand in 'LIRA SAPR','LIRA-FEM') {
    $key = "HKCU:\Software\$brand"
    if (Test-Path -LiteralPath $key) {
        foreach ($version in Get-ChildItem -LiteralPath $key) {
            $dirs = Get-ItemProperty -LiteralPath (Join-Path $version.PSPath 'Directories') -ErrorAction SilentlyContinue
            if ($dirs.BaseDirectory -and $server.exe.StartsWith(([IO.Path]::GetFullPath($dirs.BaseDirectory).TrimEnd('\')+'\'),[StringComparison]::OrdinalIgnoreCase)) { $dirs }
        }
    }
})
if ($configKeys.Count -gt 1) { throw 'Multiple matching product settings keys. Inspect the selected Windows profile.' }
$config = $configKeys | Select-Object -First 1
if (-not $SettingDirectory) { $SettingDirectory=$config.SettingDirectory }
if (-not $DataDirectory) { $DataDirectory=$config.DataDirectory }
if (-not $ResultDirectory) { $ResultDirectory=$config.ResultDirectory }
if (-not $DatabaseDirectory) {
    $base = 'HKLM:\SOFTWARE'
    $candidates = @(foreach ($key in "$base\WOW6432Node\LIRA SAPR\Shared\Directories","$base\LIRA SAPR\Shared\Directories") {
        (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).DatabaseDirectory
    })
    $candidates = @($candidates | Where-Object { $_ } | Sort-Object -Unique)
    if ($candidates.Count -eq 1) { $DatabaseDirectory=$candidates[0] }
}
$paths = [ordered]@{SettingDirectory=$SettingDirectory;DatabaseDirectory=$DatabaseDirectory;DataDirectory=$DataDirectory;ResultDirectory=$ResultDirectory}
foreach ($key in @($paths.Keys)) {
    if (-not $paths[$key] -or -not (Test-Path -LiteralPath $paths[$key] -PathType Container)) { throw "Missing $key. Pass the directory shown in VIZOR settings." }
    $paths[$key]=(Get-Item -LiteralPath $paths[$key]).FullName
}
$inventory = @(foreach ($f in Get-ChildItem -LiteralPath $paths.DatabaseDirectory -File -Filter '*.srt') {
    [pscustomobject]@{name=$f.Name;sha256=(Get-FileHash -LiteralPath $f.FullName).Hash}
})
if (-not $inventory.Count) { throw 'No readable section catalogues (*.srt) in DatabaseDirectory.' }
$reference = if ($ReferenceEnvironment) {Get-Content -Raw -Encoding UTF8 -LiteralPath $ReferenceEnvironment | ConvertFrom-Json}
if ($reference -and -not $RequiredCatalogue) {
    $RequiredCatalogue = if ($reference.requiredCatalogues) {$reference.requiredCatalogues} else {$reference.catalogues.name}
}
foreach ($name in $RequiredCatalogue) {
    $actual=@($inventory | Where-Object name -eq $name)
    if ($actual.Count -ne 1) {throw "Required catalogue missing: $name"}
    if ($reference) {
        $expected=@($reference.catalogues | Where-Object name -eq $name)
        if ($expected.Count -ne 1 -or $expected[0].sha256 -ne $actual[0].sha256) {throw "Catalogue differs from reference: $name"}
    }
}
if ($reference -and -not $MaterialFile) { $MaterialFile=@($reference.materialFiles | ForEach-Object {if($_){$_.name}}) }
$materials=@(foreach ($name in $MaterialFile) {
    if ([IO.Path]::GetFileName($name) -ne $name -or -not $name) {throw 'Expected a material settings file name.'}
    $hash=(Get-FileHash -LiteralPath (Join-Path $paths.SettingDirectory $name)).Hash
    if ($reference) {
        $expected=@($reference.materialFiles | Where-Object name -eq $name)
        if ($expected.Count -ne 1 -or $expected[0].sha256 -ne $hash) {throw "Material settings differ from reference: $name"}
    }
    [pscustomobject]@{name=$name;sha256=$hash}
})
$dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
if (Test-Path -LiteralPath $dest) { throw 'Choose a new environment directory.' }
$stage = Join-Path (Split-Path $dest -Parent) ([guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($stage)
try {
    Add-Type -Path (Join-Path $PSScriptRoot 'LiraInterop.cs')
    [LiraInterop]::Build($server.exe,(Join-Path $stage 'Interop.LiraModel.dll'),'LiraModel')
    $interop = Join-Path $stage 'Interop.LiraFemRes.dll'
    [LiraInterop]::Build($resFile.FullName,$interop,'LiraFemRes')
    $asm=[Reflection.Assembly]::ReflectionOnlyLoad([IO.File]::ReadAllBytes($interop))
    $class=$asm.GetType('LiraFemRes.LiraResultsAccessClass',$true)
    $dllReg=(Get-Item -LiteralPath ("$classes\CLSID\{"+$class.GUID+"}\InprocServer32")).GetValue('')
    if ((Get-Item -LiteralPath $dllReg.Trim('"')).FullName -ine $resFile.FullName) { throw 'RES registration points to a different installation.' }
    $envInfo = [ordered]@{progid=$server.progid;clsid=$server.clsid;exe=$server.exe;build=(Get-Item -LiteralPath $server.exe).VersionInfo.FileVersion
        exeHash=(Get-FileHash -LiteralPath $server.exe).Hash;res=$resFile.FullName;resHash=(Get-FileHash -LiteralPath $resFile.FullName).Hash
        directories=$paths;catalogues=$inventory;requiredCatalogues=@($RequiredCatalogue | Where-Object {$_})
        materialFiles=$materials;createdUtc=[datetime]::UtcNow.ToString('o')}
    $json = $envInfo | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText((Join-Path $stage 'environment.json'),$json,[Text.UTF8Encoding]::new($false))
    [IO.Directory]::Move($stage,$dest)
} finally {
    if ([IO.Directory]::Exists($stage)) {
        foreach ($name in 'Interop.LiraModel.dll','Interop.LiraFemRes.dll','environment.json') {
            $tmp=Join-Path $stage $name
            if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
        }
        [IO.Directory]::Delete($stage)
    }
}
Write-Output (Join-Path $dest 'environment.json')
