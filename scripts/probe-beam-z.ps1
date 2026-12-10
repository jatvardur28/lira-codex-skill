#requires -Version 5.1
# Run in a fresh Windows PowerShell process with the selected build's COM interop.
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ModelPath,
    [Parameter(Mandatory)] [string] $InteropPath,
    [Parameter(Mandatory)] [string] $OutputDirectory
)

$ErrorActionPreference = 'Stop'
$model = Get-Item -LiteralPath $ModelPath
$interop = Get-Item -LiteralPath $InteropPath
if ($model -isnot [IO.FileInfo] -or $model.Extension -ine '.lir') {
    throw 'ModelPath must be an existing .lir file.'
}
if ($interop -isnot [IO.FileInfo] -or $interop.Extension -ine '.dll') {
    throw 'InteropPath must point to the local managed interop assembly for LiraFemRes.'
}
$outputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$outFile = [IO.Path]::Combine($outputPath, 'beam-z-raw.csv')
if ([IO.File]::Exists($outFile)) {
    throw "Output already exists: $outFile"
}

# Early binding keeps the request code tied to the selected type library.
Add-Type -Path $interop.FullName
Add-Type -ReferencedAssemblies $interop.FullName -TypeDefinition @'
using LiraFemRes;
public static class LiraBeamProbe
{
    public static double ReadMiddleZ(string documentName)
    {
        var results = new LiraResultsAccess();
        var request = (LiraLoadCaseDisplacementsRequest)results.CreateNewRequest(
            LiraRequestEnum.kLiraRequest_LoadCaseDisplacement);
        request.DocumentName = documentName;
        request.Nodes.AddFromString("2");
        request.LoadCases.AddFromString("1");
        return results.LoadCaseDisplacements(request).GetNodeZ(2, 1);
    }
}
'@

$z = [LiraBeamProbe]::ReadMiddleZ($model.BaseName)
if ([double]::IsNaN($z) -or [double]::IsInfinity($z)) {
    throw 'RES returned a non-finite displacement.'
}
$csv = [pscustomobject][ordered]@{
    model_path = $model.FullName
    document_name = $model.BaseName
    load_case_id = 1
    node_id = 2
    component = 'Z'
    value_raw = $z.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    unit_raw = 'unknown'
} | ConvertTo-Csv -NoTypeInformation

$null = [IO.Directory]::CreateDirectory($outputPath)
$tempFile = [IO.Path]::Combine($outputPath, [IO.Path]::GetRandomFileName())
try {
    [IO.File]::WriteAllLines($tempFile, [string[]]$csv, [Text.UTF8Encoding]::new($true))
    [IO.File]::Move($tempFile, $outFile)
} finally {
    if ([IO.File]::Exists($tempFile)) { [IO.File]::Delete($tempFile) }
}
Write-Output $outFile
