$errors = @()
$tokens = @()
$ast = [System.Management.Automation.Language.Parser]::ParseFile('c:\Users\easygo\Downloads\smt-linux-claude-pick-and-place-software-yl6sia\webui-server.ps1', [ref]$tokens, [ref]$errors)
Write-Output "Errors: $($errors.Count)"
foreach ($e in $errors) {
    Write-Output "Error: $e"
}
