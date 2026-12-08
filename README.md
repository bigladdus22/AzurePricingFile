# Azure Retail Price Estimator

Prices a list of Azure components against the public Azure Retail Prices API and
exports the result to Excel. Two ways to use it, same CSV layout and same pricing rules:

- **Web app** (`src/` + `api/`): an Azure Static Web App for the pre-sales team.
- **PowerShell** (`tools/`): run locally, includes `-Discover` to find the right meter IDs.

```
.github/workflows/azure-static-web-apps.yml   Deploys on every push to main; preview sites for PRs
src/index.html                                Front end (single page, no build step)
src/staticwebapp.config.json                  Sign-in on every route, Node 20 API runtime
src/sample/components-template.csv            Template the page offers for download
api/src/functions/prices.js                   /api/prices: pages the Retail Prices API server-side, caches 6 h
api/package.json, api/host.json               Azure Functions v4, managed by Static Web Apps
tools/Get-AzurePriceEstimate.ps1              PowerShell version, with -Discover
tools/components-template.csv                 Same template for the script
```

## First-time setup

1. **Create an empty GitHub repo** (no README, .gitignore or licence, so the first push is clean).
2. **Push this folder** to `main`:
   ```bash
   git remote add origin https://github.com/<org>/<repo>.git
   git push -u origin main
   ```
   (The folder is already a git repo on `main` with one commit. If you copied the files
   without the `.git` folder, run `git init -b main && git add . && git commit -m "Initial commit"` first.)
3. **Create the Static Web App** in the Azure portal:
   Create a resource > Static Web App > Plan **Free** > Deployment source **Other**.
   Choosing *Other* stops the portal adding a second workflow file to the repo.
4. **Copy the deployment token**: Static Web App > Overview > *Manage deployment token*.
5. **Add it as a repo secret**: GitHub repo > Settings > Secrets and variables > Actions >
   New repository secret, name `AZURE_STATIC_WEB_APPS_API_TOKEN`.
6. **Run the workflow**: Actions > *Deploy to Azure Static Web Apps* > Run workflow
   (or push any change to `main`). The site URL is on the Static Web App overview page.

Every push to `main` redeploys. A pull request into `main` gets its own preview URL,
which is removed when the PR closes.

## Access

- Sign-in is required on every page and on the API; users are sent to Microsoft Entra
  sign-in and the GitHub sign-in route is blocked.
- On the Free plan the built-in Entra provider lets **any** Microsoft account sign in.
  To restrict it to your team, either:
  - **Free plan:** invite each person (Static Web App > Role management > Invite) with a
    role such as `presales`, then change `"allowedRoles": ["authenticated"]` to
    `["presales"]` in `src/staticwebapp.config.json`; or
  - **Standard plan:** register a custom Entra ID provider for your company tenant.
- The app shows public list prices only and stores no customer data.

## Run locally

```bash
npm i -g @azure/static-web-apps-cli azure-functions-core-tools@4
cd api && npm install && cd ..
swa start src --api-location api
```
Open http://localhost:4280 (the emulator shows a fake sign-in page).

## Using the web app

1. Download the template, edit rows in Excel, save as CSV (or keep .xlsx).
2. Drop the file on the page, pick a currency, set **PAYG discount %** if the customer has one (0 = list price), press **Price it**. Changing the discount updates the totals straight away.
3. Fix any **NO MATCH** / **MULTIPLE** rows: tighten the patterns, or run the
   PowerShell tool with `-Discover` and paste the right `meterId` into the row.
4. **Export to Excel** gives Estimate, Summary (live formulas) and About sheets.

## Using the PowerShell tool

```powershell
cd tools
Unblock-File .\Get-AzurePriceEstimate.ps1
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\Get-AzurePriceEstimate.ps1 -ComponentFile .\components-template.csv -Discover   # find meters
.\Get-AzurePriceEstimate.ps1 -ComponentFile .\components-template.csv             # price them
```

## CSV columns

| Column | Meaning |
|---|---|
| Card, Environment, Description | Your labels. Environment drives the subtotals. |
| ServiceName | API `serviceName`, exact (e.g. `Azure App Service`). |
| Region | ARM region (`uksouth`). Blank = all regions (slower; needed for global meters). |
| LocationLike, ProductLike, SkuLike, MeterLike | Wildcard patterns (`*`), case-insensitive. |
| PriceType | `Consumption` (default), `Reservation` or `DevTestConsumption`. |
| Term | Reservations only: `1 Year` or `3 Years`. |
| Basis | `Count` = resources running all month (scaled by the meter's hour/day/month unit). `Usage` = quantity in the meter's base unit (GB, operations...). |
| Quantity, FreeUnits | Amount, and any free allowance to subtract. |
| MeterId | Optional. Pins the row to one meter and ignores the patterns. |
| DiscountEligible | Optional. `Yes` / `No` to force a row in or out of the PAYG discount. Blank = PAYG rows (Consumption, DevTestConsumption) are eligible, reservations are not. |
| ManualUnitPrice | Optional fallback for meters the API doesn't list (e.g. ACS email in GBP). Used only when no meter matches: Monthly = (Quantity − FreeUnits) × price. Shown as **MANUAL PRICE**. |

Region tip: Private Link and SQL licence meters are listed under region `Global`, not a UK region.

## Caveats

- Retail list prices. EA, MCA and CSP prices differ; non-USD prices are a reference.
- The template's meter patterns have not been checked against the live API yet: run
  once, then pin `MeterId` on any row that needs it.
- The template is sized for the OEUK platform quote; copy it per customer.
- The price cache lives in memory on a warm function instance and is lost on recycle.
- SheetJS (Excel read/write) loads from cdn.jsdelivr.net. To avoid the third-party CDN,
  save `xlsx.full.min.js` into `src/` and change the `<script src>` in `index.html`.
