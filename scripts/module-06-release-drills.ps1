#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Interactive Module 6 drills: upgrade, history, rollback, uninstall, reinstall.

.DESCRIPTION
    Walks through the release lifecycle the smoke test does not automate. Each
    step explains what will happen, waits for Enter, runs the command, and shows
    the result.

    The uninstall step deletes the chart's objects but deliberately leaves the
    postgres-credentials Secret and the StatefulSet PVCs in place; the reinstall
    mounts the same data.

    This script is interactive and must not run in CI; use
    scripts/module-06-smoke-test.ps1 there.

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

$script:Failed = $false

function Write-Step {
    param([string]$Title)
    Write-Host "`n== $Title" -ForegroundColor Cyan
}

function Confirm-Step {
    param([string]$Message)
    Write-Host "   Press Enter to $Message..." -ForegroundColor Yellow
    Read-Host | Out-Null
}

function Invoke-Step {
    param([scriptblock]$Action, [string]$Failure)
    & $Action
    if ($LASTEXITCODE -ne 0) {
        throw $Failure
    }
}

Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    Write-Step 'Current release'
    Invoke-Step { helm list -n $Namespace } 'helm list failed.'
    Invoke-Step { helm history $Release -n $Namespace } 'release is not installed.'

    Confirm-Step 'upgrade payment-service from 1 to 2 replicas'
    Write-Step 'Upgrade'
    Invoke-Step {
        helm upgrade $Release $Chart -n $Namespace --set paymentService.replicas=2
    } 'helm upgrade failed.'
    Invoke-Step {
        kubectl rollout status deployment/payment-service -n $Namespace --timeout=180s
    } 'payment-service did not become ready.'
    Invoke-Step { helm history $Release -n $Namespace } 'helm history failed.'

    Confirm-Step 'roll back to revision 1'
    Write-Step 'Rollback'
    Invoke-Step {
        helm rollback $Release 1 -n $Namespace --wait --timeout 5m
    } 'helm rollback failed.'
    Invoke-Step {
        kubectl get deployment payment-service -n $Namespace
    } 'could not read payment-service.'
    Invoke-Step { helm history $Release -n $Namespace } 'helm history failed.'

    Confirm-Step 'uninstall the release (Secret and PVCs are kept)'
    Write-Step 'Uninstall'
    Invoke-Step { helm uninstall $Release -n $Namespace } 'helm uninstall failed.'
    Invoke-Step {
        kubectl get secret,pvc -n $Namespace
    } 'could not list the retained Secret and PVCs.'
    Invoke-Step { helm list -n $Namespace } 'helm list failed.'

    Confirm-Step 'reinstall the chart in the same namespace'
    Write-Step 'Reinstall'
    Invoke-Step {
        helm upgrade --install $Release $Chart -n $Namespace --create-namespace
    } 'helm install failed.'
    Invoke-Step {
        kubectl rollout status statefulset/postgres -n $Namespace --timeout=300s
    } 'postgres did not become ready.'
    Invoke-Step {
        kubectl rollout status deployment/order-service -n $Namespace --timeout=300s
    } 'order-service did not become ready.'
    Invoke-Step { helm history $Release -n $Namespace } 'helm history failed.'

    Write-Step 'Check the order flow'
    $user = "drill-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/carts/$user/items" `
        -ContentType 'application/json' -Body '{"productId":1,"quantity":2}' | Out-Null
    $order = Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/orders" `
        -ContentType 'application/json' -Body (@{ userId = $user } | ConvertTo-Json)
    $status = $null
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        $status = (Invoke-RestMethod -Uri "$BaseUrl/api/orders/$($order.id)").status
        if ($status -eq 'PRINTED') {
            break
        }
        Start-Sleep -Milliseconds 500
    }
    if ($status -ne 'PRINTED') {
        throw "order $($order.id) ended in $status instead of PRINTED."
    }
    Write-Host "   PASS  order $($order.id) reached PRINTED" -ForegroundColor Green
}
catch {
    $script:Failed = $true
    Write-Host "   FAIL  $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    Pop-Location
}

if ($script:Failed) {
    exit 1
}
exit 0
