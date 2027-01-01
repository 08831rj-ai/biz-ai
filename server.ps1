Add-Type -AssemblyName System.Web

$groqApiKey = $env:GROQ_API_KEY
$chatModel = "openai/gpt-oss-120b"
$dataDir = Join-Path $PSScriptRoot "data"
$usersFile = Join-Path $PSScriptRoot "users.json"
$sessions = @{}
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null

function Get-Users {
    if (-not (Test-Path $usersFile)) { return @{} }
    $raw = Get-Content $usersFile -Raw | ConvertFrom-Json
    $map = @{}
    if ($raw) { foreach ($p in $raw.PSObject.Properties) { $map[$p.Name] = $p.Value } }
    return $map
}

function Save-Users($map) { (ConvertTo-Json -InputObject $map -Depth 4) | Set-Content $usersFile -Encoding UTF8 }

function Get-Hash($str) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("makelocal_salt_" + $str))
    return ([BitConverter]::ToString($bytes) -replace '-', '').ToLower()
}

function Get-CurrentUser($req) {
    $cookie = $req.Headers["Cookie"]
    if ($cookie -match 'sid=([a-f0-9]+)') {
        $sid = $Matches[1]
        if ($sessions.ContainsKey($sid)) { return $sessions[$sid] }
    }
    return $null
}

function Get-BestChunks($chunks, $question, $topN = 5) {
    if (-not $chunks -or $chunks.Count -eq 0) { return "" }
    $qWords = @($question.ToLower() -split '\W+' | Where-Object { $_.Length -gt 2 })
    $scored = foreach ($c in $chunks) {
        $cLower = $c.ToLower()
        $hits = 0
        foreach ($w in $qWords) { if ($cLower -match [regex]::Escape($w)) { $hits++ } }
        [PSCustomObject]@{ score = $hits; text = $c }
    }
    return ($scored | Sort-Object score -Descending | Select-Object -First $topN | ForEach-Object { $_.text }) -join "`n---`n"
}

function Split-Chunks($text, $size = 750, $overlap = 120) {
    $chunks = @()
    if (-not $text) { return $chunks }
    $start = 0
    while ($start -lt $text.Length) {
        $len = [Math]::Min($size, $text.Length - $start)
        $part = $text.Substring($start, $len).Trim()
        if ($part) { $chunks += $part }
        $start += ($size - $overlap)
    }
    return @($chunks)
}

function Send-Html($res, $html, $status = 200) {
    $res.StatusCode = $status
    $res.ContentType = "text/html; charset=utf-8"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($html)
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.Close()
}

function Send-Json($res, $obj, $status = 200) {
    $res.StatusCode = $status
    $res.ContentType = "application/json; charset=utf-8"
    $json = ConvertTo-Json -InputObject $obj -Depth 8 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.Close()
}

function Invoke-Groq($messages, $temp = 0.7, $useWebSearch = $false) {
    if (-not $groqApiKey) { return "Error: GROQ_API_KEY is missing in Render Environment Variables." }
    $url = "https://api.groq." + "com/openai/v1/chat/completions"
    $headers = @{ Authorization = "Bearer $($groqApiKey.Trim())" }
    $cleanMsgs = @()
    foreach ($m in $messages) {
        $cleanMsgs += @{ role = [string]$m.role; content = [string]$m.content }
    }
    $activeModel = if ($useWebSearch) { "groq/compound-mini" } else { $chatModel }
    $payload = @{
        model = $activeModel
        messages = $cleanMsgs
        temperature = $temp
    }
    $body = ConvertTo-Json -InputObject $payload -Depth 8 -Compress
    try {
        $res = Invoke-RestMethod -Uri $url -Method Post -Headers $headers -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType "application/json; charset=utf-8"
        return $res.choices[0].message.content
    } catch {
        $errDetail = $_.ErrorDetails.Message
        if (-not $errDetail) { $errDetail = $_.Exception.Message }
        return "AI Error: $errDetail"
    }
}

function Try-FastMath($question) {
    if ($question -notmatch '(\d+\s*[\+\-\*\/\%\^]\s*\d+|calculate|percent|%|tax|discount|total|sum|multiply|divide|add|subtract|average|how much is|what is \d)') {
        return $null
    }
    if ($question -match '(fraction|simplify|derive|prove|integral|derivative|solve for|equation|source|cite|proof|explain)') {
        return $null
    }
    $t0 = [System.Diagnostics.Stopwatch]::StartNew()
    $sys = "Convert the math question into a pure arithmetic expression using ONLY numbers, decimals, and + - * / ( ). Convert percentages like 18.5% to 0.185. If it is NOT a simple arithmetic calculation, reply ONLY with: NOT_MATH"
    try {
        $formula = (Invoke-Groq @(@{ role = "system"; content = $sys }, @{ role = "user"; content = $question }) 0.0).Trim()
        if ($formula -eq "NOT_MATH" -or $formula -notmatch '^[\d\s\+\-\*\/\(\)\.]+$') { return $null }
        $exact = [Data.DataTable]::new().Compute($formula, $null)
        $t0.Stop()
        $sec = [Math]::Round($t0.Elapsed.TotalSeconds, 3)
        return "**Answer:** $exact`n`nSolved in ${sec}s"
    } catch {
        return $null
    }
}

function Call-AiChat($messages, $allowSearch = $true) {
    $t0 = [System.Diagnostics.Stopwatch]::StartNew()
    $lastUser = ($messages | Where-Object { $_.role -eq "user" } | Select-Object -Last 1).content
    $wantsSources = $false
    if ($lastUser) {
        if ($allowSearch -and $lastUser -match '(source|sources|citation|citations|cite|link|links|reference|references|proof|where did you get|verify|latest|news|today|2026|2027)') {
            $wantsSources = $true
        } else {
            $mathReply = Try-FastMath $lastUser
            if ($mathReply) { return $mathReply }
        }
    }
    $replyText = Invoke-Groq $messages 0.7 $wantsSources
    $t0.Stop()
    $sec = [Math]::Round($t0.Elapsed.TotalSeconds, 2)
    return "$replyText`n`n*Answered in ${sec}s*"
}

function Save-BusinessData($slug, $owner, $name, $rawInfo, $employees, $shareStaffWithAi, $summary = "", $ownerStory = "") {
    $empList = @($employees | Where-Object { $null -ne $_ })
    $empText = ""
    if ($shareStaffWithAi -and $empList.Count -gt 0) {
        $lines = foreach ($e in $empList) {
            $sched = if ($e.schedule) { " | Schedule: $($e.schedule)" } else { "" }
            "- $($e.name) ($($e.role))$sched"
        }
        $empText = "`n`nDoctors, Specialists & Team Directory:`n" + ($lines -join "`n")
    }
    $storyBlock = if ($ownerStory) { "`n`nAbout the Owner & Mission:`n$ownerStory" } else { "" }
    $sumBlock = if ($summary) { "`n`nClinic/Company Overview:`n$summary" } else { "" }
    $combined = ($sumBlock + $storyBlock + "`n`n" + $rawInfo + $empText).Trim()
    $chunks = Split-Chunks $combined
    $record = [ordered]@{
        owner = $owner
        name = $name
        summary = $summary
        ownerStory = $ownerStory
        rawInfo = $rawInfo
        employees = $empList
        shareStaffWithAi = [bool]$shareStaffWithAi
        chunks = @($chunks)
    }
    (ConvertTo-Json -InputObject $record -Depth 6) | Set-Content (Join-Path $dataDir "$slug.json") -Encoding UTF8
}

$port = if ($env:PORT) { $env:PORT } else { "8080" }
$prefix = "http://+:$port/"
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)
$listener.Start()

Write-Host "Server running on port $port" -ForegroundColor Green

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $res = $ctx.Response
        $path = $req.Url.AbsolutePath

        if ($req.HttpMethod -eq "GET" -and ($path -eq "/" -or $path -eq "/owner")) {
            Send-Html $res (Get-Content (Join-Path $PSScriptRoot "index.html") -Raw -Encoding UTF8)
        }
        elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/auth/signup") {
            $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
            $payload = $reader.ReadToEnd() | ConvertFrom-Json
            $u = ($payload.username.ToLower() -replace '[^a-z0-9_]', '')
            if ($u.Length -lt 2) { Send-Json $res @{ error = "Username must be at least 2 letters/numbers." } 400; continue }
            $users = Get-Users
            if ($users.ContainsKey($u)) { Send-Json $res @{ error = "That username is already taken." } 400; continue }
            $users[$u] = Get-Hash $payload.password
            Save-Users $users
            $sid = Get-Hash ($u + (Get-Random) + [DateTime]::UtcNow.Ticks)
            $sessions[$sid] = $u
            $res.AddHeader("Set-Cookie", "sid=$sid; Path=/; HttpOnly")
            Send-Json $res @{ username = $u }
        }
        elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/auth/login") {
            $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
            $payload = $reader.ReadToEnd() | ConvertFrom-Json
            $u = ($payload.username.ToLower() -replace '[^a-z0-9_]', '')
            $users = Get-Users
            if (-not $users.ContainsKey($u) -or $users[$u] -ne (Get-Hash $payload.password)) {
                Send-Json $res @{ error = "Invalid username or password." } 401; continue
            }
            $sid = Get-Hash ($u + (Get-Random) + [DateTime]::UtcNow.Ticks)
            $sessions[$sid] = $u
            $res.AddHeader("Set-Cookie", "sid=$sid; Path=/; HttpOnly")
            Send-Json $res @{ username = $u }
        }
        elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/auth/logout") {
            $cookie = $req.Headers["Cookie"]
            if ($cookie -match 'sid=([a-f0-9]+)') { $sessions.Remove($Matches[1]) }
            $res.AddHeader("Set-Cookie", "sid=; Path=/; Max-Age=0")
            Send-Json $res @{ ok = $true }
        }
        elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/auth/me") {
            $user = Get-CurrentUser $req
            if (-not $user) { Send-Json $res @{ error = "Not signed in" } 401; continue }
            Send-Json $res @{ username = $user }
        }
        elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/businesses") {
            $user = Get-CurrentUser $req
            if (-not $user) { Send-Json $res @{ error = "Unauthorized" } 401; continue }
            $items = @(Get-ChildItem $dataDir -Filter "*.json" | ForEach-Object {
                $b = Get-Content $_.FullName -Raw | ConvertFrom-Json
                if ($b.owner -eq $user) { [ordered]@{ slug = $_.BaseName; name = $b.name } }
            })
            Send-Json $res $items
        }
        elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/manage/new") {
            $user = Get-CurrentUser $req
            if (-not $user) { Send-Json $res @{ error = "Unauthorized" } 401; continue }
            $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
            $payload = $reader.ReadToEnd() | ConvertFrom-Json
            $slug = ($payload.name.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
            if (-not $slug) { $slug = "company-$(Get-Random)" }
            if (Test-Path (Join-Path $dataDir "$slug.json")) { $slug = "$slug-$user" }
            Save-BusinessData $slug $user $payload.name "" @() $true "" ""
            Send-Json $res @{ slug = $slug }
        }
        elseif ($path -match '^/api/manage/([a-z0-9-]+)$') {
            $user = Get-CurrentUser $req
            if (-not $user) { Send-Json $res @{ error = "Unauthorized" } 401; continue }
            $slug = $Matches[1]
            $file = Join-Path $dataDir "$slug.json"
            if (-not (Test-Path $file)) { Send-Json $res @{ error = "Not found" } 404; continue }
            $b = Get-Content $file -Raw | ConvertFrom-Json
            if ($b.owner -ne $user) { Send-Json $res @{ error = "Forbidden" } 403; continue }

            if ($req.HttpMethod -eq "GET") {
                $raw = if ($null -ne $b.rawInfo) { $b.rawInfo } else { ($b.chunks -join "`n") }
                $emps = if ($null -ne $b.employees) { @($b.employees) } else { @() }
                $share = if ($null -ne $b.shareStaffWithAi) { [bool]$b.shareStaffWithAi } else { $true }
                Send-Json $res @{ slug = $slug; name = $b.name; summary = ($b.summary + ""); ownerStory = ($b.ownerStory + ""); rawInfo = $raw; employees = $emps; shareStaffWithAi = $share }
            }
            elseif ($req.HttpMethod -eq "POST") {
                $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
                $payload = $reader.ReadToEnd() | ConvertFrom-Json
                $rawSlug = if ($payload.customSlug) { $payload.customSlug } else { $payload.name }
                $newSlug = ($rawSlug.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
                if (-not $newSlug) { $newSlug = $slug }
                if ($newSlug -ne $slug) {
                    $target = Join-Path $dataDir "$newSlug.json"
                    if (Test-Path $target) { $newSlug = "$newSlug-$user" }
                    Remove-Item $file -Force
                }
                Save-BusinessData $newSlug $user $payload.name $payload.rawInfo $payload.employees $payload.shareStaffWithAi ($payload.summary + "") ($payload.ownerStory + "")
                Send-Json $res @{ ok = $true; slug = $newSlug }
            }
            elseif ($req.HttpMethod -eq "DELETE") {
                Remove-Item $file -Force
                Send-Json $res @{ ok = $true }
            }
        }
        elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/studio") {
            $user = Get-CurrentUser $req
            if (-not $user) { Send-Json $res @{ error = "Unauthorized" } 401; continue }
            $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
            $payload = $reader.ReadToEnd() | ConvertFrom-Json
            $msgs = @()
            if ($payload.mode -eq "build") {
                $sys = "You are an interactive Business AI Builder assistant. Interview the business owner to collect: 1) Business name, 2) Who founded it and what drives them, 3) Doctors/specialists/team members, 4) Services, pricing, hours, location, and policies. Ask 1 or 2 short, friendly follow-up questions at a time with clean blank lines between paragraphs. Once you have the business name AND enough details to answer customer questions (or the user says they are done), write a friendly confirmation message and put this exact block at the VERY END:`n<BUILD_JSON>`n{`"name`": `"Exact Business Name`", `"summary`": `"2-3 sentence welcoming overview of the business`", `"ownerStory`": `"Paragraph about the founder/owner and what drives them`", `"info`": `"Complete clean summary of all hours, services, prices, doctors/staff, contact info, and policies`"}`n</BUILD_JSON>"
                $msgs += @{ role = "system"; content = $sys }
            } else {
                $sys = @"
You are a helpful, clear AI assistant. Follow these formatting rules strictly so your responses look clean and easy to read:
1. Start with a bold, direct **Final Answer:** at the very top, followed by a blank line.
2. Always leave a blank line between paragraphs, headings, and numbered steps so the text has breathing room and never looks cramped.
3. For ALL fractions, write them as real stacked LaTeX fractions using $\frac{numerator}{denominator}$ (for example, write $\frac{2}{3}$ or $\frac{4R}{3}$—NEVER write slash fractions like 2/3). Wrap inline math in single dollar signs $...$ and centered equations in double dollar signs $$...$$.
4. Keep explanations simple, clear, and step-by-step.
5. Whenever the user asks for sources, citations, links, or proof, include a **Sources** section at the bottom with clickable Markdown links like [Source Name](https://example.com).
"@
                $msgs += @{ role = "system"; content = $sys }
            }
            foreach ($m in $payload.messages) { $msgs += @{ role = $m.role; content = $m.content } }

            $allowSearch = ($payload.mode -ne "build")
            $reply = Call-AiChat $msgs $allowSearch
            $slug = $null; $bizName = $null
            if ($reply -match '(?s)<BUILD_JSON>\s*(\{.*?\})\s*</BUILD_JSON>') {
                try {
                    $built = $Matches[1] | ConvertFrom-Json
                    $bizName = $built.name
                    $slug = ($bizName.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
                    $existingFile = Join-Path $dataDir "$slug.json"
                    if (Test-Path $existingFile) {
                        $ex = Get-Content $existingFile -Raw | ConvertFrom-Json
                        if ($ex.owner -ne $user) { $slug = "$slug-$user" }
                    }
                    Save-BusinessData $slug $user $bizName $built.info @() $true ($built.summary + "") ($built.ownerStory + "")
                    $reply = ($reply -replace '(?s)<BUILD_JSON>.*?</BUILD_JSON>', '').Trim()
                } catch {}
            }
            Send-Json $res @{ answer = $reply; slug = $slug; bizName = $bizName }
        }
        elseif ($req.HttpMethod -eq "GET" -and $path -match '^/b/([a-z0-9-]+)$') {
            $slug = $Matches[1]
            $file = Join-Path $dataDir "$slug.json"
            if (-not (Test-Path $file)) { Send-Html $res "<h3>Business not found.</h3>" 404; continue }
            $biz = Get-Content $file -Raw | ConvertFrom-Json
            $bNameEsc = [System.Web.HttpUtility]::HtmlEncode($biz.name)
            $sumText = if ($biz.summary) { $biz.summary } elseif ($biz.rawInfo) { $biz.rawInfo.Substring(0, [Math]::Min(260, $biz.rawInfo.Length)) } else { "Welcome! Explore our clinic details below or chat with our AI assistant for detailed answers." }
            $sumEsc = [System.Web.HttpUtility]::HtmlEncode($sumText)
            $storyEsc = [System.Web.HttpUtility]::HtmlEncode(($biz.ownerStory + ""))

            $docsHtml = ""
            if ($biz.employees -and $biz.employees.Count -gt 0) {
                $cards = foreach ($e in $biz.employees) {
                    $en = [System.Web.HttpUtility]::HtmlEncode($e.name)
                    $er = [System.Web.HttpUtility]::HtmlEncode(($e.role + ""))
                    $es = [System.Web.HttpUtility]::HtmlEncode(($e.schedule + ""))
                    "<div class='doc-card'><b>$en</b><span class='role'>$er</span><span class='sched'>$es</span></div>"
                }
                $docsHtml = $cards -join ""
            }

            $html = (Get-Content (Join-Path $PSScriptRoot "client.html") -Raw -Encoding UTF8) `
                -replace '\{\{BIZ_NAME\}\}', $bNameEsc `
                -replace '\{\{BIZ_SLUG\}\}', $slug `
                -replace '\{\{BIZ_SUMMARY\}\}', $sumEsc `
                -replace '\{\{OWNER_STORY\}\}', $storyEsc `
                -replace '\{\{DOCTORS_HTML\}\}', $docsHtml
            Send-Html $res $html
        }
        elseif ($req.HttpMethod -eq "POST" -and $path -match '^/api/chat/([a-z0-9-]+)$') {
            $slug = $Matches[1]
            $file = Join-Path $dataDir "$slug.json"
            if (-not (Test-Path $file)) { Send-Json $res @{ answer = "Business not found." } 404; continue }
            $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
            $payload = $reader.ReadToEnd() | ConvertFrom-Json
            $biz = Get-Content $file -Raw | ConvertFrom-Json
            $context = Get-BestChunks $biz.chunks $payload.question

            $sys = @"
You are a warm, knowledgeable patient and client concierge for $($biz.name).
Write thorough, clear, well-spaced paragraph-long answers (2 to 4 full sentences per paragraph, with a blank line between paragraphs) so the client feels genuinely helped and informed.
Use ONLY the business, owner, doctor, and policy information provided below. Never invent prices, hours, credentials, or policies.
If a specific detail is not in the information below, politely explain what you do know from the clinic's info and invite them to contact $($biz.name) directly for that specific detail.
If you write any fractions, format them as real stacked LaTeX fractions using $\frac{numerator}{denominator}$ (never write 2/3).

Business & Team Information:
$context
"@
            $msgs = @(@{ role = "system"; content = $sys })
            if ($payload.history) {
                $recent = $payload.history | Select-Object -Last 6
                foreach ($m in $recent) { $msgs += @{ role = $m.role; content = $m.content } }
            } else {
                $msgs += @{ role = "user"; content = $payload.question }
            }
            $reply = Call-AiChat $msgs $false
            Send-Json $res @{ answer = $reply }
        }
        else {
            Send-Html $res "Not found. Go to <a href='/'>Home</a>" 404
        }
    }
} finally {
    if ($listener.IsListening) { $listener.Stop() }
}
