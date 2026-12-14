#!/usr/bin/env node
// Fails when view code paints with a fixed color instead of a Theme color (Sources/MailUI/Style.swift).
// Fixed colors do not follow dark appearance or Increase Contrast. Shadows are exempt; so is a line that ends in
// `// fixed color: <reason>`.
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const dirs = ['Sources/MailUI', 'Sources/CourierMac', 'Sources/CourieriOS'];
const exempt = new Set(['Sources/MailUI/Style.swift', 'Sources/MailUI/CalendarText.swift']);
const named = 'white|black|gray|grey|orange|red|green|blue|yellow|indigo|purple|pink|teal|mint|cyan|brown';
const rules = [
  [/Color\((white|red):/, 'Color(white:) or Color(red:green:blue:)'],
  [new RegExp(`\\bColor\\.(${named})\\b`), 'a named system color'],
  [new RegExp(`(foregroundStyle|foregroundColor|background|fill|tint|strokeBorder|stroke)\\((\\s*[^)]*[?:,]\\s*)?\\.(${named})\\b`), 'a named system color'],
  [new RegExp(`case \\.\\w+: \\.(${named})\\b`), 'a named system color'],
  [/NSColor\((white|srgbRed|calibratedWhite):/, 'a fixed NSColor'],
  [/NSColor\(rgb: 0x/, 'a fixed NSColor'],
  [/UIColor\((white|red):/, 'a fixed UIColor'],
];

let failures = 0;
for (const dir of dirs) {
  for (const f of readdirSync(dir).filter((n) => n.endsWith('.swift'))) {
    const path = join(dir, f);
    if (exempt.has(path)) continue;
    readFileSync(path, 'utf8').split('\n').forEach((line, i) => {
      const code = line.replace(/\/\/.*$/, '');
      if (/\.shadow\(color:/.test(code) || /\/\/ fixed color: \S/.test(line)) return;
      for (const [re, what] of rules) {
        if (re.test(code)) {
          console.error(`${path}:${i + 1}: ${what}; use a Theme color: ${line.trim()}`);
          failures++;
          break;
        }
      }
    });
  }
}
if (failures) {
  console.error(`check-colors: ${failures} fixed color(s) in view code`);
  process.exit(1);
}
console.log('check-colors: ok');
