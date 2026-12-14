#requires -Version 5.1
<#
 AI chat, SSE streaming and the vision rename pass, against a mock OpenAI-compatible provider on loopback
 (Tests\MockProvider.ps1). The mock stands in for Fairlead's chat address. The identity check is stubbed the
 same way Tests\FairleadConnection.ps1 stubs it, so no real Fairlead, credential or token file is used.
 The responses in Tests\Fixtures are hand-written in the OpenAI wire format; none was recorded from a live model.
 Run: powershell.exe -NoProfile -File .\Tests\AiMock.ps1
#>
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'MockProvider.ps1')
. (Join-Path $root 'Private\BowerbirdLlm.ps1')
. (Join-Path $root 'Private\BowerbirdStreaming.ps1')
. (Join-Path $root 'Private\BowerbirdPass2.ps1')
$fixtures=Join-Path $PSScriptRoot 'Fixtures'
function Fixture([string]$Name){return [IO.File]::ReadAllText((Join-Path $fixtures $Name))}
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw ('ASSERT FAILED: '+$Message)}}
$script:passed=0
function Pass([string]$Message){$script:passed++;Write-Host ('PASS: '+$Message) -ForegroundColor Green}
function Read-Sse($Stream){
 # The events the browser would see: event name and parsed JSON data, in order.
 $text=[Text.Encoding]::UTF8.GetString($Stream.ToArray());$events=@()
 foreach($block in ($text -split "\n\n")){
  if($block -match '(?s)^event: (?<e>\w+)\ndata: (?<d>.+)$'){$events+=,@{event=$Matches['e'];data=($Matches['d']|ConvertFrom-Json)}}
 }
 return ,$events
}
function Invoke-Stream($Mock){
 $response=[pscustomobject]@{OutputStream=(New-Object IO.MemoryStream)}
 Invoke-BowerbirdStreamingChat -Response $response -Messages @(@{role='user';content='tidy my screenshots'}) -TimeoutSeconds 20
 return ,(Read-Sse $response.OutputStream)
}
$envNames=@('BOWERBIRD_FAIRLEAD_URL','BOWERBIRD_FAIRLEAD_MODEL','BOWERBIRD_FAIRLEAD_PRIVACY')
$savedEnv=@{};foreach($n in $envNames){$savedEnv[$n]=[Environment]::GetEnvironmentVariable($n);[Environment]::SetEnvironmentVariable($n,$null)}
$saved=@{
 Reader=$script:BowerbirdCredentialReader
 TokenReader=$script:BowerbirdLocalTokenReader
 Prepare=$script:BowerbirdFairleadPrepare
}
# The mock reads the request body as soon as the headers arrive. Do not wait for 100-continue.
try{[Net.ServicePointManager]::Expect100Continue=$false}catch{}
$work=Join-Path ([IO.Path]::GetTempPath()) ('BowerbirdAiMock_'+[guid]::NewGuid().ToString('N'))
$mock=$null
try{
 New-Item -ItemType Directory -Path $work -Force|Out-Null
 $mock=Start-MockProvider
 $env:BOWERBIRD_FAIRLEAD_URL=$mock.Url
 $env:BOWERBIRD_FAIRLEAD_MODEL='fixture-model'
 # Accept the mock as Fairlead. The key comes from the stub, never from Credential Manager or the token file.
 $script:BowerbirdFairleadPrepare={param($Config) Assert-BowerbirdLlmUrl -Config $Config}
 $script:BowerbirdCredentialReader={param([string]$Target) return "  Bearer test-token-123 `r`n"}
 $script:BowerbirdLocalTokenReader={param([string]$Path) return $null}

 # --- Chat ---
 Push-MockResponse $mock -Body (Fixture 'chat-completion.json')
 $reply=Invoke-BowerbirdChat -Messages @(@{role='system';content='You help.'},@{role='user';content='how do I sort invoices?'}) -MaxTokens 300
 Assert ($reply.Text -eq 'Group the invoices by year, then by vendor.') 'Chat returns the assistant text'
 Assert ($reply.Model -eq 'fixture-model') 'Chat reports the Fairlead route name'
 $request=$mock.State.Requests[$mock.State.Requests.Count-1]
 $sent=$request.Body|ConvertFrom-Json
 Assert ($request.Method -eq 'POST' -and $request.Path -eq '/v1/chat/completions') 'Chat POSTs to the configured path'
 Assert ($sent.model -eq 'fixture-model' -and $sent.max_tokens -eq 300 -and $sent.stream -eq $false -and @($sent.messages).Count -eq 2) 'Chat payload: model, max_tokens, stream=false, messages'
 Assert ($request.Headers['authorization'] -ceq 'Bearer test-token-123') 'The Fairlead key is sanitized and sent once as Bearer'
 Assert ($request.Headers['x-fairlead-label'] -ceq 'Bowerbird' -and $request.Headers['x-fairlead-privacy'] -ceq 'local') 'Chat names Bowerbird and keeps privacy local'
 $script:BowerbirdCredentialReader={param([string]$Target) return $null}
 $before=$mock.State.Requests.Count
 $failed=$false;$message='';try{$null=Invoke-BowerbirdChat -Messages @(@{role='user';content='x'})}catch{$failed=$true;$message=$_.Exception.Message}
 Assert ($failed -and $message -eq 'Open Fairlead and install a key for Bowerbird.' -and $mock.State.Requests.Count -eq $before) 'No key fails the call and nothing is sent'
 $script:BowerbirdCredentialReader={param([string]$Target) return 'test-token-123'}
 Push-MockResponse $mock -Status 500 -Body 'upstream failure'
 $failed=$false;try{$null=Invoke-BowerbirdChat -Messages @(@{role='user';content='x'})}catch{$failed=$true}
 Assert $failed 'A provider error fails the chat call'
 Pass 'AI chat against the mock provider (payload, Fairlead key, errors)'

 # --- Streaming ---
 Push-MockResponse $mock -ContentType 'text/event-stream' -Body (Fixture 'chat-stream.sse')
 $events=Invoke-Stream $mock
 $names=@($events|ForEach-Object {$_.event})
 Assert ($names[0] -eq 'start' -and $names[-1] -eq 'done') ('Stream starts and ends: '+($names -join ','))
 $deltas=@($events|Where-Object {$_.event -eq 'delta'}|ForEach-Object {$_.data.text})
 Assert (($deltas -join '') -eq 'Move the screenshots into one folder.' -and $deltas.Count -eq 3) ('Deltas arrive in order, empty and malformed chunks skipped: '+($deltas -join '|'))
 Assert ($events[-1].data.characters -eq 'Move the screenshots into one folder.'.Length -and $events[0].data.model -eq 'fixture-model') 'done reports the character count; start reports the model'
 $sent=$mock.State.Requests[$mock.State.Requests.Count-1].Body|ConvertFrom-Json
 Assert ($sent.stream -eq $true -and $mock.State.Requests[$mock.State.Requests.Count-1].Headers['accept'] -match 'text/event-stream') 'Streaming request asks for stream=true and SSE'
 Push-MockResponse $mock -Body (Fixture 'chat-completion.json')
 $events=Invoke-Stream $mock
 $deltas=@($events|Where-Object {$_.event -eq 'delta'}|ForEach-Object {$_.data.text})
 Assert ($deltas.Count -eq 1 -and $deltas[0] -eq 'Group the invoices by year, then by vendor.' -and $events[-1].event -eq 'done') 'A provider that declines streaming still delivers its JSON reply'
 Push-MockResponse $mock -Status 503 -Body 'busy'
 $events=Invoke-Stream $mock
 Assert ($events[-1].event -eq 'failure' -and $events[-1].data.error) 'A provider error ends the stream with a failure event'
 Pass 'SSE streaming: ordered deltas, JSON fallback, failure event'

 # --- Vision rename pass (second pass) ---
 $png=Join-Path $work 'Screenshot 2026-10-30 101500.png'
 [IO.File]::WriteAllBytes($png,[Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='))
 $file=Get-Item -LiteralPath $png
 $pass1=[pscustomobject]@{Metadata=$null;Confidence=0.4;SuggestedName='2026-10-30_screenshot.png';Reasoning='filename pattern';DatePart='2026-10-30'}
 Push-MockResponse $mock -Body (Fixture 'vision-reply.json')
 $result=Invoke-BowerbirdPass2 -File $file -Pass1Result $pass1
 Assert ($result.Source -eq 'vision' -and $result.SuggestedName -ceq '2026-10-30_powershell-access-denied-error.png' -and $result.Confidence -gt 0.8) ('Vision reply becomes a dated slug name: '+$result.SuggestedName)
 $sent=$mock.State.Requests[$mock.State.Requests.Count-1].Body|ConvertFrom-Json
 $parts=@($sent.messages[1].content)
 Assert ($parts[0].type -eq 'text' -and $parts[1].type -eq 'image_url' -and $parts[1].image_url.url -match '^data:image/png;base64,iVBOR') 'The image goes as a data URL in an OpenAI image_url part'
 Push-MockResponse $mock -Body (Fixture 'vision-reply-fenced.json')
 $result=Invoke-BowerbirdPass2 -File $file -Pass1Result $pass1
 Assert ($result.SuggestedName -ceq '2026-10-30_outlook-inbox-triage.png') 'JSON inside a fenced or chatty reply is still found'
 Push-MockResponse $mock -Body (Fixture 'vision-reply-unsafe.json')
 $result=Invoke-BowerbirdPass2 -File $file -Pass1Result $pass1
 Assert ($result.SuggestedName -cmatch '^[0-9a-z_.-]+\.png$' -and $result.SuggestedName -notmatch '\.\.|[\\/:*?]') ('A hostile slug cannot reach the file name: '+$result.SuggestedName)
 Push-MockResponse $mock -Body '{"choices":[{"message":{"content":"I cannot describe this image."}}]}'
 $result=Invoke-BowerbirdPass2 -File $file -Pass1Result $pass1
 Assert ($result.Source -eq 'pass1-fallback' -and $result.SuggestedName -eq $pass1.SuggestedName) 'An unusable reply keeps the first-pass name'
 Push-MockResponse $mock -Status 500 -Body 'down'
 $result=Invoke-BowerbirdPass2 -File $file -Pass1Result $pass1 -WarningAction SilentlyContinue
 Assert ($result.Source -eq 'pass1-fallback' -and $result.Reasoning -match 'vision error') 'A provider error falls back to the first pass'
 Assert ((ConvertTo-BowerbirdSlug 'Hello, World! Extra words go on and on forever') -ceq 'hello-world-extra-words-go-on') 'Slugs are kebab-case, six words at most'
 Assert ($null -eq (ConvertTo-BowerbirdSlug '..\\**')) 'A slug with nothing safe in it is empty'
 Pass 'Vision rename pass: mock reply, image part, fenced JSON, hostile slug, fallbacks'
 Write-Host ("PASS: Bowerbird AI mock tests ($script:passed groups)") -ForegroundColor Green
}catch{
 Write-Host ('FAIL: '+$_.Exception.Message) -ForegroundColor Red
 exit 1
}finally{
 Stop-MockProvider $mock
 $script:BowerbirdCredentialReader=$saved.Reader
 $script:BowerbirdLocalTokenReader=$saved.TokenReader
 $script:BowerbirdFairleadPrepare=$saved.Prepare
 foreach($n in $envNames){[Environment]::SetEnvironmentVariable($n,$savedEnv[$n])}
 Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
