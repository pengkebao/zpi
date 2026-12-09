// Minimal markdown → safe HTML. Escapes everything first, then applies a
// small set of block and inline rules. No raw HTML ever passes through.

export function renderMarkdown(src) {
  const lines = src.replace(/\r\n?/g, '\n').split('\n');
  const out = [];
  let i = 0;
  let para = [];

  const flushPara = () => {
    if (!para.length) return;
    out.push(`<p>${inline(para.join(' '))}</p>`);
    para = [];
  };

  while (i < lines.length) {
    const line = lines[i];

    // fenced code
    const fence = line.match(/^```(\w*)\s*$/);
    if (fence) {
      flushPara();
      const lang = fence[1];
      const code = [];
      i++;
      while (i < lines.length && !/^```\s*$/.test(lines[i])) code.push(lines[i++]);
      i++; // closing fence
      const escaped = esc(code.join('\n'));
      const copy = `<button class="copy-code" type="button" aria-label="复制代码">复制</button>`;
      // Long code blocks fold by default (pi TUI keeps scrollback compact);
      // short ones render open. The caret on the fold button points down
      // while OPEN and right while COLLAPSED so the state is unambiguous.
      const n = code.length;
      const folded = n > 25;
      out.push(`<pre data-lang="${esc(lang)}" data-folded="${folded ? '1' : '0'}"><code>${escaped}</code>${copy}${folded ? `<button class="code-fold" type="button" aria-expanded="false">展开（${n} 行）</button>` : ''}</pre>`);
      continue;
    }

    // heading
    const h = line.match(/^(#{1,6})\s+(.*)$/);
    if (h) {
      flushPara();
      out.push(`<h${h[1].length}>${inline(h[2])}</h${h[1].length}>`);
      i++;
      continue;
    }

    // list (unordered / ordered), simple one level
    const li = line.match(/^(\s*)([-*]|\d+\.)\s+(.*)$/);
    if (li) {
      flushPara();
      const ordered = /\d/.test(li[2]);
      const items = [];
      while (i < lines.length) {
        const m = lines[i].match(/^(\s*)([-*]|\d+\.)\s+(.*)$/);
        if (!m) break;
        items.push(`<li>${inline(m[3])}</li>`);
        i++;
      }
      out.push(`<${ordered ? 'ol' : 'ul'}>${items.join('')}</${ordered ? 'ol' : 'ul'}>`);
      continue;
    }

    // table (GFM): a header row, a |---|---| separator, then body rows.
    if (/^\s*\|.*\|\s*$/.test(line) && i + 1 < lines.length && /^\s*\|[\s:|-]+\|?\s*$/.test(lines[i + 1])) {
      flushPara();
      const cells = (row) => row.trim().replace(/^\|/, '').replace(/\|$/, '').split('|').map((c) => c.trim());
      const header = cells(line);
      i += 2; // header + separator
      const body = [];
      while (i < lines.length && /^\s*\|.*\|\s*$/.test(lines[i])) body.push(cells(lines[i++]));
      const th = header.map((c) => `<th>${inline(c)}</th>`).join('');
      const trs = body.map((r) => `<tr>${r.map((c) => `<td>${inline(c)}</td>`).join('')}</tr>`).join('');
      // Column count mismatch (ragged rows): pad/truncate is unnecessary —
      // browsers render short rows fine and extra cells overflow visibly.
      out.push(`<div class="tbl-wrap"><table><thead><tr>${th}</tr></thead><tbody>${trs}</tbody></table></div>`);
      continue;
    }

    // blank
    if (line.trim() === '') {
      flushPara();
      i++;
      continue;
    }

    para.push(line.trim());
    i++;
  }
  flushPara();
  return out.join('');
}

function inline(s) {
  // code spans first so their content is not further formatted
  const parts = [];
  let rest = s;
  while (true) {
    const m = rest.match(/`([^`]+)`/);
    if (!m) break;
    parts.push(fmt(rest.slice(0, m.index)));
    parts.push(`<code>${esc(m[1])}</code>`);
    rest = rest.slice(m.index + m[0].length);
  }
  parts.push(fmt(rest));
  return parts.join('');
}

function fmt(s) {
  // Bold first; then italic only where the asterisks are not part of a
  // bold pair (the lookbehind/ahead keep `**x**` from becoming `<em>*x</em>`).
  return esc(s)
    .replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>')
    .replace(/(^|[^*\w])\*(?!\s)([^*\n]+?)(?<!\s)\*(?![*\w])/g, '$1<em>$2</em>')
    .replace(/\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)/g, '<a href="$2" target="_blank" rel="noopener">$1</a>');
}

function esc(s) {
  return s
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}
