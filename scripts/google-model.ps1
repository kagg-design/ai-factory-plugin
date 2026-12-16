#requires -Version 7.6
Set-StrictMode -Version 2.0

function Get-FactoryGoogleSettings {
    param($Config, [string]$Model)

    Assert-FactoryProviderAllowed $Config 'google' 'Vertex AI'
    $cloud = Get-FactoryNestedValue $Config 'googleCloud'
    $projectId = [string](Get-FactoryNestedValue $cloud 'projectId')
    $location = [string](Get-FactoryNestedValue $cloud 'location' 'global')
    $authMode = [string](Get-FactoryNestedValue $cloud 'authMode' 'gcloud-cli')
    if (-not $location) { $location = 'global' }
    if ($projectId -cnotmatch '^(?:[a-z][a-z0-9-]{4,28}[a-z0-9]|[0-9]{6,20})$') {
        throw 'Set googleCloud.projectId to the Google Cloud project ID or number in factory config.'
    }
    if ($location -cnotmatch '^[a-z][a-z0-9-]{1,39}$') { throw 'Set googleCloud.location to a valid Google Cloud location.' }
    if ($authMode -cnotin @('adc', 'gcloud-cli')) { throw 'Set googleCloud.authMode to adc or gcloud-cli.' }
    if ($Model -cnotmatch '^gemini-[a-z0-9][a-z0-9.-]{0,80}$') { throw 'Set the selected Google role model to a Gemini model ID.' }
    $apiHost = if ($location -eq 'global') { 'aiplatform.googleapis.com' } else { "$location-aiplatform.googleapis.com" }
    return [pscustomobject]@{
        projectId = $projectId
        model = $Model
        authMode = $authMode
        uri = "https://$apiHost/v1/projects/$projectId/locations/$location/publishers/google/models/${Model}:generateContent"
    }
}

function Get-FactoryGoogleAccessToken {
    param([ValidateSet('adc', 'gcloud-cli')][string]$AuthMode = 'gcloud-cli')

    $command = Get-Command gcloud -ErrorAction SilentlyContinue
    if ($null -eq $command) { throw 'Install the Google Cloud CLI for the Factory identity.' }
    $arguments = if ($AuthMode -eq 'gcloud-cli') {
        @('auth', 'print-access-token', '--quiet')
    } else {
        @('auth', 'application-default', 'print-access-token', '--quiet')
    }
    if ($command.CommandType -eq 'ExternalScript') {
        $result = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments (@(
            '-NoProfile', '-File', [string]$command.Source
        ) + $arguments) -TimeoutSeconds 30 -KillProcessTreeOnTimeout
    } else {
        $result = Invoke-FactoryNativeProcess -Command ([string]$command.Source) -Arguments $arguments -TimeoutSeconds 30 -KillProcessTreeOnTimeout
    }
    $token = ([string]$result.stdout).Trim()
    if ([int]$result.exitCode -ne 0 -or $token -notmatch '^[A-Za-z0-9._~+/-]+=*$') {
        if ($AuthMode -eq 'gcloud-cli' -and [string]$result.stderr -match 'reauthentication failed|reauth related error') {
            throw 'Google Cloud CLI requires reauthentication. Run gcloud auth login for the selected account.'
        }
        throw "Google Cloud authentication ($AuthMode) did not return an access token. Check the Google Cloud credentials available to Factory."
    }
    return $token
}

function Invoke-FactoryGoogleModel {
    param($Settings, [object[]]$Contents, [string]$Instruction, [object[]]$Tools = @(),
        [switch]$JsonResponse, [System.Collections.IDictionary]$ResponseSchema)

    $body = [ordered]@{
        systemInstruction = @{ parts = @(@{ text = $Instruction }) }
        contents = @($Contents)
    }
    if ($Tools.Count) { $body.tools = @(@{ functionDeclarations = $Tools }) }
    if ($JsonResponse) { $body.generationConfig = @{ responseMimeType = 'application/json' } }
    if ($null -ne $ResponseSchema) {
        if (-not $JsonResponse -or $Tools.Count) { throw 'Expected a JSON response without function declarations.' }
        $body.generationConfig.responseSchema = $ResponseSchema
    }
    $token = Get-FactoryGoogleAccessToken -AuthMode $Settings.authMode
    try {
        $response = Invoke-RestMethod -Uri $Settings.uri -Method Post -Headers @{
            Authorization = "Bearer $token"
            'X-Goog-User-Project' = $Settings.projectId
        } -ContentType 'application/json; charset=utf-8' -Body ($body | ConvertTo-Json -Depth 100 -Compress) -TimeoutSec 120
    } catch {
        # The HTTP error body can echo request data; leave it out of terminal and scheduler logs.
        $httpResponse = Get-FactoryNestedValue $_.Exception 'Response'
        if ($null -ne $httpResponse) { throw "Google Cloud inference failed with HTTP $([int]$httpResponse.StatusCode)." }
        throw 'Google Cloud inference transport failed. Check connectivity and retry.'
    }
    $candidates = @(Get-FactoryNestedValue $response 'candidates' @())
    $candidate = if ($candidates.Count) { $candidates[0] } else { $null }
    $content = Get-FactoryNestedValue $candidate 'content'
    $finish = [string](Get-FactoryNestedValue $candidate 'finishReason')
    if ($finish -ne 'STOP' -or -not @(Get-FactoryNestedValue $content 'parts' @()).Count) {
        if ($finish -notmatch '^[A-Z_]{1,40}$') { $finish = 'NO_COMPLETE_RESPONSE' }
        throw "Google Cloud returned no complete response ($finish)."
    }
    return $content
}

function Get-FactoryGoogleText {
    param($Content)
    return (@(Get-FactoryNestedValue $Content 'parts' @()) | ForEach-Object {
        if (-not [bool](Get-FactoryNestedValue $_ 'thought' $false)) { [string](Get-FactoryNestedValue $_ 'text') }
    }) -join ''
}
