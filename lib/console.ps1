function Show-Line([string]$Text = "", [string]$Color = "") {
  if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}

function Show-Gate {
  Write-Host ""
  Write-Host "Pre-flight gates, from live answers. A failed gate ends the run before any create:"
  foreach ($g in $S.Gates) {
    $word = if ($g.ok -eq $true) { "passed" } elseif ($g.ok -eq $false) { "failed" } else { "not proven" }
    $color = if ($g.ok -eq $true) { "Green" } elseif ($g.ok -eq $false) { "Red" } else { "Yellow" }
    Write-Host ("  {0,-31} {1,-11} {2}" -f $g.gate, $word, $g.detail) -ForegroundColor $color
  }
}

function Read-Answer([string]$Prompt, [switch]$Secret) {
  if ($Secret) {
    $value = Read-Host -Prompt $Prompt -AsSecureString
    if ($null -eq $value -or $value.Length -eq 0) { return $null }
    return $value
  }
  return [string](Read-Host -Prompt $Prompt)
}

function ConvertFrom-Secure([securestring]$Value) {
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
  try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
