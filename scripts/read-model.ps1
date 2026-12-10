#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $EnvironmentDirectory,
    [Parameter(Mandatory)] [string] $ModelPath,
    [Parameter(Mandatory)] [string] $OutputDirectory
)
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop' -or -not [Environment]::Is64BitProcess) {throw 'Use x64 Windows PowerShell 5.1.'}
$envDir=(Get-Item -LiteralPath $EnvironmentDirectory).FullName
$info=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $envDir 'environment.json') | ConvertFrom-Json
$registered=(Get-Item -LiteralPath ("Registry::HKEY_CLASSES_ROOT\CLSID\{0}\LocalServer32" -f $info.clsid)).GetValue('')
if ($registered -notmatch '^\s*"?(.+?\.exe)"?(?:\s|$)' -or $Matches[1] -ine $info.exe) {throw 'VIZOR registration changed; initialize again.'}
if ((Get-FileHash -LiteralPath $info.exe).Hash -ne $info.exeHash) {throw 'VIZOR build changed; initialize again.'}
$source=Get-Item -LiteralPath $ModelPath
if ($source -isnot [IO.FileInfo] -or $source.Extension -ine '.lir') {throw 'An existing .lir is required.'}
$out=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
if (Test-Path -LiteralPath $out) {throw 'Choose a new run directory.'}
$null=New-Item -ItemType Directory -Path $out -ErrorAction Stop
$manifest=[ordered]@{status='in_progress';product=$info.progid;build=$info.build;model=$source.FullName;sourceSha256=(Get-FileHash -LiteralPath $source.FullName).Hash;results='not_requested'}
$manifestFile=Join-Path $out 'manifest.json'
function Write-Manifest {
    [IO.File]::WriteAllText($manifestFile,($manifest | ConvertTo-Json -Depth 6),[Text.UTF8Encoding]::new($false))
}
Write-Manifest
$copyDir=[IO.Directory]::CreateDirectory((Join-Path $out 'input'))
$copy=Join-Path $copyDir.FullName $source.Name
$app=$null
$previous=$null
try {
    Copy-Item -LiteralPath $source.FullName -Destination $copy
    if ((Get-FileHash -LiteralPath $copy).Hash -ne $manifest.sourceSha256) {throw 'Input changed during copy.'}
    $assembly=Join-Path $envDir 'Interop.LiraModel.dll'
    Add-Type -Path $assembly
    Add-Type -ReferencedAssemblies $assembly -TypeDefinition @'
using LiraModel;
public static class ReadLiraTable {
    public static string Text(object group, string enumName) {
        var type = (LiraTableEnum)System.Enum.Parse(typeof(LiraTableEnum), enumName);
        var table = (ILiraTable)((ILiraTables)group).CreateNewItem(type);
        object cells = "";
        table.GetContents(ref cells);
        return (string)cells;
    }
}
'@
    $existing=@(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($info.exe)) -ErrorAction SilentlyContinue)
    $app=New-Object -ComObject $info.progid
    $previous=$app.ActiveDocument
    $msg=''
    $doc=$app.OpenDocument($copy,$false,$false,[ref]$msg)
    if (-not $doc -or $doc.PathName -ine $copy -or $app.ActiveDocument.PathName -ine $copy) {throw "Model identity mismatch: $msg"}
    $manifest.openMessages=$msg
    $u=$app.MeasurementUnits
    $lengthUnit=[Enum]::GetName([LiraModel.LiraUnitsGeometryEnum], [int]$u.Geometry)
    $manifest.tableUnits=@{coordinates=$lengthUnit;displacementsCode=$u.Displacements;forces1Code=$u.Forces1;forces2Code=$u.Forces2}
    $manifest.tableModifiedBefore=[bool]$doc.IsModified()
    $group=$doc.AllTables
    $elementEnum='kLiraTable_Elements_TypeAndNodes'
    if (-not [Enum]::IsDefined([LiraModel.LiraTableEnum],$elementEnum)) {$elementEnum='kLiraTable_Elements_TypeAndNumbersOfNodes'}
    $ids=@{}
    $counts=[ordered]@{}
    foreach ($spec in @(@('nodes','kLiraTable_Nodes_Coordinates'),@('elements',$elementEnum),@('supports','kLiraTable_Nodes_Restraints'))) {
        $kind=$spec[0]
        $tsv=[ReadLiraTable]::Text($group,$spec[1])
        $seen=@{}
        $records=@(foreach ($line in ($tsv -split '\r?\n')) {
            if (-not $line.Trim()) {continue}
            $fields=[regex]::Split($line,"`t")
            # VIZOR terminates each TSV row with a tab, including rows with an empty last DOF.
            if ($fields[-1] -ne '') {throw 'Unrecognized TSV layout.'}
            $fields=$fields[0..($fields.Count-2)]
            $id=[int]$fields[0]
            if ($id -lt 1 -or $seen.ContainsKey($id)) {throw "Invalid or duplicate ID in $kind."}
            $seen[$id]=$true
            if ($kind -eq 'nodes') {
                if ($fields.Count -ne 4) {throw 'Coordinate layout differs.'}
                $xyz=foreach($s in $fields[1..3]) {
                    $value=[double]::Parse($s.Replace(',','.'),[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture)
                    if ([double]::IsNaN($value) -or [double]::IsInfinity($value)) {throw 'Non-finite coordinate.'}
                    $value.ToString('R',[Globalization.CultureInfo]::InvariantCulture)
                }
                $ids[$id]=$true
                [pscustomobject][ordered]@{node_id=$id;x=$xyz[0];y=$xyz[1];z=$xyz[2]}
            } elseif ($kind -eq 'elements') {
                if ($fields.Count -ne 3) {throw 'Element layout differs.'}
                foreach($node in ($fields[2] -split ',')){if(-not $ids.ContainsKey([int]$node)){throw "Unknown node on element $id."}}
                [pscustomobject][ordered]@{element_id=$id;fe_type=[int]$fields[1];ordered_node_ids=$fields[2]}
            } else {
                if (-not $ids.ContainsKey($id) -or $fields.Count -lt 2 -or $fields.Count -gt 8) {throw 'Restraint layout differs.'}
                # Preserve raw column order: active DOFs depend on the model system.
                $flags=@($fields[1..($fields.Count-1)])
                if (@($flags | Where-Object {$_ -notin '','0','1'}).Count) {throw 'Unknown restraint flag.'}
                if ($flags -contains '1') { [pscustomobject][ordered]@{node_id=$id;dof_flags=($flags -join '|');system_label=$doc.SystemLabel} }
            }
        })
        $counts[$kind]=$records.Count
        $path=Join-Path $out "$kind.csv"
        if ($records.Count) { $records | Export-Csv -Encoding UTF8 -NoTypeInformation -LiteralPath $path }
        else {
            $header=@{nodes='node_id,x,y,z';elements='element_id,fe_type,ordered_node_ids';supports='node_id,dof_flags,system_label'}[$kind]
            [IO.File]::WriteAllText($path,$header+[Environment]::NewLine,[Text.UTF8Encoding]::new($true))
        }
    }
    $manifest.tableModifiedAfter=[bool]$doc.IsModified()
    $manifest.rows=$counts
    if ((Get-FileHash -LiteralPath $source.FullName).Hash -ne $manifest.sourceSha256 -or (Get-FileHash -LiteralPath $copy).Hash -ne $manifest.sourceSha256) {throw 'Model bytes changed.'}
    $manifest.status='geometry_read'
} catch {
    $manifest.status='error'
    $manifest.error=$_.Exception.GetBaseException().Message
    throw
} finally {
    Write-Manifest
    if ($app -and $app.ActiveDocument -and $app.ActiveDocument.PathName -ieq $copy) {
        if ($previous) { $previous.Activate() }
        elseif ($existing.Count -eq 0 -and $app.DocumentCount -eq 1) { $app.UnLock() }
    }
}
Write-Output $manifestFile
