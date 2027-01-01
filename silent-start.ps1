Set-Location "$HOME\Desktop\biz-ai"
Start-Process "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -Command Set-Location '$HOME\Desktop\biz-ai'; .\server.ps1" -WindowStyle Hidden
Start-Sleep -Seconds 2
$log = "$HOME\Desktop\AI-Link.txt"
Remove-Item $log -Force -ErrorAction SilentlyContinue
Start-Process "C:\Program Files (x86)\cloudflared\cloudflared.exe" -ArgumentList "tunnel --url http://localhost:8080 --logfile "$log"" -WindowStyle Hidden
