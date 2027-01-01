#!/usr/bin/env node
/**
 * Zero-dependency audit script for ATProtoDrive Stitch prototypes.
 *
 * Enforces canonical Obsidian Workspace tokens (DESIGN.md / DriveTheme.swift),
 * offline self-containment (zero external CDN font or script imports),
 * native ATProtoDrive macOS window chrome (zero Finder titlebar impersonation),
 * zero non-traffic-light decorative status dots, exact 16:10 full-bleed PNG
 * geometry (2560x1600 @2x), and manifest.json consistency across all 13 screens.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');
const PROTOTYPES_DIR = path.join(REPO_ROOT, 'stitch', 'prototypes');
const SHARED_CSS_PATH = path.join(PROTOTYPES_DIR, '_shared', 'obsidian-tokens.css');
const MANIFEST_PATH = path.join(PROTOTYPES_DIR, 'manifest.json');

const EXPECTED_WIDTH = 2560;
const EXPECTED_HEIGHT = 1600;
const OBSIDIAN_AUDIT_WAVES = new Set(['flagship', 'core']);
const EXPECTED_OBSIDIAN_SCREEN_COUNT = 13;
const MAX_PNG_BYTES = 1024 * 1024; // Matches .pre-commit-config.yaml --maxkb=1024
const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

const REQUIRED_SHARED_TOKENS = [
  '#1c1c1e',
  '#252527',
  '#2d2d30',
  '#333336',
  '#0a84ff',
  '#4ac4f3',
  '#1da8e8',
  '#5e5ce6',
  '#30d158',
  '#ffd60a',
  '-apple-system',
  'SF Mono',
];

const FORBIDDEN_PATTERNS = [
  { label: 'Material 3 background #111317', regex: /#111317/i },
  { label: 'Material 3 surface-container-low #1a1c1f', regex: /#1a1c1f/i },
  { label: 'Material 3 primary #aac7ff', regex: /#aac7ff/i },
  { label: 'Material 3 surface-container #1e2023', regex: /#1e2023/i },
  { label: 'Material 3 outline-variant #414754', regex: /#414754/i },
  { label: 'External Google Fonts CDN', regex: /fonts\.googleapis\.com/i },
  { label: 'External Tailwind CDN', regex: /cdn\.tailwindcss\.com/i },
  { label: 'Forbidden font Inter', regex: /\bInter\b/ },
  { label: 'Forbidden font JetBrains Mono', regex: /JetBrains Mono/i },
  { label: 'Forbidden icon font Material Symbols', regex: /Material[\s+]Symbols|material-symbols/i },
  { label: 'Letterboxing max-w-[1280px] wrapper', regex: /max-w-\[1280px\]|max-h-\[800px\]/i },
];

const errors = [];

function fail(scope, message) {
  errors.push(`[${scope}] ${message}`);
}

function readPngDimensions(filePath) {
  const buf = fs.readFileSync(filePath);
  if (buf.length < 24 || !buf.subarray(0, 8).equals(PNG_SIGNATURE)) {
    return { valid: false, size: buf.length };
  }
  return {
    valid: true,
    width: buf.readUInt32BE(16),
    height: buf.readUInt32BE(20),
    size: buf.length,
  };
}

function checkSharedStylesheet() {
  if (!fs.existsSync(SHARED_CSS_PATH)) {
    fail('_shared/obsidian-tokens.css', 'Missing shared token stylesheet');
    return;
  }
  const css = fs.readFileSync(SHARED_CSS_PATH, 'utf8');
  for (const token of REQUIRED_SHARED_TOKENS) {
    if (!css.includes(token)) {
      fail('_shared/obsidian-tokens.css', `Missing canonical Obsidian token: ${token}`);
    }
  }
  for (const rule of FORBIDDEN_PATTERNS) {
    if (rule.regex.test(css)) {
      fail('_shared/obsidian-tokens.css', `Contains forbidden pattern: ${rule.label}`);
    }
  }
}

function checkNoDecorativeDots(slug, html) {
  // Strip the traffic-lights container before scanning for circular dot patterns
  const withoutTrafficLights = html.replace(
    /<div[^>]*class="[^"]*traffic-lights[^"]*"[^>]*>[\s\S]*?<\/div>/gi,
    ''
  );
  const dotPatterns = [
    /\b(?:w-2|w-2\.5|w-3)\s+(?:h-2|h-2\.5|h-3)\s+rounded-full\b/i,
    /\bstatus-dot\b/i,
    /border-radius\s*:\s*(?:50%|9999px)[^;]*width\s*:\s*(?:6|7|8|9|10)px/i,
  ];
  for (const pattern of dotPatterns) {
    if (pattern.test(withoutTrafficLights)) {
      fail(slug, `Contains non-traffic-light decorative status dot matching ${pattern}`);
    }
  }
}

function checkNoFinderWindowChrome(slug, html) {
  const titleMatch = html.match(/<title>([\s\S]*?)<\/title>/i);
  if (titleMatch && /\bFinder\b/i.test(titleMatch[1])) {
    fail(slug, `Document <title> impersonates Finder: "${titleMatch[1].trim()}"`);
  }
  const headerMatch = html.match(/<header[\s\S]*?<\/header>/i);
  if (headerMatch && /\bFinder\b/i.test(headerMatch[0])) {
    fail(slug, 'Window titlebar <header> contains literal "Finder" chrome');
  }
}

function checkSidebarParity(slug, html) {
  const asideMatch = html.match(/<aside[^>]*class="[^"]*sidebar[^"]*"[^>]*>[\s\S]*?<\/aside>/i);
  if (!asideMatch) {
    fail(slug, 'Missing canonical <aside class="sidebar">');
    return;
  }
  const sidebar = asideMatch[0];
  const requiredSidebarStrings = [
    'On My Mac',
    'Opened &amp; Recent',
    'Utilities',
    'Open Public Repository…',
    'Open Space by URI…',
  ];
  for (const required of requiredSidebarStrings) {
    if (!sidebar.includes(required)) {
      fail(slug, `Sidebar missing required DriveSidebarView entry: ${required}`);
    }
  }
  const forbiddenSidebarEntries = [
    />\s*Disk &amp; Vault\s*</i,
    />\s*Settings\s*</i,
    />\s*Storage\s*</i,
    />\s*Storage Quota\s*</i,
  ];
  for (const forbidden of forbiddenSidebarEntries) {
    if (forbidden.test(sidebar)) {
      fail(slug, `Sidebar contains invented entry matching ${forbidden}`);
    }
  }
}

function checkScreenSpecificInvariants(slug, html) {
  if (slug === 'drive-workspace') {
    if (!html.includes('#4ac4f3') || !html.includes('#1da8e8')) {
      fail(slug, 'Missing filled cyan gradient folders (#4ac4f3 -> #1da8e8)');
    }
    if (!html.includes('#ffd60a')) {
      fail(slug, 'Missing #ffd60a gold star indicator');
    }
  }
  if (slug === 'server-and-account') {
    for (const col of ['Scope', 'Requested', 'Granted', 'Status', 'Re-Consent']) {
      if (!html.includes(col)) {
        fail(slug, `Missing OAuth scope diff control or column: ${col}`);
      }
    }
    if (/>\s*New Folder\s*</i.test(html) || />\s*Sort &amp; Filter\s*</i.test(html)) {
      fail(slug, 'Diagnostics view must not render file-browser toolbar buttons');
    }
  }
  if (slug === 'storage-overview') {
    for (const label of ['Back to Files', 'Offline Sync', 'Labyrinth Vault', 'Storage']) {
      if (!html.includes(label)) {
        fail(slug, `Missing inline DriveWorkspaceLensHeaderBar control: ${label}`);
      }
    }
  }
}

function main() {
  checkSharedStylesheet();

  if (!fs.existsSync(MANIFEST_PATH)) {
    fail('manifest.json', 'Missing stitch/prototypes/manifest.json');
  } else {
    const manifest = JSON.parse(fs.readFileSync(MANIFEST_PATH, 'utf8'));
    const screens = Array.isArray(manifest.screens) ? manifest.screens : [];
    const obsidianScreens = screens.filter((s) => OBSIDIAN_AUDIT_WAVES.has(s.wave));
    const trackedCoreViews = screens.filter(
      (s) => typeof s.trackedCoreView === 'string' && s.trackedCoreView.trim().length > 0
    );

    if (obsidianScreens.length !== EXPECTED_OBSIDIAN_SCREEN_COUNT) {
      fail(
        'manifest.json',
        `Expected ${EXPECTED_OBSIDIAN_SCREEN_COUNT} flagship/core Obsidian screens, found ${obsidianScreens.length}`
      );
    }
    const expectedCoverage = `${trackedCoreViews.length}/${trackedCoreViews.length}`;
    if (manifest.coreViewCoverage !== expectedCoverage) {
      fail(
        'manifest.json',
        `coreViewCoverage is "${manifest.coreViewCoverage}", expected "${expectedCoverage}"`
      );
    }
    if (
      manifest.renderedImageSize?.width !== EXPECTED_WIDTH ||
      manifest.renderedImageSize?.height !== EXPECTED_HEIGHT
    ) {
      fail(
        'manifest.json',
        `renderedImageSize is ${manifest.renderedImageSize?.width}x${manifest.renderedImageSize?.height}, expected ${EXPECTED_WIDTH}x${EXPECTED_HEIGHT}`
      );
    }

    for (const screen of screens) {
      const slug = screen.slug;
      const isObsidianCore = OBSIDIAN_AUDIT_WAVES.has(screen.wave);
      const htmlPath = path.join(REPO_ROOT, screen.html);
      const pngPath = path.join(REPO_ROOT, screen.png);
      const sourcePath = path.join(REPO_ROOT, screen.sourceFile);

      if (slug === 'storage-overview' && screen.sourceFile !== 'ATProtoDrive/Drive/DriveUsage.swift') {
        fail(
          'manifest.json',
          `storage-overview sourceFile is "${screen.sourceFile}", expected "ATProtoDrive/Drive/DriveUsage.swift"`
        );
      }

      if (!fs.existsSync(sourcePath)) {
        fail('manifest.json', `${slug} sourceFile does not exist: ${screen.sourceFile}`);
      }

      if (isObsidianCore) {
        if (
          screen.imageSize?.width !== EXPECTED_WIDTH ||
          screen.imageSize?.height !== EXPECTED_HEIGHT
        ) {
          fail(
            'manifest.json',
            `${slug} imageSize is ${screen.imageSize?.width}x${screen.imageSize?.height}, expected ${EXPECTED_WIDTH}x${EXPECTED_HEIGHT}`
          );
        }
      }

      if (!fs.existsSync(htmlPath)) {
        fail(slug, `Missing HTML file: ${screen.html}`);
      } else if (isObsidianCore) {
        const html = fs.readFileSync(htmlPath, 'utf8');
        if (!html.includes('../_shared/obsidian-tokens.css')) {
          fail(slug, 'Does not link ../_shared/obsidian-tokens.css');
        }
        for (const rule of FORBIDDEN_PATTERNS) {
          if (rule.regex.test(html)) {
            fail(slug, `Contains forbidden pattern: ${rule.label}`);
          }
        }
        checkNoFinderWindowChrome(slug, html);
        checkNoDecorativeDots(slug, html);
        checkSidebarParity(slug, html);
        checkScreenSpecificInvariants(slug, html);
      }

      if (!fs.existsSync(pngPath)) {
        fail(slug, `Missing PNG file: ${screen.png}`);
      } else {
        const info = readPngDimensions(pngPath);
        if (!info.valid) {
          fail(slug, `Invalid PNG header: ${screen.png}`);
        } else {
          const expectedW = isObsidianCore ? EXPECTED_WIDTH : screen.imageSize?.width;
          const expectedH = isObsidianCore ? EXPECTED_HEIGHT : screen.imageSize?.height;
          if (info.width !== expectedW || info.height !== expectedH) {
            fail(
              slug,
              `PNG dimensions are ${info.width}x${info.height}, expected ${expectedW}x${expectedH}`
            );
          }
          if (info.size > MAX_PNG_BYTES) {
            fail(
              slug,
              `PNG size ${(info.size / 1024).toFixed(1)} KB exceeds 1024 KB pre-commit limit`
            );
          }
        }
      }
    }
  }

  if (errors.length > 0) {
    console.error(`Prototype audit FAILED with ${errors.length} error(s):\n`);
    for (const err of errors) {
      console.error(`  - ${err}`);
    }
    process.exit(1);
  }

  console.log(
    `Prototype audit PASSED: ${EXPECTED_OBSIDIAN_SCREEN_COUNT}/${EXPECTED_OBSIDIAN_SCREEN_COUNT} Obsidian screens verified (${EXPECTED_WIDTH}x${EXPECTED_HEIGHT}) and all manifest assets validated.`
  );
}

main();
