# Roo Industries Brand Integration

The optimizer app should use the same brand source as `rooindustries.com` and the public `Rooindustries/RooIndustries` repo.

## Naming

Use **Roo Industries** in product text, titles, shortcuts, descriptions and documentation. Code identifiers and executable names use `RooIndustries`; environment variables use `ROO_INDUSTRIES_`; lowercase identifiers use `roo-industries-`. Do not shorten the company name.

The naming check runs through `tools/validation/check_baseline.py` and can be run separately with `tools/validation/check_branding.py`. Official third-party product identities and source URLs keep their original names. Encoded data such as an embedded image is never renamed; when it happens to contain the short name, its exact text is listed as an exception for that file.

Existing installations retain their original data directory in place so absolute recovery paths and reviewed hashes remain valid. Fresh installations use the full product directory name. The explicit compatibility modules retain only the old storage, environment, theme, job, task, restore-staging and cross-version exclusion identities needed to read settings and restore earlier changes. Current executables, UI, scripts, resources and newly created task labels use the full name. Historical measurement inputs remain readable without rewriting the recorded evidence.

## Copied Assets

Assets live in:

```text
assets\brand\roo-industries
```

Important files:

| File | Use |
|---|---|
| `embed_logo.png` | Primary large brand mark and OpenGraph-style logo |
| `favicon-96x96.png` | Compact app/nav icon |
| `favicon.ico` | Windows app icon |
| `web-app-manifest-192x192.png` | PWA/app tile icon |

## Font

The app uses Manrope from `docs\internal\frontend\RooIndustries.OptimizationSuite.App\Assets\Fonts`.

## Themes

| Theme | Source attribute | Purpose | Short version |
|---|---:|---|---|
| Roo Industries Blue | `default` | Main brand theme | Deep navy, cyan, electric performance feel |
| Blackout Gold | `dark` | Premium alternate | Black graphite surfaces, silver text, gold accents |

Both themes are dark. Do not add a plain light mode unless it is designed separately.

## App Guidance

The website is expressive and marketing-forward. The optimizer app should keep the brand but make the UI more operational:

| Area | Direction |
|---|---|
| Dashboards | Dense, scan-friendly, not a landing page |
| Cards | Use for modules, results, and repeated items only |
| Glow | Use sparingly for active states, passes, warnings, and benchmark highlights |
| Buttons | Icon-first where possible; color should communicate risk and action |
| Themes | Token-driven, so safety views, benchmark views, and client flows stay consistent |
| Logo | Static logo in navigation; animated logo only for splash/loading |

## Sources

- Website: https://www.rooindustries.com
- Public repo: https://github.com/Rooindustries/RooIndustries
