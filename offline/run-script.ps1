#Requires -Version 7.4
param(
  [Parameter(Mandatory)][string]$Script,
  [Parameter(Mandatory)][string]$ApiBase,
  [string]$RunTag = "",
  [string]$AnswersB64 = "",
  [string]$Mode = "",
  [string]$OutDir = "",
  [string]$StopAfterScenario = "",
  [string]$ManualFile = ""
)
$ErrorActionPreference = "Stop"

$QueuedAnswers = [System.Collections.Generic.Queue[string]]::new()
if ($AnswersB64) {
  $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($AnswersB64))
  foreach ($answer in ($json | ConvertFrom-Json)) { $QueuedAnswers.Enqueue([string]$answer) }
}

function Read-Host {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSAvoidOverwritingBuiltInCmdlets", "", Justification = "The offline tests answer the prompts of the script from a queue.")]
  [CmdletBinding()]
  param([Parameter(Position = 0)][object]$Prompt, [switch]$AsSecureString)
  $Host.UI.WriteLine(("{0}: (test answer)" -f $Prompt))
  $text = if ($QueuedAnswers.Count -gt 0) { $QueuedAnswers.Dequeue() } else { "" }
  if (-not $AsSecureString) { return $text }
  if ($text -eq "") { return $null }
  $secure = [securestring]::new()
  foreach ($ch in $text.ToCharArray()) { $secure.AppendChar($ch) }
  $secure.MakeReadOnly()
  return $secure
}

$arguments = @{ ApiBase = $ApiBase }
if ($RunTag) { $arguments.RunTag = $RunTag }
if ($Mode) { $arguments.Mode = $Mode }
if ($OutDir) { $arguments.OutDir = $OutDir }
if ($StopAfterScenario) { $arguments.StopAfterScenario = $StopAfterScenario }
if ($ManualFile) { $arguments.ManualFile = $ManualFile }
& $Script @arguments | ForEach-Object { "@@OUT@@" + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$_)) }
"@@EXIT@@" + $LASTEXITCODE
