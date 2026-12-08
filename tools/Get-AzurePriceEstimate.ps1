<#
.SYNOPSIS
    Prices a list of Azure components against the Azure Retail Prices API
    (https://prices.azure.com/api/retail/prices). No sign-in needed.

.DESCRIPTION
    Reads a component CSV (one row per meter you want priced), pulls the
    matching retail meters from the API in your chosen currency, works out
    the monthly cost and writes a results CSV plus an environment summary.

    The script adapts quantities to each meter's unitOfMeasure:
      Basis = Count : number of resources running all month (instances,
                      vCores, endpoints, keys, servers). Multiplied by hours
                      in the month if the meter is hourly, by days if daily,
                      used as-is if the meter is monthly.
      Basis = Usage : quantity already in the meter's base unit (GB,
                      requests, operations, emails, executions). Divided by
                      the unit size (for example 10K for operations).

    Tiered meters (tierMinimumUnits) are charged graduated, tier by tier.
    Reservation rows (PriceType = Reservation) are spread over the term.

.PARAMETER ComponentFile
    Path to the component CSV (see components-template.csv for the layout).

.PARAMETER Currency
    ISO currency code. Default GBP.

.PARAMETER Discover
    Instead of pricing, write every candidate meter for each row to a
    discovery CSV so you can tighten the patterns or pin a MeterId.

.EXAMPLE
    .\Get-AzurePriceEstimate.ps1 -ComponentFile .\components-template.csv -Discover
    .\Get-AzurePriceEstimate.ps1 -ComponentFile .\components-template.csv
    .\Get-AzurePriceEstimate.ps1 -ComponentFile .\components-template.csv -Currency USD -Verbose

.NOTES
    Works in Windows PowerShell 5.1 and PowerShell 7+.
    Retail list prices only. Non-USD prices are published by Microsoft as a
    reference; EA, MCA and CSP customer prices differ.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ComponentFile,
    [string]$Currency = 'GBP',
    [double]$HoursPerMonth = 730,
    [double]$DaysPerMonth = 30.4,
    [string]$OutFile,
    [switch]$Discover
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ApiBase = 'https://prices.azure.com/api/retail/prices'
$script:Cache = @{}
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
if (-not $OutFile) {
    if ($Discover) { $OutFile = ".\meter-discovery-$stamp.csv" } else { $OutFile = ".\price-estimate-$stamp.csv" }
}

function Get-RetailPrices {
    param([string]$Service, [string]$Region, [string]$PriceType)
    $key = "$Service|$Region|$PriceType"
    if ($script:Cache.ContainsKey($key)) { return $script:Cache[$key] }

    $filters = @("serviceName eq '$Service'")
    if ($Region)    { $filters += "armRegionName eq '$Region'" }
    if ($PriceType) { $filters += "priceType eq '$PriceType'" }
    $uri = $ApiBase + "?currencyCode='" + $Currency + "'&`$filter=" + [uri]::EscapeDataString($filters -join ' and ')

    $items = New-Object System.Collections.Generic.List[object]
    $page = 0
    while ($uri) {
        $page++
        Write-Verbose "GET page $page for [$key]"
        $attempt = 0
        while ($true) {
            try { $resp = Invoke-RestMethod -Uri $uri -Method Get; break }
            catch {
                $attempt++
                if ($attempt -ge 4) { throw }
                Start-Sleep -Seconds (2 * $attempt)   # simple back-off for throttling
            }
        }
        if ($resp.Items) { foreach ($i in $resp.Items) { $items.Add($i) } }
        $uri = $resp.NextPageLink
    }
    Write-Verbose "[$key] returned $($items.Count) meters"
    $script:Cache[$key] = $items
    return $items
}

function Get-UnitSize([string]$Uom) {
    # "1 Hour" -> 1, "10K" -> 10000, "1 GB/Month" -> 1, "100 Hours" -> 100, "1M" -> 1000000
    if ($Uom -match '^\s*([\d\.]+)\s*([KkMm]?)') {
        $n = [double]$Matches[1]
        switch ($Matches[2].ToUpper()) { 'K' { $n *= 1e3 } 'M' { $n *= 1e6 } }
        return $n
    }
    return 1
}

function Get-TieredCost($Tiers, [double]$Units) {
    $sorted = @($Tiers | Sort-Object { [double]$_.tierMinimumUnits })
    $cost = 0.0
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        $lo = [double]$sorted[$i].tierMinimumUnits
        if ($i + 1 -lt $sorted.Count) { $hi = [double]$sorted[$i + 1].tierMinimumUnits } else { $hi = [double]::MaxValue }
        if ($Units -gt $lo) { $cost += ([math]::Min($Units, $hi) - $lo) * [double]$sorted[$i].retailPrice }
    }
    return $cost
}

function Test-Like($Value, $Pattern) {
    if ([string]::IsNullOrWhiteSpace($Pattern)) { return $true }
    return ($Value -like $Pattern)
}

$rows = Import-Csv -Path $ComponentFile
$results = New-Object System.Collections.Generic.List[object]

foreach ($c in $rows) {
    if ([string]::IsNullOrWhiteSpace($c.Card)) { continue }
    $priceType = if ($c.PriceType) { $c.PriceType } else { 'Consumption' }
    $all = Get-RetailPrices -Service $c.ServiceName -Region $c.Region -PriceType $priceType

    if ($Discover) {
        # Loose match: product pattern only, so you can see every sku/meter on offer
        $cands = $all | Where-Object { (Test-Like $_.productName $c.ProductLike) -and (Test-Like $_.location $c.LocationLike) }
        foreach ($m in $cands) {
            $results.Add([pscustomobject]@{
                Card = $c.Card; Description = $c.Description
                MatchesRow = ((Test-Like $m.skuName $c.SkuLike) -and (Test-Like $m.meterName $c.MeterLike))
                serviceName = $m.serviceName; armRegionName = $m.armRegionName; location = $m.location
                productName = $m.productName; skuName = $m.skuName; meterName = $m.meterName
                meterId = $m.meterId; unitOfMeasure = $m.unitOfMeasure; tierMinimumUnits = $m.tierMinimumUnits
                retailPrice = $m.retailPrice; reservationTerm = $m.reservationTerm; isPrimaryMeterRegion = $m.isPrimaryMeterRegion
            })
        }
        continue
    }

    if ($c.MeterId) {
        $match = @($all | Where-Object { $_.meterId -eq $c.MeterId })
    } else {
        $match = @($all | Where-Object {
            (Test-Like $_.productName $c.ProductLike) -and
            (Test-Like $_.skuName     $c.SkuLike)     -and
            (Test-Like $_.meterName   $c.MeterLike)   -and
            (Test-Like $_.location    $c.LocationLike)
        })
    }
    if ($priceType -eq 'Reservation' -and $c.Term) { $match = @($match | Where-Object { $_.reservationTerm -eq $c.Term }) }
    # Drop non-primary duplicates where a primary meter exists
    if (@($match | Where-Object { $_.isPrimaryMeterRegion }).Count -gt 0) { $match = @($match | Where-Object { $_.isPrimaryMeterRegion }) }

    $meterIds = @($match | Select-Object -ExpandProperty meterId -Unique)
    $status = 'OK'
    if ($meterIds.Count -eq 0) { $status = 'NO MATCH' }
    elseif ($meterIds.Count -gt 1) { $status = "MULTIPLE ($($meterIds.Count)) - used first" }

    $qty  = [double]$c.Quantity
    $free = if ($c.FreeUnits) { [double]$c.FreeUnits } else { 0 }
    $monthly = $null; $unitPrice = $null; $uom = $null; $units = $null; $m0 = $null

    if ($meterIds.Count -eq 0 -and $c.ManualUnitPrice) {
        # Meter not in the API: price per Quantity unit from the CSV
        $status = 'MANUAL PRICE'
        $unitPrice = [double]$c.ManualUnitPrice
        $uom = 'manual (per Quantity unit)'
        $units = [math]::Max(0, $qty - $free)
        $monthly = $units * $unitPrice
    }
    elseif ($meterIds.Count -gt 0) {
        $tiers = @($match | Where-Object { $_.meterId -eq $meterIds[0] })
        $m0  = $tiers | Sort-Object { [double]$_.tierMinimumUnits } | Select-Object -First 1
        $uom = $m0.unitOfMeasure
        $unitPrice = [double]$m0.retailPrice

        if ($priceType -eq 'Reservation') {
            $termMonths = if ($m0.reservationTerm -like '3*') { 36 } elseif ($m0.reservationTerm -like '5*') { 60 } else { 12 }
            $units = $qty
            $monthly = $qty * $unitPrice / $termMonths
        } else {
            $size = Get-UnitSize $uom
            if ($c.Basis -eq 'Count') {
                if     ($uom -match 'Hour') { $base = $qty * $HoursPerMonth }
                elseif ($uom -match 'Day')  { $base = $qty * $DaysPerMonth }
                else                        { $base = $qty }
            } else {
                $base = $qty
            }
            $base  = [math]::Max(0, $base - $free)
            $units = $base / $size
            $monthly = Get-TieredCost $tiers $units
        }
    }

    $monthlyOut = $null
    if ($null -ne $monthly) { $monthlyOut = [math]::Round($monthly, 2) }
    $results.Add([pscustomobject]@{
        Card = $c.Card; Environment = $c.Environment; Description = $c.Description; Status = $status
        ProductName = $m0.productName; SkuName = $m0.skuName; MeterName = $m0.meterName; MeterId = $m0.meterId
        Region = $m0.armRegionName; UnitOfMeasure = $uom; UnitPrice = $unitPrice
        Quantity = $qty; Basis = $c.Basis; FreeUnits = $free; BillableUnits = $units
        Monthly = $monthlyOut
        Currency = $Currency; Notes = $c.Notes
    })
}

$results | Export-Csv -Path $OutFile -NoTypeInformation -Encoding UTF8
Write-Host "Written: $OutFile" -ForegroundColor Green

if ($Discover) {
    Write-Host "Discovery rows: $($results.Count). Filter MatchesRow = TRUE to see what each row will pick; paste a meterId into the component CSV to pin it."
    return
}

$problems = @($results | Where-Object { $_.Status -ne 'OK' -and $_.Status -ne 'MANUAL PRICE' })
if ($problems.Count) {
    Write-Warning "$($problems.Count) row(s) need attention (run with -Discover to fix patterns):"
    $problems | Format-Table Card, Description, Status -AutoSize | Out-Host
}

$results | Format-Table Card, Environment, Description, MeterName, UnitOfMeasure, UnitPrice, BillableUnits, Monthly -AutoSize | Out-Host

$summary = $results | Group-Object Environment | ForEach-Object {
    [pscustomobject]@{ Environment = $_.Name; Monthly = [math]::Round(($_.Group | Measure-Object Monthly -Sum).Sum, 2) }
}
$total = ($summary | Measure-Object Monthly -Sum).Sum
$summary | Format-Table -AutoSize | Out-Host
Write-Host ("Monthly total ({0}): {1:N2}   Annual: {2:N2}" -f $Currency, $total, ($total * 12)) -ForegroundColor Cyan
