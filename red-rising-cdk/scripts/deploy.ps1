<#
.SYNOPSIS
Deploys the production Obsidian stacks. The only thing it asks for is the
Google Client ID.

.DESCRIPTION
Synthesising without GOOGLE_CLIENT_ID leaves out Google sign-in, and deploying
that would remove it from the live user pool. This script asks for the ID,
checks it against the one the live app uses, and prepares each stack's changes
as a CloudFormation change set. It stops before applying anything that would
remove or replace a resource, other than the few kinds that are safe to.

  scripts/deploy.ps1              ask for the ID, check, deploy
  scripts/deploy.ps1 -CheckOnly   ask for the ID, check, change nothing
  scripts/deploy.ps1 -NewClientId accept an ID that differs from the live one
#>
param(
    [string]$GoogleClientId,
    [switch]$CheckOnly,
    [switch]$NewClientId
)

$ErrorActionPreference = "Stop"
$Region = "us-east-1"
$DataStack = "RedRisingCdkStack"
$ApiStack = "ObsidianApiStack"
$Cdk = "aws-cdk@2.1151.0"
$ChangeSet = "obsidian-deploy"
# Replacing one of these loses nothing: they hold no data and no identity. A
# budget is recreated with the same limit and alerts.
$SafeToReplace = @("AWS::ApiGateway::Deployment", "AWS::Lambda::Permission", "AWS::CDK::Metadata", "AWS::Budgets::Budget")

function Stop-Deploy([string]$Message) {
    Write-Host ""
    Write-Host "STOPPED: $Message" -ForegroundColor Red
    exit 1
}

# Runs the AWS CLI and returns its text, or $null when the call fails.
function Read-Aws {
    $ErrorActionPreference = "Continue"
    $text = & aws @args --region $Region 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($text -join "`n").Trim()
}

function Get-LiveClientId([string]$PoolId) {
    return Read-Aws cognito-idp describe-identity-provider --user-pool-id $PoolId --provider-name Google --query "IdentityProvider.ProviderDetails.client_id" --output text
}

function Remove-ChangeSet([string]$Stack) {
    $null = Read-Aws cloudformation delete-change-set --stack-name $Stack --change-set-name $ChangeSet
}

# Whether applying a change keeps the resource itself. CloudFormation answers
# "Conditional" when a resource points at another one that is also changing: it
# is recreated only if that other one is. So a conditional answer is followed
# to its causes, and passes when none of them is recreated.
function Test-Kept($Change, [hashtable]$ByName, [string[]]$Seen = @()) {
    if ($Change.Action -eq "Add") { return $true }
    if ($Change.Action -ne "Modify") { return $false }
    if ($Change.Replacement -eq "False") { return $true }
    if ($Change.Replacement -ne "Conditional") { return $false }
    if ($Seen -contains $Change.LogicalResourceId) { return $true }
    $risky = @($Change.Details | Where-Object { $_.Target.RequiresRecreation -ne "Never" })
    if ($risky.Count -eq 0) { return $false }
    foreach ($detail in $risky) {
        if ($detail.Evaluation -ne "Dynamic" -or -not $detail.CausingEntity) { return $false }
        $cause = $ByName[($detail.CausingEntity -split "\.")[0]]
        if (-not $cause) { return $false }
        if (-not (Test-Kept $cause $ByName ($Seen + $Change.LogicalResourceId))) { return $false }
    }
    return $true
}

# Prepares one stack's change set and checks it. Returns $true when there is something to apply.
function Test-Stack([string]$Stack) {
    Write-Host ""
    Write-Host "Preparing the changes to $Stack ..."
    Remove-ChangeSet $Stack
    $log = & npx.cmd --yes $Cdk deploy $Stack --app cdk.out --exclusively --method=prepare-change-set --change-set-name $ChangeSet --require-approval never 2>&1
    if ($LASTEXITCODE -ne 0) {
        $log | Select-Object -Last 25 | ForEach-Object { Write-Host $_ }
        Stop-Deploy "CDK could not prepare $Stack. Nothing was changed in it."
    }

    $json = Read-Aws cloudformation describe-change-set --stack-name $Stack --change-set-name $ChangeSet --output json
    if (-not $json) {
        if (($log -join "`n") -match "no changes") {
            Write-Host "  No changes."
            return $false
        }
        Stop-Deploy "The change set for $Stack could not be read. Nothing was changed in it."
    }
    $set = $json | ConvertFrom-Json
    if ($set.Status -ne "CREATE_COMPLETE") {
        Remove-ChangeSet $Stack
        if ($set.StatusReason -match "didn't contain changes|No updates") {
            Write-Host "  No changes."
            return $false
        }
        Stop-Deploy "The change set for $Stack is $($set.Status): $($set.StatusReason)"
    }

    $changes = @($set.Changes | ForEach-Object { $_.ResourceChange })
    $changes | Group-Object Action | ForEach-Object { Write-Host ("  {0}: {1}" -f $_.Name, $_.Count) }
    $byName = @{}
    foreach ($change in $changes) { $byName[$change.LogicalResourceId] = $change }
    $unsafe = @($changes | Where-Object {
        $SafeToReplace -notcontains $_.ResourceType -and -not (Test-Kept $_ $byName)
    })
    if ($unsafe.Count -gt 0) {
        $unsafe | ForEach-Object {
            Write-Host ("  {0} {1} {2} (replacement: {3})" -f $_.Action, $_.ResourceType, $_.LogicalResourceId, $_.Replacement) -ForegroundColor Yellow
        }
        Remove-ChangeSet $Stack
        Stop-Deploy "$Stack would remove or replace the resources above. Nothing was changed in it."
    }
    Write-Host "  Safe: nothing that holds data or sign-in is removed or replaced."
    return $true
}

function Invoke-Stack([string]$Stack) {
    Write-Host "Applying $Stack. This can take a few minutes ..."
    & aws cloudformation execute-change-set --stack-name $Stack --change-set-name $ChangeSet --region $Region
    if ($LASTEXITCODE -ne 0) { Stop-Deploy "CloudFormation would not start the update of $Stack." }
    & aws cloudformation wait stack-update-complete --stack-name $Stack --region $Region
    if ($LASTEXITCODE -ne 0) {
        Stop-Deploy "$Stack did not finish updating. Look at its events in the CloudFormation console; a failed update is rolled back by itself."
    }
    Write-Host "  $Stack is updated." -ForegroundColor Green
}

Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    foreach ($tool in "aws", "npx.cmd") {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Stop-Deploy "$tool is not installed." }
    }
    $python = ".venv\Scripts\python.exe"
    if (-not (Test-Path $python)) { Stop-Deploy "There is no .venv here. Create it and install requirements.txt first." }

    # The live user pool also proves these credentials are for the right account.
    $pool = Read-Aws cloudformation describe-stack-resources --stack-name $DataStack --query "StackResources[?ResourceType=='AWS::Cognito::UserPool'].PhysicalResourceId" --output text
    if (-not $pool) { Stop-Deploy "$DataStack was not found. Check that the AWS CLI is signed in to the right account." }
    $live = Get-LiveClientId $pool
    if (-not $live -and -not $NewClientId) { Stop-Deploy "The live Google sign-in could not be read, so the ID cannot be checked." }

    $asked = -not $GoogleClientId
    while ($true) {
        if ($asked) { $GoogleClientId = Read-Host "Google Client ID" }
        $GoogleClientId = "$GoogleClientId".Trim()
        if ($GoogleClientId -notmatch '^\d+-[a-z0-9]+\.apps\.googleusercontent\.com$') {
            $problem = "That is not a Google Client ID. It ends in .apps.googleusercontent.com."
        } elseif ($GoogleClientId -cne $live -and -not $NewClientId) {
            $problem = "That is not the Client ID the live app uses. To change it on purpose, run this with -NewClientId."
        } else { break }
        if (-not $asked) { Stop-Deploy $problem }
        Write-Host $problem -ForegroundColor Yellow
    }

    $env:GOOGLE_CLIENT_ID = $GoogleClientId
    $env:AWS_REGION = $Region
    $env:PATH = "$(Resolve-Path .venv\Scripts);$env:PATH"

    Write-Host "Building the templates ..."
    $log = & npx.cmd --yes $Cdk synth --quiet 2>&1
    if ($LASTEXITCODE -ne 0) {
        $log | Select-Object -Last 25 | ForEach-Object { Write-Host $_ }
        Stop-Deploy "The templates could not be built. Nothing was changed."
    }
    $template = Get-Content "cdk.out\$DataStack.template.json" -Raw
    if ($template -notmatch '"AWS::Cognito::UserPoolIdentityProvider"') {
        Stop-Deploy "The template has no Google sign-in. Nothing was changed."
    }

    if ($CheckOnly) {
        foreach ($stack in $DataStack, $ApiStack) {
            if (Test-Stack $stack) { Remove-ChangeSet $stack }
        }
        Write-Host ""
        Write-Host "Check passed. Nothing was changed." -ForegroundColor Green
        exit 0
    }

    # The API stack reads the data stack's outputs, so the data stack goes first.
    foreach ($stack in $DataStack, $ApiStack) {
        if (Test-Stack $stack) { Invoke-Stack $stack }
    }

    if ((Get-LiveClientId $pool) -cne $GoogleClientId) {
        Stop-Deploy "The stacks are updated, but Google sign-in is missing or has another Client ID. Check the user pool now."
    }
    Write-Host ""
    Write-Host "Done. Both stacks are up to date and Google sign-in is in place." -ForegroundColor Green
} finally {
    Pop-Location
}
