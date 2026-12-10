# Camera color and LUTs

## Cube lookup tables

Read plain-text `.cube` files with one `LUT_1D_SIZE` or `LUT_3D_SIZE` between 2 and 65, an optional quoted `TITLE`, and optional RGB `DOMAIN_MIN` and `DOMAIN_MAX` headers (default 0 and 1). Each channel's maximum must be greater than its minimum. Ignore blank lines and `#` comments outside a title. Require exactly the declared number of finite RGB rows; a refusal includes the first offending source line (or the next line at end of file).

A 1D table interpolates each channel independently. A 3D table stores red fastest and blue slowest and interpolates trilinearly. Clamp input coordinates to the table's domain when sampling. Amount runs from identity (0%) to the table output (100%), so a partially applied table blends with the *unclamped* input. The Swift and C# Cores replay the same synthetic samples in `shared/fixtures/looks/cube-cases.json`.
