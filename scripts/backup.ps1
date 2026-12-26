# Save the database to backups\<database>-<time>.dump. Asks for the password.
#   powershell -ExecutionPolicy Bypass -File scripts\backup.ps1 [-Database mcq] [-User postgres]
# Restore into a NEW database (never over the live one):
#   createdb -U postgres mcq_restored
#   psql -U postgres -d mcq_restored -f db\roles_v3.sql
#   pg_restore -U postgres -d mcq_restored --exit-on-error backups\<file>.dump
param([string]$Database, [string]$User = 'postgres', [string]$HostName = 'localhost', [int]$Port = 5432)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
if (-not $Database) {
    $line = Select-String -Path (Join-Path $root 'backend\.env') -Pattern '^DB_NAME=(.+)$'
    $Database = $line.Matches[0].Groups[1].Value.Trim()
}
$command = Get-Command pg_dump -ErrorAction SilentlyContinue
if ($command) { $pgDump = $command.Source }
else {
    $pgDump = Get-ChildItem "$env:ProgramFiles\PostgreSQL\*\bin\pg_dump.exe" |
        Sort-Object { [int]$_.Directory.Parent.Name } | Select-Object -Last 1 -ExpandProperty FullName
}
if (-not $pgDump) { throw 'pg_dump was not found. Install the PostgreSQL client tools.' }

$folder = Join-Path $root 'backups'
New-Item -ItemType Directory -Force $folder | Out-Null
$file = Join-Path $folder "$Database-$(Get-Date -Format yyyyMMdd-HHmmss).dump"
& $pgDump -h $HostName -p $Port -U $User -d $Database -Fc -f $file
if ($LASTEXITCODE -ne 0) {
    if (Test-Path $file) { Remove-Item $file }
    throw 'The backup failed.'
}
Write-Host "Saved $file"
