param(
  [string]$Proj,        # FPGA-Manager-Projektordner
  [string]$Template,    # vorhandene Modulbeschreibung (fuer den Standard-<values>-Block)
  [string]$OutDir
)
$ErrorActionPreference = 'Stop'
$px    = [xml](Get-Content "$Proj\project.xml" -Raw)
$name  = Split-Path $Proj -Leaf
$sv    = @{}; foreach ($s in $px.Project.Sysvars.Sysvar) { $sv["$($s.Name)|$($s.Channel)"] = $s }

# Registerbelegung aus dem generierten Wrapper
$map = @()
foreach ($l in Get-Content "$Proj\quartus\HDL\user\vt5838_dsp_user.vhd") {
  if ($l -match '^\s*(\w+)_ch(\d+)(\(0\))?\s*=>\s*(i_invar|o_outvar)\((\d+)\)\((\d+)(\s+downto\s+(\d+))?\)') {
    $hi = [int]$Matches[6]; $lo = if ($Matches[8]) { [int]$Matches[8] } else { $hi }
    $map += [pscustomobject]@{ Name = $Matches[1]; Key = "$($Matches[1])|$($Matches[2])"; Dir = $Matches[4]; Word = [int]$Matches[5]; Lo = $lo; Bits = $hi - $lo + 1 }
  }
}
$inp = $map | Where-Object Dir -eq 'i_invar'  | Sort-Object Word, Lo
$out = $map | Where-Object Dir -eq 'o_outvar' | Sort-Object Word, Lo
foreach ($m in $map) { if (-not $sv.ContainsKey($m.Key)) { throw "Sysvar $($m.Key) fehlt in project.xml" }
                       if ([int]$sv[$m.Key].Bits -ne $m.Bits) { throw "Bitbreite $($m.Key): xml $($sv[$m.Key].Bits) / vhd $($m.Bits)" } }

$readLen    = [int](8 + 4 * (($out | Measure-Object Word -Maximum).Maximum + 1))
$writeStart = 0x400 + 3 * $readLen
$writeLen   = [int](4 * (($inp | Measure-Object Word -Maximum).Maximum + 1))
$dpramLen   = $writeStart + 3 * $writeLen

# VDID aus dem UFP-Header (Byte 64..79)
$ufp  = [IO.File]::ReadAllBytes("$Proj\bin\VT5838_dsp_user.ufp")
$vdid = (($ufp[64..79] | ForEach-Object { $_.ToString('X2') }) -join '') + '00000000'

function Addr($base, $m) { $b = [int]($base + 4 * $m.Word + [math]::Floor($m.Lo / 8)); $bit = $m.Lo % 8
  if ($m.Bits -lt 8 -and $bit -ne 0) { '{0:X4}:{1:X2}' -f $b, $bit } else { '{0:X4}' -f $b } }
function Dflt($m) { $d = $sv[$m.Key].DefaultValue; if ($d -eq '') { return '' }
  # Variablen unter 8 Bit: ein Byte mit dem Wert (wie im FPGA Manager, z.B. b="103C:01" d="00")
  $v = [long]$d; $n = [int][math]::Ceiling($m.Bits / 8); $s = ''; for ($i = 0; $i -lt $n; $i++) { $s += (($v -shr (8 * $i)) -band 0xFF).ToString('X2') }
  " d=""$s""" }
function DType($m, $dir) { $uns = if ($m.Bits -eq 1) { 'true' } else { 'false' }
  "<dataType>`n<integer bitLength=""{0:X4}"" unsigned=""$uns"" float$dir=""false"" >`n</integer>`n</dataType>" -f $m.Bits }

$t = Get-Content $Template -Raw
$values = [regex]::Match($t, '(?s)<values>.*</values>').Value

$sb = New-Object Text.StringBuilder
[void]$sb.Append("<?xml version=""1.0"" encoding=""UTF-8""?>`n<modules version=""1"" >`n")
[void]$sb.Append(('<module interface="0001" dpramStartAddress="1000" productCode="0016CE00" dpramLength="{0:X4}" name="{1}" VDID="{2}" >' -f $dpramLen, $name, $vdid) + "`n")
[void]$sb.Append("$values`n<customValues>`n")
[void]$sb.Append(('<readBlock len="{0:X4}" start="0400" sync="true" >' -f $readLen) + "`n")
[void]$sb.Append(('<readValue id="02{0:X4}00" b="0400" >' -f @($out).Count) + "`n<dataType>`n<timestamp>`n</timestamp>`n</dataType>`n</readValue>`n")
$id = 0
foreach ($m in $out) { [void]$sb.Append(('<readValue id="02{0:X4}00" b="{1}" name="{2}" >' -f $id, (Addr 0x408 $m), $m.Name) + "`n" + (DType $m 'Output') + "`n</readValue>`n"); $id++ }
[void]$sb.Append("</readBlock>`n")
[void]$sb.Append(('<writeBlock len="{0:X4}" start="{1:X4}" sync="true" >' -f $writeLen, $writeStart) + "`n")
$id = 0
foreach ($m in $inp) { [void]$sb.Append(('<writeValue id="82{0:X4}00" b="{1}" name="{2}"{3} >' -f $id, (Addr $writeStart $m), $m.Name, (Dflt $m)) + "`n" + (DType $m 'Input') + "`n</writeValue>`n"); $id++ }
[void]$sb.Append("</writeBlock>`n</customValues>`n</module></modules>`n")

New-Item -ItemType Directory -Force $OutDir | Out-Null
$file = Join-Path $OutDir ("Moduledescription_5838_{0}-0.xml" -f ($name -replace '_', '-'))
[IO.File]::WriteAllText($file, $sb.ToString().Replace("`n", "`r`n"), (New-Object Text.UTF8Encoding($false)))
[xml](Get-Content $file -Raw) | Out-Null   # Wohlgeformtheit pruefen
"geschrieben: $file"
"VDID=$vdid readLen=0x{0:X} writeStart=0x{1:X} writeLen=0x{2:X} dpram=0x{3:X}" -f $readLen, $writeStart, $writeLen, $dpramLen
