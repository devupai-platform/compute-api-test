function Show-ManualGpuCommand([int[]]$Fleet) {
  Show-Line "Manual GPU step. The fleet instances are running. Run one command per instance in PowerShell 7, with ssh and the private key of the public key saved in your account:"
  foreach ($n in $Fleet) {
    $f = $S.Fleet[$n]
    Show-Line ("  Get-Content -Raw '{0}' | ssh -o StrictHostKeyChecking=accept-new -p {1} {2}@{3} 'python3 - --instance {4} --run-tag {5}' | Add-Content -Encoding utf8NoBOM -Path '{6}'" -f $Run.BenchPath.Replace("'", "''"), $f.Conn.Port, $f.Conn.User, $f.Conn.Host, $n, $S.RunTag, $Run.ManualPath.Replace("'", "''"))
  }
}
