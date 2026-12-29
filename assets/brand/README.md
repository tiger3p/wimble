# Wimble Brand Assets

Official SVG brand assets for **Wimble** ([`tiger3p/wimble`](https://github.com/tiger3p/wimble), pure-Zig single-shard embedded search, columnar, and vector library).

All SVGs use baked `<path>` geometry with no external fonts, `<mask>`, or `<clipPath>` dependencies so they render identically across GitHub READMEs, docs sites, favicons, and native app icons.

## Files (`wimble/`)

| File | Usage | Spec / Color |
| --- | --- | --- |
| `wimble/wimble-mark.svg` | Adaptive standalone mark for web/CSS/docs | `128×128`, single `<path>`, `currentColor` |
| `wimble/wimble-mark-light.svg` | Standalone mark on light background | `128×128`, `#0F172A` |
| `wimble/wimble-mark-dark.svg` | Standalone mark on dark background | `128×128`, `#F8FAFC` |
| `wimble/wimble-app-icon-dark.svg` | Dark app icon / favicon / avatar | `128×128`, `#090C14` (`rx=28`) + `#F8FAFC` |
| `wimble/wimble-logo-light.svg` | Horizontal lockup on light background (`Wimble`) | `64px` height, `#0F172A`, `Geist` outline |
| `wimble/wimble-logo-dark.svg` | Horizontal lockup on dark background (`Wimble`) | `64px` height, `#F8FAFC`, `Geist (-20 wght)` |

## Design System Specs

- **Colors (Pure Monochrome)**:
  - Light Ink: `#0F172A` (on `#FFFFFF` / `#F8FAFC`)
  - Dark Ink: `#F8FAFC` (on `#090C14` / `#000000`)
- **Symbol Rules**:
  - Single `<path fill-rule="evenodd"/>`, `8.4 / 100` outer wall thickness
  - Minimum recommended size: `16px` mark, `20px` lockup height
  - Clearspace: at least `0.25×` symbol height on all sides
- **Typography & Optical Spacing**:
  - Typeface: **Geist** (SIL Open Font License 1.1, baked `<path>` outlines)
  - Casing: Title Case (`Wimble`), optical gap `0.17× H`

## GitHub README Snippet

```html
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/wimble/wimble-logo-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/brand/wimble/wimble-logo-light.svg">
  <img alt="Wimble" src="assets/brand/wimble/wimble-logo-light.svg" height="40">
</picture>
```
