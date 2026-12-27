# Design System: ATProtoDrive

Ground-truth visual specification for **ATProtoDrive**, a native macOS SwiftUI file manager, Finder File Provider client, and end-to-end encrypted backup utility for local files and permissioned AT Protocol Spaces (Sequoia/Tahoe native desktop heritage).

## 1. Visual Theme & Atmosphere

- **Materiality & Physical Metaphor**: Calm, utilitarian macOS desktop precision inspired by Apple Finder and Disk Utility, paired with cryptographic clarity for Labyrinth encrypted Spaces and `.atdlock` offline backups. Every surface feels anchored, structural, and native to AppKit/SwiftUI — zero generic SaaS dashboards, ungrounded floating cards, gratuitous notification dots, or marketing hero fluff.
- **Appearance & Polarity**: Adapts natively to macOS Light and Dark appearances via semantic SwiftUI/AppKit tokens. Dark mode (canonical desktop reference) pairs deep obsidian workspace canvases (`#1c1c1e`) with subtly elevated translucent sidebar materials (`#252527`) and `1px` crisp hairline separators (`#333336`), keeping file icons, cyan folders, and encryption state immediately scannable.
- **Density & Rhythm**: Compact, keyboard-first productivity density (`38pt` minimum table rows, `12pt` grid gutters, `18pt` horizontal toolbar margins) where actions, sort/filter state, and offline sync status remain visible without crowding content.

## 2. Color Palette & Roles

### Primary Foundation (Dark Reference / Semantic Native)
- **Obsidian Workspace (`#1c1c1e` / `windowBackgroundColor`)**: Primary content canvas behind file tables, grid views, and Encrypted Backups detail views.
- **Vibrant Sidebar Charcoal (`#252527` / `.listStyle(.sidebar)`)**: Translucent left navigation rail separated by a `1px` structural hairline (`#333336`).
- **Elevated Control Surface (`#2d2d30` / `.quaternary.opacity(0.65)`)**: Capsule search inputs, segmented toggles, tile cards (`Color.secondary.opacity(0.06)` unselected), and recessed toolbar buttons.
- **Structural Hairline (`#333336` / `Divider`)**: `1px` rules dividing window panes, toolbar rows, table rows, and bottom status bar.

### Accent & Interactive
- **Cobalt Icon Gradient (`#091650` → `#2250a4`)**: Brand anchor from `AppIcon.icon` (layered frosted folder monogram over deep cobalt-to-ocean linear gradient).
- **System Accent Blue (`#0a84ff` / `Color.accentColor`)**: Prominent primary buttons (`.borderedProminent`), focus rings (`2pt` capsule border on active search), grid tile selection border and tint fill (`Color.accentColor.opacity(0.14)`), and inline guide/action links (`Practice Restore…`, `Files and Recovery Guide`).
- **Folder Cyan Gradient (`#4ac4f3` → `#1da8e8` / `.cyan.gradient`)**: Signature filled folder icons (`folder.fill`) across both list rows and grid tiles.
- **Vault Indigo Gradient (`#5e5ce6` → `#3b49df` / `.indigo.gradient`)**: Encrypted `.atdlock` backup archives (`lock.doc.fill`) and Labyrinth lock shield identity (`lock.shield.fill`).

### Typography & Text Hierarchy
- **Primary Ink (`#f5f5f7` / `.primary`)**: Filenames, window/section titles, breadcrumb destination, primary button labels.
- **Secondary Slate (`#98989d` / `.secondary`)**: File kinds, modified timestamps, right-aligned file sizes, sidebar section headers, explanatory descriptions.
- **Tertiary Hairline Text (`#636366` / `.tertiary`)**: Breadcrumb chevrons (`chevron.right`), placeholder copy, empty-state icons.

### Functional States
- **Encrypted & Synced Green (`#30d158` / `.green`)**: Active Labyrinth end-to-end encryption indicator (`lock.shield.fill` "Encrypted") and success notice banners (`checkmark.circle.fill`).
- **Star Gold (`#ffd60a` / `.yellow`)**: Compact star badge (`star.fill`) on starred rows and top-right corner of grid tiles.
- **Conflict & Rollback Amber (`#ff9f0a` / `.orange`)**: Warning banners (`exclamationmark.circle`) for rollback repair, dropped items, or newer-version conflict notices over `.quaternary.opacity(0.5)`.
- **Error & Permanent Delete Red (`#ff453a` / `.red`)**: Vault unlock failures, destructive confirmation prompts, and error messages.

## 3. Typography Rules

- **Primary UI Face**: Native **SF Pro** (`-apple-system`, system font stack) using SwiftUI semantic text styles so Dynamic Type and macOS legibility stay consistent:
  - **View Title (`.title2.bold()`)**: `22pt` Bold, tight tracking (`-0.01em`) — used for top-level feature headers (`Encrypted Backups`, `Storage`).
  - **Section & Breadcrumb Headline (`.headline`)**: `13pt` Semibold (`600`), `18pt` line-height — workspace breadcrumbs (`On My Mac · Sample`, `My Drive`), backup section headers (`Backups in Temporary Library`).
  - **Primary Body & Row Labels (`.body` / `.body.weight(.medium)`)**: `13pt` Regular/Medium, `18pt` line-height — filenames (`lineLimit(1)`, middle truncation), sidebar rows, toolbar buttons.
  - **Callout & Descriptions (`.callout`)**: `12pt` Regular, `17pt` line-height — secondary explanations under setup, unlock, and backup headers.
  - **Metadata & Subtitles (`.caption` / `.caption2`)**: `11pt` / `10pt` Regular — file kind, timestamps, path breadcrumbs under search results, sidebar DIDs and section headers.
- **Monospaced Technical Face**: **SF Mono** (`.body.monospaced()`, `.system(.caption2, design: .monospaced)`) for 40-character Labyrinth recovery codes (`XXXXX-XXXXX-...`), CIDs, AT URIs, and DIDs; `.monospacedDigit()` on all right-aligned file size readouts (`81 bytes`, `4 KB`) and item counters so columns stay vertically aligned.

## 4. Component Stylings

- **Navigation Sidebar (`DriveSidebarView`)**: Native macOS `.listStyle(.sidebar)` (`min: 190pt`, `ideal: 230pt`, `max: 300pt`). Four clean sections: **On My Mac** (`Files`, `Recent`, `Starred`, `Trash`, `Backups`, `Activity`), per-account sections (`My Drive`, `Shared with Me`, `Overview`, `Public Records`, `Public Files`, `Spaces`, `Private App State`, `Backups`, `Activity`, `Server & Account`), **Opened & Recent**, and **Utilities**. Selected rows use macOS rounded translucent highlight (`8pt` radius).
- **Two-Row Workspace Toolbar (`DriveWorkspace.fileToolbar`)**:
  - *Row 1 (`10pt` spacing)*: Action menu pills (`+ New` `.borderedProminent`, `Import`/`Upload` split menu, `Backups` lock-shield menu) on left; optional Drive section picker (`108pt`) + capsule search field (`min 100pt`, `ideal 212pt`, `max 260pt`, `.quaternary.opacity(0.65)` fill, `2pt` accent focus ring) on right.
  - *Row 2 (`8pt` spacing)*: Breadcrumb trail (`On My Mac · Sample › Folder`) on left; contextual selection buttons, `Sort & Filter` borderless menu, and `68pt` List/Grid segmented picker on right. Padded `18pt` horizontal × `14pt` vertical above a `1px` divider.
- **File List Table (`DriveItemsView.table`)**: `.tableStyle(.inset(alternatesRowBackgrounds: false))`. Four sortable columns: **Name** (`min 145pt`, `ideal 350pt`, `26pt` icon + `9pt` gap + filename + optional gold star, `38pt` min row height), **Kind** (`ideal 130pt`, secondary), **Date modified** (`ideal 184pt`, secondary), and **Size** (`ideal 84pt`, `.monospacedDigit()`, right-aligned). Supports Finder drag-and-drop with an `8pt` inset `12pt`-radius dashed `.tint` drop overlay (`2pt` dashed stroke, `9%` fill).
- **File Grid Tiles (`DriveItemsView.tiles`)**: Responsive `LazyVGrid` (`12pt` horizontal & vertical spacing, `16pt` outer padding, tile width `72–226pt` targeting ~`158pt` columns). Each tile has `12pt` corner radius, `12pt` internal padding, `80pt` preview stage (`62pt` icon/thumbnail with top-right gold star badge), medium truncated filename, and caption size/type. Selected state uses `Color.accentColor.opacity(0.14)` fill and `1pt` `Color.accentColor` border.
- **Encrypted Backups & Vault Views (`DriveRecoveryView`, `DriveWorkspace.setup/unlockView`)**: Centered or left-aligned `440–460pt` readable column with a prominent blue/indigo lock shield, bold title + single-sentence subtitle, horizontal pill action strip (`Back Up Local Files…`, `Back Up from Finder…`, `Verify or Restore…`), inline text links (`Practice Restore…`, `Files and Recovery Guide`), and recessed monospaced recovery code cards (`10pt` padding, `8pt` corner radius, `.quaternary.opacity(0.6)`).
- **Pinned Status Bar (`DriveItemsView.statusBar`)**: Full-width footer separated by a `1px` hairline. Left side shows item count (`6 items`) and selection count (`· 2 selected`) or active transfer progress bar (`100pt` width + Cancel link). Right side shows `Encrypted` / `Encrypt…` lock status, `Available offline` / `Changes pending` + Sync Now button, and `Storage` sheet trigger separated by `14pt` vertical hairlines.
- **Right Inspector Drawer (`MainWindowView` / `DriveInspector`)**: Optional `1px`-divided right pane (`264pt` wide for Drive items; `350pt` wide for Public Records and Blob inspection).

## 5. Layout Principles

- **Desktop Canvas Standard**: Designed around a `1160–1280px+` macOS window (`2320×1608` @2x reference captures) with a 3-column adaptive split architecture (`230pt` sidebar + flexible `minWidth: 380pt` center workspace + optional `264–350pt` inspector).
- **Spatial Grid & Spacing**: Strict `4pt` / `8pt` rhythm — `6pt`/`8pt`/`10pt`/`12pt` intra-control gaps, `16pt`/`18pt` pane horizontal gutters, `14pt` toolbar vertical rhythm, `12pt` grid card padding and radii, `1px` crisp pane dividers.
- **Zero Chrome Bloat**: Window titlebar carries Back/Forward navigation capsule, title + subtitle (`On My Mac · Sample / Temporary library`), sidebar toggle, and refresh/inspector capsule buttons; content starts immediately below the 2-row file toolbar with no redundant top headers.

## 6. Design System Notes for Stitch Generation

- **Atmosphere Keywords**: Native macOS Sequoia/Tahoe desktop app, dark-mode Finder precision, Obsidian Workspace (`#1c1c1e`), Vibrant Sidebar Charcoal (`#252527`), crisp `1px` dividers (`#333336`), SF Pro + SF Mono tabular numbers, Folder Cyan Gradient (`#4ac4f3` → `#1da8e8`), Vault Indigo (`#5e5ce6`), System Accent Blue (`#0a84ff`), zero SaaS card clutter.
- **Prompt 1 (Main Files Workspace)**: Native macOS dark-mode three-pane file browser at `1280×800` with a `230pt` translucent charcoal sidebar (`#252527`) listing On My Mac (`Files`, `Recent`, `Starred`, `Trash`, `Backups`, `Activity`) and Utilities, a `#1c1c1e` center pane with two-row toolbar (`+ New`, `Import`, `Backups` pills + capsule search + breadcrumbs + List/Grid toggle), clean inset file table with cyan folder icons (`#4ac4f3`), gold star badges (`#ffd60a`), monospaced file sizes, and a bottom status bar showing item count, green `Encrypted` shield, `Available offline`, and `Storage`.
- **Prompt 2 (Encrypted Backups Hub)**: Native macOS dark-mode view inside the `230pt` sidebar split layout featuring a bold `Encrypted Backups` header with a cobalt-blue lock shield (`#0a84ff`), three horizontal rounded pill buttons (`Back Up Local Files…`, `Back Up from Finder…`, `Verify or Restore…`), blue inline links (`Practice Restore…`, `Files and Recovery Guide`), and cleanly divided `.atdlock` archive rows with right-aligned folder reveal and `Verify or Restore…` buttons.
- **Prompt 3 (My Drive Labyrinth Unlock / Setup)**: Centered `460pt` native macOS empty-state panel on `#1c1c1e` with an SF Symbol `lock.shield` icon, concise explanation of client-side Labyrinth encryption, a recessed `8pt`-rounded SF Mono 40-character recovery code box (`#2d2d30`), copy button + confirmation checkbox, and a prominent `#0a84ff` primary action button.
