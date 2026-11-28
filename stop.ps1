# ConvoSpace AWS shutdown
$ErrorActionPreference = "Stop"

$Region = "ap-southeast-2"
$Cluster = "Convospace"
$Service = "Convospace"
$AlbName = "Convospace-ALB"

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

try {
    Write-Host "`n[1/3] Verifying AWS account..." -ForegroundColor Cyan
    $identity = Invoke-AwsJson @("sts","get-caller-identity","--output","json")
    if ($identity.Account -ne "540659181267") { throw "Wrong AWS account: $($identity.Account)" }

    Write-Host "`n[2/3] Scaling ECS service to zero..." -ForegroundColor Cyan
    & aws ecs update-service --cluster $Cluster --service $Service --desired-count 0 --region $Region --no-cli-pager | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not set ECS desired count to zero" }

    & aws ecs wait services-stable --cluster $Cluster --services $Service --region $Region
    if ($LASTEXITCODE -ne 0) { throw "ECS service did not reach stable zero-task state; ALB has not been deleted" }

    Write-Host "`n[3/3] Deleting the ALB (if present)..." -ForegroundColor Cyan
    $lbs = Invoke-AwsJson @("elbv2","describe-load-balancers","--region",$Region,"--query","LoadBalancers[?LoadBalancerName=='$AlbName'] | [0]","--output","json")
    if ($null -ne $lbs) {
        $arn = $lbs.LoadBalancerArn
        & aws elbv2 delete-load-balancer --load-balancer-arn $arn --region $Region --no-cli-pager | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not delete ALB" }
        & aws elbv2 wait load-balancers-deleted --load-balancer-arns $arn --region $Region
        if ($LASTEXITCODE -ne 0) { throw "ALB deletion waiter failed" }
    } else {
        Write-Host "ALB is already absent." -ForegroundColor Yellow
    }

    Write-Host "`nShutdown completed: ECS desired count is zero and ALB is deleted." -ForegroundColor Green
    Write-Host "ECR repository, ECS service/task definitions, target group, certificate, VPC and security groups are retained."
}
catch {
    Write-Host "`nSTOP FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
