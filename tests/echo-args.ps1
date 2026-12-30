# Prints its arguments, one per line. Used by run-tests.ps1.
$args | ForEach-Object { [Console]::Out.WriteLine($_) }
