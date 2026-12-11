// Cleans rich text (rules pasted from Word or Google Docs, or typed in the editor) down to safe, plain HTML.
// Keeps structure and basic formatting: headings, paragraphs, lists, bold, italic, underline, strikethrough,
// links, tables, quotes, line breaks. Drops fonts, sizes, colours, classes, scripts and every other attribute.
// Needs a DOM (DOMParser), so it runs in the browser only.

const KEEP = new Set(['P', 'BR', 'H2', 'H3', 'H4', 'UL', 'OL', 'LI', 'STRONG', 'EM', 'U', 'S', 'A',
  'TABLE', 'THEAD', 'TBODY', 'TR', 'TH', 'TD', 'BLOCKQUOTE', 'HR']);
const RENAME = { B: 'STRONG', I: 'EM', STRIKE: 'S', DEL: 'S', H1: 'H2', H5: 'H4', H6: 'H4' };
const BOXES = new Set(['DIV', 'SECTION', 'ARTICLE', 'MAIN', 'HEADER', 'FOOTER', 'ASIDE']);   // a paragraph, or unwrapped when it holds blocks
const DROP = new Set(['SCRIPT', 'STYLE', 'META', 'TITLE', 'LINK', 'HEAD', 'IFRAME', 'OBJECT', 'EMBED', 'SVG', 'MATH',
  'FORM', 'INPUT', 'BUTTON', 'SELECT', 'TEXTAREA', 'IMG', 'VIDEO', 'AUDIO', 'CANVAS', 'TEMPLATE', 'NOSCRIPT', 'XML']);
const BLOCK = new Set(['P', 'H2', 'H3', 'H4', 'UL', 'OL', 'LI', 'TABLE', 'BLOCKQUOTE', 'HR']);

const safeHref = h => (/^(https?:|mailto:)/i.test((h || '').trim()) ? h.trim() : null);

// Inline styles that Word and Google Docs use instead of tags.
function styleTags(el) {
  const st = (el.getAttribute('style') || '').toLowerCase().replace(/\s+/g, '');
  const out = [];
  const w = /font-weight:(bold|bolder|[6-9]00)/.exec(st);
  if (w) out.push('STRONG');
  if (/font-style:italic/.test(st)) out.push('EM');
  if (/text-decoration[a-z-]*:[^;]*underline/.test(st)) out.push('U');
  if (/text-decoration[a-z-]*:[^;]*line-through/.test(st)) out.push('S');
  return out;
}

// Word pastes list items as paragraphs (class MsoListParagraph..., style mso-list) with the bullet
// or number as text inside <span style="mso-list:Ignore">. Turn runs of them into real lists.
function fixWordLists(root) {
  root.querySelectorAll('[style*="mso-list:Ignore" i], [style*="mso-list: Ignore" i]').forEach(x => {
    x.setAttribute('data-marker', x.textContent.trim());
  });
  const isItem = p => p && p.nodeType === 1 && p.tagName === 'P'
    && (/MsoListParagraph/i.test(p.className) || /mso-list:\s*l\d/i.test(p.getAttribute('style') || ''));
  for (const p of [...root.querySelectorAll('p')]) {
    if (!isItem(p) || p.closest('li')) continue;
    const marker = p.querySelector('[data-marker]')?.getAttribute('data-marker') || '';
    const list = root.ownerDocument.createElement(/^[0-9a-z]+[.)]$/i.test(marker) ? 'ol' : 'ul');
    // Word names each list "l0", "l1", ... in the style: a new name starts a new list.
    const listId = p => (/mso-list:\s*(l\d+)/i.exec(p.getAttribute('style') || '') || [])[1] || '';
    const id = listId(p);
    p.before(list);
    let cur = p;
    while (isItem(cur) && listId(cur) === id) {
      const next = cur.nextElementSibling;
      cur.querySelectorAll('[data-marker]').forEach(m => m.remove());
      const li = root.ownerDocument.createElement('li');
      while (cur.firstChild) li.appendChild(cur.firstChild);
      list.appendChild(li);
      cur.remove();
      cur = next;
    }
  }
}

function clean(node, doc) {
  for (const child of [...node.childNodes]) {
    if (child.nodeType === 8) { child.remove(); continue; }          // comments (Word's conditional comments too)
    if (child.nodeType !== 1) continue;                               // text stays
    const tag = child.tagName.toUpperCase().replace(/^[A-Z]+:/, 'NS:');
    if (DROP.has(tag)) { child.remove(); continue; }
    clean(child, doc);
    // Google Docs wraps the whole paste in <b style="font-weight:normal">: not bold.
    const notBold = (tag === 'B' || tag === 'STRONG') && /font-weight:\s*(normal|[1-4]00)/i.test(child.getAttribute('style') || '');
    const wraps = styleTags(child);
    let name = RENAME[tag] || tag;
    if (notBold) name = 'SPAN';
    if (BOXES.has(tag)) name = [...child.children].some(c => BLOCK.has(c.tagName) || c.tagName === 'P') ? 'SPAN' : 'P';
    if (!KEEP.has(name)) {
      // Unknown or presentational tag (span, font, o:p, ...): keep its content, with any bold/italic it set.
      const frag = doc.createDocumentFragment();
      while (child.firstChild) frag.appendChild(child.firstChild);
      let inner = frag;
      for (const w of wraps) { const e = doc.createElement(w); e.appendChild(inner); inner = e; }
      child.replaceWith(inner);
      continue;
    }
    const el = doc.createElement(name);
    if (name === 'A') { const h = safeHref(child.getAttribute('href')); if (h) { el.setAttribute('href', h); el.setAttribute('target', '_blank'); el.setAttribute('rel', 'noopener'); } }
    if (name === 'TD' || name === 'TH') ['colspan', 'rowspan'].forEach(k => { const v = child.getAttribute(k); if (/^\d{1,2}$/.test(v || '')) el.setAttribute(k, v); });
    while (child.firstChild) el.appendChild(child.firstChild);
    let out = el;
    if (!BLOCK.has(name)) for (const w of wraps) { if (w !== name) { const e = doc.createElement(w); e.appendChild(out); out = e; } }
    else if (wraps.length) { const inner = doc.createDocumentFragment(); while (el.firstChild) inner.appendChild(el.firstChild);
      let x = inner; for (const w of wraps) { const e = doc.createElement(w); e.appendChild(x); x = e; } el.appendChild(x); }
    child.replaceWith(out);
  }
}

// Returns clean HTML. Empty paragraphs at the start and end are removed.
export function sanitizeHtml(html) {
  const doc = new DOMParser().parseFromString(`<body>${html || ''}</body>`, 'text/html');
  const body = doc.body;
  fixWordLists(body);
  clean(body, doc);
  // A list item from Google Docs holds a <p>: unwrap it so items do not get extra space.
  // A heading or paragraph cannot hold blocks (the editor can produce this when text is pasted into a heading).
  // Lift the blocks out; loose text before or between them keeps the outer tag.
  const holdsBlocks = e => [...e.children].some(c => BLOCK.has(c.tagName) || c.tagName === 'P');
  let bad;
  while ((bad = [...body.querySelectorAll('p, h2, h3, h4')].find(holdsBlocks))) {
    const parts = [];
    let run = null;
    for (const n of [...bad.childNodes]) {
      if (n.nodeType === 1 && (BLOCK.has(n.tagName) || n.tagName === 'P')) { run = null; parts.push(n); continue; }
      if (!run) { if (n.nodeType === 3 && !n.textContent.trim()) continue; run = doc.createElement(bad.tagName); parts.push(run); }
      run.appendChild(n);
    }
    bad.replaceWith(...parts);
  }
  body.querySelectorAll('li > p, td > p, th > p').forEach(p => { if (p.parentElement.children.length === 1) p.replaceWith(...p.childNodes); });
  // Line breaks left between blocks (Google Docs adds one at the end of a paste).
  [...body.childNodes].forEach(n => { if (n.nodeType === 1 && n.tagName === 'BR') n.remove(); });
  const empty = e => e && e.nodeType === 1 && e.tagName === 'P' && !e.textContent.trim() && !e.querySelector('br + *');
  while (empty(body.firstElementChild) && body.firstChild === body.firstElementChild) body.firstElementChild.remove();
  while (empty(body.lastElementChild)) body.lastElementChild.remove();
  return body.innerHTML.trim();
}

// Plain text to HTML: blank-line separated paragraphs, single newlines become <br>.
export function textToHtml(text) {
  const esc = s => s.replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  return String(text || '').split(/\r?\n\s*\r?\n/).map(p => p.trim()).filter(Boolean)
    .map(p => `<p>${esc(p).replace(/\r?\n/g, '<br>')}</p>`).join('');
}

// Stored rules that start with "<" are HTML (from the rich editor). Older rules are the "## / -" text format.
export const isHtmlRules = s => /^\s*</.test(s || '');
