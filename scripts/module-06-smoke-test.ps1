#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Smoke-tests the Module 6 Helm release against the local kind cluster.

.DESCRIPTION
    Verifies the chart and the installed release:
      1. helm lint and helm template succeed
      2. the coffee-platform release is deployed
      3. every workload from the chart has its replicas Ready
      4. the Ingress, HPA and PDB are present
      5. an order reaches PRINTED through the Ingress

    This script is unattended. The release lifecycle walkthrough (upgrade,
    rollback, uninstall, reinstall) is scripts/module-06-release-drills.ps1.

    Exits 0 when every check passes, 1 otherwise.

.NOTES
    Requires kubectl and helm on PATH and the k8s-lab cluster with the chart
    installed. See docs/module-06-helm-release.md.
#>
[CmdletBinding()]
param(
    [string]$Namespace = 'k8s-lab',
    [string]$Release = 'coffee-platform',
    [string]$Chart = 'infra/helm/coffee-platform',
    [string]$BaseUrl = 'http://localhost'
)

$ErrorActionPreference = 'Stop'

$script:Checks = 0
$script:Failures = 0

function Write-Step {
    param([string]$Title)
    Write-Host "`n== $Title" -ForegroundColor Cyan
}

function Write-Pass {
    param([string]$Message)
    $script:Checks++
    Write-Host "   PASS  $Message" -ForegroundColor Green
}

function Write-Fail {
    param([string]$Message)
    $script:Checks++
    $script:Failures++
    Write-Host "   FAIL  $Message" -ForegroundColor Red
}

function Assert-Equal {
    param($Actual, $Expected, [string]$What)
    if ("$Actual" -eq "$Expected") {
        Write-Pass "$What = $Actual"
    }
    else {
        Write-Fail "$What expected '$Expected' but was '$Actual'"
    }
}

function Assert-True {
    param([bool]$Condition, [string]$What)
    if ($Condition) {
        Write-Pass $What
    }
    else {
        Write-Fail $What
    }
}

function Get-KubectlOutput {
    param([string[]]$Arguments)
    $output = & kubectl @Arguments 2>$null
    if ($LASTEXITCODE -ne 0) {
        throw "kubectl $($Arguments[0]) failed with exit code $LASTEXITCODE"
    }
    return @($output)
}

function Wait-OrderStatus {
    param([string]$OrderId, [string]$Expected, [int]$TimeoutSeconds = 60)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $status = $null
    while ((Get-Date) -lt $deadline) {
        $status = (Invoke-RestMethod -Uri "$BaseUrl/api/orders/$OrderId").status
        if ($status -eq $Expected) {
            return $status
        }
        Start-Sleep -Milliseconds 500
    }
    return $status
}

# The HPA owns the order-service replica count, so the Deployment may briefly
# report fewer Ready replicas than its floor right after an install.
function Wait-ForReadyReplicas {
    param([string]$Kind, [string]$Name, [int]$Minimum, [int]$TimeoutSeconds = 120)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $ready = 0
    do {
        $value = ((& kubectl get $Kind $Name -n $Namespace `
                    -o jsonpath='{.status.readyReplicas}' 2>$null) -join '').Trim()
        $ready = if ($value -eq '') { 0 } else { [int]$value }
        if ($ready -ge $Minimum) {
            return $ready
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    return $ready
}

Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    Write-Step 'Prerequisites'
    foreach ($tool in 'kubectl', 'helm') {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool was not found on PATH."
        }
    }
    Write-Pass 'kubectl and helm are on PATH'

    Write-Step 'Chart validation'
    & helm lint $Chart | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) 'helm lint passes'

    $rendered = @(& helm template $Release $Chart -n $Namespace)
    $kinds = @($rendered | Where-Object { $_ -match '^kind:' } |
        ForEach-Object { ($_ -split ':', 2)[1].Trim() })
    Assert-True ($LASTEXITCODE -eq 0 -and $kinds.Count -gt 0) `
        "helm template renders $($kinds.Count) objects"
    foreach ($kind in 'ConfigMap', 'StatefulSet', 'Deployment', 'Service', 'Ingress', 'HorizontalPodAutoscaler', 'PodDisruptionBudget') {
        Assert-True ($kinds -contains $kind) "template includes $kind"
    }

    Write-Step 'Release'
    $releases = @((& helm list -n $Namespace -o json) -join "`n" | ConvertFrom-Json)
    $current = $releases | Where-Object { $_.name -eq $Release } | Select-Object -First 1
    if ($null -eq $current) {
        throw "release $Release is not installed in $Namespace."
    }
    Assert-Equal $current.status 'deployed' 'release status'
    Assert-True ([int]$current.revision -ge 1) "release is at revision $($current.revision)"

    Write-Step 'Workloads'
    $workloads = @(
        @{ Kind = 'statefulset'; Name = 'postgres'; Replicas = 1 }
        @{ Kind = 'statefulset'; Name = 'kafka'; Replicas = 1 }
        @{ Kind = 'deployment'; Name = 'order-service'; Replicas = 2 }
        @{ Kind = 'deployment'; Name = 'payment-service'; Replicas = 1 }
        @{ Kind = 'deployment'; Name = 'print-service'; Replicas = 1 }
        @{ Kind = 'deployment'; Name = 'frontend-web'; Replicas = 2 }
    )
    foreach ($workload in $workloads) {
        & kubectl rollout status "$($workload.Kind)/$($workload.Name)" -n $Namespace --timeout=180s 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Fail "$($workload.Name) did not become ready"
            continue
        }
        $ready = Wait-ForReadyReplicas -Kind $workload.Kind -Name $workload.Name `
            -Minimum $workload.Replicas
        Assert-True ($ready -ge $workload.Replicas) `
            "$($workload.Name) has $ready Ready replica(s)"
    }

    Write-Step 'Platform objects'
    foreach ($object in 'ingress/coffee-platform', 'hpa/order-service', 'pdb/order-service') {
        & kubectl get $object -n $Namespace -o name 2>$null | Out-Null
        Assert-True ($LASTEXITCODE -eq 0) "$object exists"
    }

    Write-Step 'Order flow through the Ingress'
    $products = Invoke-RestMethod -Uri "$BaseUrl/api/products" -TimeoutSec 10
    Assert-True (($products | Measure-Object).Count -eq 5) 'the platform is reachable through the Ingress'

    $user = "helm-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/carts/$user/items" `
        -ContentType 'application/json' -Body '{"productId":1,"quantity":2}' | Out-Null
    $order = Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/orders" `
        -ContentType 'application/json' -Body (@{ userId = $user } | ConvertTo-Json)
    $status = Wait-OrderStatus -OrderId $order.id -Expected 'PRINTED'
    Assert-Equal $status 'PRINTED' 'order reaches PRINTED'
}
catch {
    Write-Fail $_.Exception.Message
}
finally {
    Pop-Location
}

Write-Host ''
if ($script:Failures -eq 0) {
    Write-Host "All $($script:Checks) checks passed." -ForegroundColor Green
    exit 0
}

Write-Host "$($script:Failures) of $($script:Checks) checks failed." -ForegroundColor Red
exit 1
