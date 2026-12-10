#requires -Version 5.1
[CmdletBinding()]
param(
    [string] $BeamZCsv, [string] $ExpectedDocumentName,
    [ValidateSet('m','mm','cm')] [string] $RawLengthUnit
)
$ErrorActionPreference = 'Stop'
# Beam6m_A. Independent unit-load integral, in N and m.
$length = 6.0
$force = 12000.0
$ei = 200e9 * 0.12 * [math]::Pow(0.20,3) / 12
$left = $force * 0.5
$right = $force - $left
$half = $length / 2
function Get-VirtualWorkDensity([double]$x) {
    $arm = [math]::Min($x, $length - $x)
    return ($left * $arm) * (0.5 * $arm) / $ei
}
# The product of moments is quadratic on each half; Simpson integration is exact.
$z = -2 * ($half/6) * ((Get-VirtualWorkDensity 0) + 4*(Get-VirtualWorkDensity ($half/2)) + (Get-VirtualWorkDensity $half))
$zMm = 1000*$z
if ([math]::Abs($zMm + 3.375) -gt 1e-10 -or ($left+$right) -ne $force) { throw 'Reference check failed.' }

# Separate published LIRA-FEM test 1.23. Tip deflection, rotation and support moment.
$p = 5000.0
$span = 3.0
$rigidity = 2.0e11 * 2.44e-6
$tipMm = -1000*$p*[math]::Pow($span,3)/(3*$rigidity)
$theta = $p*$span*$span/(2*$rigidity)
$moment = -$p*$span/1000
# Half a unit in the last displayed digit, plus floating-point tolerance.
$publishedPass = [math]::Abs($tipMm + 92.21) -le 0.0050001 -and [math]::Abs($theta - 0.0461) -le 0.00005001 -and [math]::Abs($moment + 15.0) -le 0.050001
if (-not $publishedPass) { throw 'Published cantilever benchmark differs.' }
$result=[ordered]@{
    beam6m=[ordered]@{leftKN=$left/1000;rightKN=$right/1000;midMomentKNm=$left*$half/1000;zMm=$zMm;liveDisplacement='not_compared'}
    publishedCantilever=[ordered]@{source='https://help.lirasapr.com/ru-ru/section-1/test-1-23.html';independentZmm=$tipMm;publishedZmm=-92.21
        independentRotationRad=$theta;publishedRotationRad=0.0461;independentMomentKNm=$moment;publishedMomentKNm=-15.0;withinDisplayPrecision=$publishedPass}
}
if ($BeamZCsv) {
    if (-not $ExpectedDocumentName -or -not $RawLengthUnit) {throw 'Provide the verified unit and expected document name.'}
    $rows=@(Import-Csv -Encoding UTF8 -LiteralPath $BeamZCsv)
    if ($rows.Count -ne 1) {throw 'Expected one displacement row.'}
    $r=$rows[0]
    if ($r.node_id -ne '2' -or $r.load_case_id -ne '1' -or $r.component -cne 'Z' -or $r.document_name -ine $ExpectedDocumentName) {throw 'Result identity mismatch.'}
    if ($r.unit_raw -ne 'unknown' -and $r.unit_raw -cne $RawLengthUnit) {throw 'Conflicting result units.'}
    $value=[double]::Parse($r.value_raw,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture)
    if ([double]::IsInfinity($value) -or [double]::IsNaN($value)) {throw 'Invalid result.'}
    $measured=$value*@{m=1000;cm=10;mm=1}[$RawLengthUnit]
    $result.beam6m.observedZmm=$measured
    $result.beam6m.deltaMm=$measured-$zMm
    $result.beam6m.liveDisplacement=if([math]::Abs($measured-$zMm) -le 0.001*[Math]::Abs($zMm)) {'pass'} else {'fail'}
}
$result | ConvertTo-Json -Depth 4
if ($result.beam6m.liveDisplacement -eq 'fail') {exit 2}
