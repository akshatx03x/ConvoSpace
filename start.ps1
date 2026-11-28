# ConvoSpace AWS startup
$ErrorActionPreference = "Stop"

$Region = "ap-southeast-2"
$AccountId = "540659181267"
$Cluster = "Convospace"
$Service = "Convospace"
$ContainerName = "Main"
$RepoName = "docker-aws/server"
$EcrUri = "$AccountId.dkr.ecr.$Region.amazonaws.com/$RepoName"
$ProjectDir = "C:\Users\Akshat\Downloads\Projects\ConvoSpace"
$Domain = "convospace.thesavvy.co.in"
$DomainUrl = "https://$Domain"
$GoogleClientIdName = "VITE_GOOGLE_CLIENT_ID"

$VpcId = "vpc-0d7ed0a56f5530896"
$SubnetIds = @("subnet-094689e7202e3356a", "subnet-067b11500854d3bb7")
$AlbSecurityGroup = "sg-05bb04bb00483889e"
$TargetGroupArn = "arn:aws:elasticloadbalancing:ap-southeast-2:540659181267:targetgroup/Convospace-TG/90c605561c263219"
$CertificateArn = "arn:aws:acm:ap-southeast-2:540659181267:certificate/5e61f36e-6803-4be9-8b48-1febcc9d7cb2"

function Invoke-AwsText {
    param([Parameter(Mandatory=$true)][string[]]$AwsArgs)
    $result = & aws @AwsArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "AWS CLI failed: $($result -join "`n")"
    }
    return ($result -join "`n")
}
function Invoke-AwsJson {
    param([Parameter(Mandatory=$true)][string[]]$AwsArgs)
    $raw = Invoke-AwsText -AwsArgs $AwsArgs
    return ($raw | ConvertFrom-Json)
}
function Get-DotEnvValue {
    param([string]$Path, [string]$Name)
    $line = Get-Content -LiteralPath $Path | Where-Object { $_ -match "^\s*$([regex]::Escape($Name))\s*=" } | Select-Object -First 1
    if (-not $line) { throw "Missing $Name in $Path" }
    $value = ($line -replace "^\s*$([regex]::Escape($Name))\s*=", "").Trim()
    if (($value.StartsWith('"') -and $value.EndsWith('"')) -or ($value.StartsWith("'") -and $value.EndsWith("'"))) {
        $value = $value.Substring(1, $value.Length - 2)
    }
    if ([string]::IsNullOrWhiteSpace($value)) { throw "$Name is empty in $Path" }
    return $value
}
function Set-ContainerEnvValue {
    param($Container, [string]$Name, [string]$Value)
    $existing = @($Container.environment | Where-Object { $_.name -eq $Name })
    if ($existing.Count -gt 0) {
        foreach ($item in $existing) { $item.value = $Value }
    } else {
        $Container.environment = @($Container.environment) + @([pscustomobject]@{ name = $Name; value = $Value })
    }
}

try {
    Set-Location -LiteralPath $ProjectDir
    if (-not (Test-Path ".\Dockerfile")) { throw "Dockerfile not found in $ProjectDir" }
    if (-not (Test-Path ".\frontend\.env")) { throw "frontend\.env not found" }

    Write-Host "`n[1/8] Checking AWS identity..." -ForegroundColor Cyan
    $identity = Invoke-AwsJson @("sts","get-caller-identity","--output","json")
    if ($identity.Account -ne $AccountId) { throw "Wrong AWS account: $($identity.Account)" }
    Write-Host "AWS account verified: $($identity.Account)" -ForegroundColor Green

    $GoogleClientId = Get-DotEnvValue ".\frontend\.env" $GoogleClientIdName
    Write-Host "`n[2/8] Building Docker image for HTTPS domain..." -ForegroundColor Cyan
    & docker build --build-arg "VITE_API_BASE_URL=$DomainUrl" --build-arg "VITE_GOOGLE_CLIENT_ID=$GoogleClientId" -t "${EcrUri}:latest" .
    if ($LASTEXITCODE -ne 0) { throw "Docker build failed" }

    Write-Host "`n[3/8] Logging in to ECR and pushing image..." -ForegroundColor Cyan
    $password = & aws ecr get-login-password --region $Region
    if ($LASTEXITCODE -ne 0) { throw "Could not get ECR login password" }
    $password | & docker login --username AWS --password-stdin "$AccountId.dkr.ecr.$Region.amazonaws.com"
    if ($LASTEXITCODE -ne 0) { throw "Docker ECR login failed" }
    & docker push "${EcrUri}:latest"
    if ($LASTEXITCODE -ne 0) { throw "Docker push failed" }

    $digest = Invoke-AwsText @("ecr","describe-images","--repository-name",$RepoName,"--image-ids","imageTag=latest","--region",$Region,"--query","imageDetails[0].imageDigest","--output","text")
    $digest = $digest.Trim()
    if ($digest -notmatch "^sha256:[a-fA-F0-9]{64}$") { throw "Could not resolve pushed image digest" }
    $ImageUri = "${EcrUri}@${digest}"
    Write-Host "Pushed image digest: $digest" -ForegroundColor Green

    Write-Host "`n[4/8] Ensuring HTTPS ingress and creating/reusing ALB..." -ForegroundColor Cyan
    $sg = Invoke-AwsJson @("ec2","describe-security-groups","--group-ids",$AlbSecurityGroup,"--region",$Region,"--output","json")
    $has443 = $false
    foreach ($rule in $sg.SecurityGroups[0].IpPermissions) {
        if ($rule.IpProtocol -eq "tcp" -and $rule.FromPort -eq 443 -and $rule.ToPort -eq 443) {
            foreach ($range in $rule.IpRanges) { if ($range.CidrIp -eq "0.0.0.0/0") { $has443 = $true } }
        }
    }
    if (-not $has443) {
        & aws ec2 authorize-security-group-ingress --group-id $AlbSecurityGroup --protocol tcp --port 443 --cidr 0.0.0.0/0 --region $Region --no-cli-pager | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not add HTTPS ingress to ALB security group" }
    }

    $lbs = Invoke-AwsJson @("elbv2","describe-load-balancers","--region",$Region,"--query","LoadBalancers[?LoadBalancerName=='Convospace-ALB'] | [0]","--output","json")
    if ($null -ne $lbs) {
        $AlbArn = $lbs.LoadBalancerArn
        $AlbDns = $lbs.DNSName
    } else {
        $lb = Invoke-AwsJson @("elbv2","create-load-balancer","--name","Convospace-ALB","--type","application","--scheme","internet-facing","--ip-address-type","ipv4","--subnets",$SubnetIds[0],$SubnetIds[1],"--security-groups",$AlbSecurityGroup,"--region",$Region,"--output","json")
        $AlbArn = $lb.LoadBalancers[0].LoadBalancerArn
        $AlbDns = $lb.LoadBalancers[0].DNSName
        & aws elbv2 wait load-balancer-available --load-balancer-arns $AlbArn --region $Region
        if ($LASTEXITCODE -ne 0) { throw "ALB did not become available" }
    }

    $listeners = Invoke-AwsJson @("elbv2","describe-listeners","--load-balancer-arn",$AlbArn,"--region",$Region,"--output","json")
    $has80 = @($listeners.Listeners | Where-Object { $_.Port -eq 80 }).Count -gt 0
    $has443 = @($listeners.Listeners | Where-Object { $_.Port -eq 443 }).Count -gt 0

    if (-not $has80) {
        & aws elbv2 create-listener --load-balancer-arn $AlbArn --protocol HTTP --port 80 --default-actions "Type=redirect,RedirectConfig={Protocol=HTTPS,Port=443,StatusCode=HTTP_301}" --region $Region --no-cli-pager | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not create HTTP redirect listener" }
    }
    if (-not $has443) {
        & aws elbv2 create-listener --load-balancer-arn $AlbArn --protocol HTTPS --port 443 --certificates "CertificateArn=$CertificateArn" --default-actions "Type=forward,TargetGroupArn=$TargetGroupArn" --region $Region --no-cli-pager | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not create HTTPS listener" }
    }

    Write-Host "`n[5/8] Updating task definition with the new image..." -ForegroundColor Cyan
    $taskDef = Invoke-AwsJson @("ecs","describe-task-definition","--task-definition","Convospace:2","--region",$Region,"--query","taskDefinition","--output","json")
    $container = @($taskDef.containerDefinitions | Where-Object { $_.name -eq $ContainerName })[0]
    if (-not $container) { throw "Container '$ContainerName' not found in task definition" }

    $container.image = $ImageUri
    if (-not $container.environment) { $container | Add-Member -NotePropertyName environment -NotePropertyValue @() -Force }
    Set-ContainerEnvValue $container "FRONTEND_URL" $DomainUrl
    Set-ContainerEnvValue $container "GOOGLE_CLIENT_ID" $GoogleClientId

    foreach ($property in @("taskDefinitionArn","revision","status","requiresAttributes","compatibilities","registeredAt","registeredBy","deregisteredAt","deregistrationProtection")) {
        $taskDef.PSObject.Properties.Remove($property)
    }

    $tempJson = Join-Path $env:TEMP ("convospace-taskdef-" + [guid]::NewGuid().ToString("N") + ".json")
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tempJson, ($taskDef | ConvertTo-Json -Depth 100), $utf8NoBom)
    try {
        $registered = Invoke-AwsJson @("ecs","register-task-definition","--cli-input-json","file://$tempJson","--region",$Region,"--output","json")
    } finally {
        Remove-Item -LiteralPath $tempJson -Force -ErrorAction SilentlyContinue
    }
    $newTaskDefArn = $registered.taskDefinition.taskDefinitionArn
    Write-Host "Registered task definition: $newTaskDefArn" -ForegroundColor Green

    Write-Host "`n[6/8] Updating ECS service and starting one task..." -ForegroundColor Cyan
    & aws ecs update-service --cluster $Cluster --service $Service --task-definition $newTaskDefArn --desired-count 1 --force-new-deployment --region $Region --no-cli-pager | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "ECS service update failed" }

    Write-Host "`n[7/8] Waiting for ECS service to become stable..." -ForegroundColor Cyan
    & aws ecs wait services-stable --cluster $Cluster --services $Service --region $Region
    if ($LASTEXITCODE -ne 0) { throw "ECS service did not become stable. Check ECS service events and target health." }

    Write-Host "`n[8/8] Startup completed." -ForegroundColor Green
    Write-Host "ALB DNS: $AlbDns" -ForegroundColor Yellow
    Write-Host "GoDaddy CNAME: $Domain -> $AlbDns" -ForegroundColor Yellow
    Write-Host "After updating the CNAME, open: $DomainUrl"
    Write-Host "Note: DNS CNAME update is manual in GoDaddy in this version."
}
catch {
    Write-Host "`nSTART FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Resources already created are retained; inspect AWS state before retrying." -ForegroundColor Yellow
    exit 1
}
