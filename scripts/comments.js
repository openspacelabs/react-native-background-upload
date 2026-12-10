#!/usr/bin/env node
const {execFileSync} = require('child_process');
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '..');
const BASELINE = path.join(ROOT, 'comments-baseline.json');
const SCOPE = /^(src\/|android\/|ios\/|react-native-background-upload\.podspec$)/;
const SLASH_EXTS = new Set(['.ts', '.tsx', '.js', '.kt', '.swift', '.h', '.m', '.mm', '.gradle']);
const HASH_EXTS = new Set(['.podspec']);
const PUBLIC_API = new Set(['src/types.ts', 'src/index.ts', 'src/testing.ts']);
const DIRECTIVE =
  /^(\/\/|\/\*)\s*(swift-tools-version|eslint-disable|eslint-enable|@ts-expect-error|@ts-ignore|prettier-ignore)/;

function scan(text, hash) {
  const out = [];
  let i = 0;
  let line = 1;
  let quote = null;
  const n = text.length;
  const ownLine = at => text.slice(text.lastIndexOf('\n', at - 1) + 1, at).trim() === '';
  while (i < n) {
    const c = text[i];
    if (quote) {
      if (quote === '"""' && text.startsWith('"""', i)) {
        quote = null;
        i += 3;
        continue;
      }
      if (c === '\\') {
        if (text[i + 1] === '\n') line++;
        i += 2;
        continue;
      }
      if (c === '\n') line++;
      if (quote !== '"""' && c === quote) quote = null;
      i++;
      continue;
    }
    if (text.startsWith('#"', i)) {
      const close = text.indexOf('"#', i + 2);
      const raw = text.slice(i, close < 0 ? n : close + 2);
      line += raw.split('\n').length - 1;
      i += raw.length;
      continue;
    }
    if (text.startsWith('"""', i)) {
      quote = '"""';
      i += 3;
      continue;
    }
    if (c === '"' || c === "'" || c === '`') {
      quote = c;
      i++;
      continue;
    }
    const lineComment = hash ? c === '#' : text.startsWith('//', i);
    if (lineComment) {
      let j = text.indexOf('\n', i);
      if (j < 0) j = n;
      out.push({start: line, end: line, block: false, own: ownLine(i), from: i, to: j, text: text.slice(i, j)});
      i = j;
      continue;
    }
    if (!hash && text.startsWith('/*', i)) {
      let j = text.indexOf('*/', i + 2);
      j = j < 0 ? n : j + 2;
      const body = text.slice(i, j);
      const lines = body.split('\n').length - 1;
      out.push({start: line, end: line + lines, block: true, own: ownLine(i), from: i, to: j, text: body});
      line += lines;
      i = j;
      continue;
    }
    if (c === '\n') line++;
    i++;
  }
  return out;
}

function group(comments) {
  const groups = [];
  for (const c of comments) {
    const prev = groups[groups.length - 1];
    const joinable = !c.block && !prev?.block && c.own && prev?.own && !DIRECTIVE.test(c.text);
    if (prev && joinable && !DIRECTIVE.test(prev.text) && c.start === prev.end + 1) {
      prev.end = c.start;
      prev.to = c.to;
      prev.text += '\n' + c.text;
    } else {
      groups.push({...c});
    }
  }
  return groups;
}

function exempt(file, g, text) {
  if (DIRECTIVE.test(g.text)) return true;
  if (!PUBLIC_API.has(file) || !g.text.startsWith('/**')) return false;
  const next = text.slice(g.to).split('\n').find(l => l.trim() !== '' && !DIRECTIVE.test(l.trim())) || '';
  return g.start === 1 || /^(export\b|\s)/.test(next);
}

function files() {
  return execFileSync('git', ['ls-files'], {cwd: ROOT, encoding: 'utf8'})
    .split('\n')
    .filter(f => SCOPE.test(f))
    .filter(f => SLASH_EXTS.has(path.extname(f)) || HASH_EXTS.has(path.extname(f)));
}

function groupsOf(file) {
  const text = fs.readFileSync(path.join(ROOT, file), 'utf8');
  return group(scan(text, HASH_EXTS.has(path.extname(file)))).filter(g => !exempt(file, g, text));
}

function inventory() {
  const result = {};
  for (const file of files()) {
    if (fs.existsSync(path.join(ROOT, file))) result[file] = groupsOf(file);
  }
  return result;
}

function counts() {
  const result = {};
  for (const [file, groups] of Object.entries(inventory())) {
    const lines = groups.reduce((sum, g) => sum + g.end - g.start + 1, 0);
    if (lines > 0) result[file] = lines;
  }
  return result;
}

function readBaseline() {
  return fs.existsSync(BASELINE) ? JSON.parse(fs.readFileSync(BASELINE, 'utf8')) : {};
}

function check() {
  const baseline = readBaseline();
  const current = counts();
  const grew = [];
  const shrank = [];
  for (const file of new Set([...Object.keys(baseline), ...Object.keys(current)])) {
    const was = baseline[file] || 0;
    const now = current[file] || 0;
    if (now > was) grew.push(`${file}: ${was} -> ${now}`);
    if (now < was) shrank.push(`${file}: ${was} -> ${now}`);
  }
  if (grew.length) {
    console.error('Comments are banned. These files have more comment lines than the baseline:');
    grew.forEach(l => console.error('  ' + l));
    console.error('Delete the new comments. See .claude/skills/delete-comment/SKILL.md.');
  }
  if (shrank.length) {
    console.error('These files have fewer comment lines than the baseline. Run `yarn comments:update`:');
    shrank.forEach(l => console.error('  ' + l));
  }
  process.exit(grew.length || shrank.length ? 1 : 0);
}

function update() {
  const baseline = readBaseline();
  const current = counts();
  const grew = Object.keys(current).filter(f => current[f] > (baseline[f] || 0));
  if (grew.length && !process.argv.includes('--init')) {
    console.error('The baseline only goes down. These files have more comment lines:');
    grew.forEach(f => console.error(`  ${f}: ${baseline[f] || 0} -> ${current[f]}`));
    process.exit(1);
  }
  const sorted = Object.fromEntries(Object.keys(current).sort().map(f => [f, current[f]]));
  fs.writeFileSync(BASELINE, JSON.stringify(sorted, null, 2) + '\n');
  const total = Object.values(current).reduce((a, b) => a + b, 0);
  console.log(`Baseline: ${total} comment lines in ${Object.keys(current).length} files.`);
}

function list() {
  const only = process.argv.slice(3);
  const rows = [];
  for (const [file, groups] of Object.entries(inventory())) {
    if (only.length && !only.some(p => file.startsWith(p))) continue;
    for (const g of groups) {
      rows.push({id: `${file}:${g.start}`, file, start: g.start, end: g.end, trailing: !g.own, text: g.text});
    }
  }
  console.log(JSON.stringify(rows, null, 1));
}

function removeGroup(text, g) {
  if (!g.own) {
    let from = g.from;
    while (from > 0 && (text[from - 1] === ' ' || text[from - 1] === '\t')) from--;
    return text.slice(0, from) + text.slice(g.to);
  }
  const lineStart = text.lastIndexOf('\n', g.from - 1) + 1;
  let lineEnd = text.indexOf('\n', g.to);
  lineEnd = lineEnd < 0 ? text.length : lineEnd + 1;
  const before = text.slice(0, lineStart);
  let after = text.slice(lineEnd);
  const prevLine = before.slice(0, -1).split('\n').pop();
  const nextBlank = /^[ \t]*\n/.test(after);
  if (nextBlank && (before === '' || prevLine.trim() === '' || /[{(\[]$/.test(prevLine.trim()))) {
    after = after.replace(/^[ \t]*\n/, '');
  } else if (prevLine.trim() === '' && before !== '' && /^[ \t]*[})\]]/.test(after)) {
    return before.replace(/\n[ \t]*\n$/, '\n') + after;
  }
  return before + after;
}

function strip() {
  const ids = new Set(JSON.parse(fs.readFileSync(process.argv[3], 'utf8')).map(x => x.id || x));
  const byFile = {};
  for (const id of ids) {
    const file = id.slice(0, id.lastIndexOf(':'));
    (byFile[file] = byFile[file] || []).push(id);
  }
  let removed = 0;
  const missing = [];
  for (const [file, fileIds] of Object.entries(byFile)) {
    const full = path.join(ROOT, file);
    const groups = groupsOf(file);
    const wanted = new Set(fileIds);
    const hits = groups.filter(g => wanted.has(`${file}:${g.start}`));
    fileIds.filter(id => !hits.some(g => `${file}:${g.start}` === id)).forEach(id => missing.push(id));
    let text = fs.readFileSync(full, 'utf8');
    for (const g of hits.sort((a, b) => b.from - a.from)) text = removeGroup(text, g);
    fs.writeFileSync(full, text);
    removed += hits.length;
  }
  console.log(`Removed ${removed} comments.`);
  if (missing.length) {
    console.error(`No comment at ${missing.length} ids (run strip before any other edit):`);
    missing.forEach(id => console.error('  ' + id));
    process.exit(1);
  }
}

const commands = {check, update, list, strip};
const command = commands[process.argv[2]];
if (!command) {
  console.error('Usage: node scripts/comments.js check | update [--init] | list [prefix...] | strip <ids.json>');
  process.exit(2);
}
command();
