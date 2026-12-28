const hostName = 'io.macuse.computer_use';
// What this file implements, reported by browser_status. Chrome keeps the manifest it first read
// when an extension is re-enabled rather than reloaded, so the manifest version can lag the code.
export const extensionVersion = '1.6.0';
const sessions = new Map();
let creatingTab = false;
const activatedDuringCreation = new Set();
let port;
let requests = Promise.resolve();
// The native host waits 35 s for an answer; answer first, even when a page never does.
const requestDeadlineMs = 30000;
const expired = Symbol('expired');

// Resolves to `expired` when the promise takes longer; the promise itself keeps running.
function within(promise, ms) {
  let timer;
  const limit = new Promise(resolve => { timer = setTimeout(() => resolve(expired), ms); });
  return Promise.race([promise, limit]).finally(() => clearTimeout(timer));
}

// Closing is browser-side work, but nothing may hold the request queue, so it is bounded too.
const release = session => within(handleRequest({operation: 'browser_close', session}).catch(() => {}), 5000);

// Runs in this extension's isolated world, without exposing references to page scripts. The only
// attribute it changes is the target of a link or form that would open another tab. The page cannot tell whether the user
// is looking at it (keepAwake makes it report "visible"), so the service worker
// checks tab selection before and after every call.
//
// The page is read as rows in document order: text as it is, controls as `[ref] role "name" = "value"`.
// A control keeps its ref while its document lives, so a reply only has to carry the rows that changed.
export function pageOperation(operation, args = {}) {
  // executeScript drops thrown messages; with reportErrors the reason is returned instead.
  try {
    const selector = 'a,button,input,textarea,select,summary,[role],[tabindex],[contenteditable],[aria-live]';
    const refs = globalThis.__macUseSnapshot ??= new Map();
    // Not crypto.randomUUID: a page over plain http has none.
    const page = globalThis.__macUsePage ??= {prefix: Math.random().toString(16).slice(2, 6).padEnd(4, '0'), next: 0, ids: new WeakMap()};
    // The characters of icon fonts and zero-width spaces look like a name and say nothing.
    const clean = value => String(value ?? '').replace(/[\s\u200b\ue000-\uf8ff]+/g, ' ').trim();
    const cut = (value, length) => value.length > length ? `${value.slice(0, length)}…` : value;
    // A long text with its length and its end, or what is typed into it would not show.
    const abridged = (text, length) => text.length > length + 40 ? `${text.slice(0, length)}… (${text.length} characters) …${text.slice(-40)}` : text;
    const optionText = option => clean(option.text).slice(0, 200);
    const elementVisible = element => {
      const rect = element.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return false;
      for (let current = element; current; current = current.parentElement) {
        const style = getComputedStyle(current);
        if (style.visibility === 'hidden' || style.display === 'none' || Number(style.opacity) === 0) return false;
      }
      return true;
    };
    // Styled switches and checkboxes hide the real input and draw its label instead.
    const shown = element => (['checkbox', 'radio'].includes(element.type) && !elementVisible(element)
      && Array.from(element.labels || []).find(elementVisible)) || element;
    // Whether `node` is inside `element`, through shadow roots and slots.
    const within = (node, element) => {
      for (let current = node; current; current = current.assignedSlot || current.parentNode || current.host) if (current === element) return true;
      return false;
    };
    // The element in front of `element` at a point, if a click there would not reach it. A document
    // answers with the shadow host for everything inside it, so each shadow root is asked in turn.
    const coveringAt = (element, x, y) => {
      let top = document.elementFromPoint?.(x, y);
      for (let inner; top?.shadowRoot && (inner = top.shadowRoot.elementFromPoint(x, y)) && inner !== top;) top = inner;
      const reached = !top || within(top, element) || within(top, element.control) || Array.from(element.labels || []).some(label => within(top, label))
        // A closed shadow root only ever answers with its host.
        || (!top.shadowRoot && within(element, top) && element.getRootNode?.() !== top.getRootNode?.());
      return reached ? undefined : top;
    };
    const covering = element => {
      const rect = element.getBoundingClientRect();
      return coveringAt(element, rect.left + rect.width / 2, rect.top + rect.height / 2);
    };
    const liveRegion = element => ['status', 'alert'].includes(element.getAttribute('role')) || element.getAttribute('aria-live') !== null;
    const ownName = element => {
      const by = (element.getAttribute('aria-labelledby') || '').split(/\s+/).map(id => id && document.getElementById?.(id)?.innerText).filter(Boolean).join(' ');
      return clean(element.getAttribute('aria-label')) || clean(by);
    };
    const nameOf = element => {
      if (element.tagName === 'INPUT' && ['submit', 'button', 'reset'].includes(element.type)) return clean(element.value) || element.type;
      const label = element.labels?.[0];
      // A label that wraps its field also holds the text of the field's options.
      const around = label && (clean(Array.from(label.childNodes || []).filter(node => !node.contains?.(element)).map(node => node.textContent).join(' ')) || clean(label.innerText));
      const field = ['INPUT', 'TEXTAREA', 'SELECT'].includes(element.tagName) || element.isContentEditable;
      return ownName(element) || around || (field ? '' : clean(element.innerText))
        || clean(element.getAttribute('placeholder') || element.getAttribute('title') || element.querySelector?.('img[alt]')?.alt || element.getAttribute('name'));
    };
    const valueOf = element => {
      if (['checkbox', 'radio', 'password', 'submit', 'button', 'reset'].includes(element.type)) return '';
      if (element.tagName === 'SELECT') return clean(element.options[element.selectedIndex]?.text);
      if (element.isContentEditable) return clean(element.innerText);
      return ['INPUT', 'TEXTAREA'].includes(element.tagName) ? String(element.value ?? '') : '';
    };
    // The state of a box, a switch or a radio button as "true", "false" or "mixed"; null for anything else.
    const checkedOf = element => ['checkbox', 'radio'].includes(element.type)
      ? (element.indeterminate ? 'mixed' : String(Boolean(element.checked))) : element.getAttribute('aria-checked');
    const elementSignature = element => ({
      role: element.getAttribute('role') || element.tagName.toLowerCase(),
      name: nameOf(element).slice(0, 500),
      type: element.type || '',
      disabled: Boolean(element.disabled || element.getAttribute('aria-disabled') === 'true'),
      readOnly: Boolean(element.readOnly),
      checked: Boolean(element.checked),
      href: element.getAttribute('href') || '',
      value: abridged(valueOf(element), 1000)
    });
    const same = (one, other) => JSON.stringify(one) === JSON.stringify(other);
    // A control without a name is told apart by its icon and by what its author called it.
    const hintOf = element => {
      const icon = element.querySelector?.('use') || element.querySelector?.('i[class],svg[class]');
      return cut(clean([icon && (icon.getAttribute('href') || icon.getAttribute('xlink:href') || icon.getAttribute('class')),
        element.getAttribute('data-testid') || element.id || element.getAttribute('class')].filter(Boolean).join(' ')), 60);
    };
    const describe = (element, signature = elementSignature(element), brief = false) => {
      const {tagName: tag, type} = element;
      const role = element.getAttribute('role') || {A: 'link', TEXTAREA: 'textbox'}[tag]
        || (tag !== 'INPUT' ? tag.toLowerCase() : ['checkbox', 'radio', 'file', 'range', 'submit', 'button', 'reset', 'password', 'date', 'number'].includes(type) ? type : 'textbox');
      const state = (key, on, off) => ({true: on, false: off})[element.getAttribute(`aria-${key}`)];
      const name = brief ? ownName(element) || cut(signature.name, 80) : cut(signature.name, 160);
      const hint = !name && hintOf(element);
      return [role, name && `"${name}"`, hint && `(unlabelled: ${hint})`, signature.value && `= "${abridged(valueOf(element), 200)}"`,
        // A password is never shown, but without a sign of it a filled field looks as if it still had to be.
        type === 'password' && element.value && 'filled',
        {true: 'checked', false: 'unchecked', mixed: 'partly checked'}[checkedOf(element)],
        state('expanded', 'expanded', 'collapsed'), state('selected', 'selected'), state('pressed', 'pressed', 'not pressed'),
        element.getAttribute('aria-current') && element.getAttribute('aria-current') !== 'false' && 'current',
        signature.disabled && 'disabled', signature.readOnly && 'read-only',
        tag === 'SELECT' && `options: ${Array.from(element.options).slice(0, 20).map(option => cut(clean(option.text), 40)).join(' | ')}${element.options.length > 20 ? ' | …' : ''}`,
      ].filter(Boolean).join(' ');
    };
    const read = () => {
      const lines = [];
      const ignored = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'title', 'desc', 'defs', 'style', 'script']);
      let text = '', visited = 0;
      const flush = (prefix = '') => { const row = clean(text).replace(/( ?\|)+$/, ''); text = ''; if (row) lines.push({row: prefix + abridged(row, 2000)}); };
      const visit = (node, parent) => {
        if (node.nodeType === 3) { if (parent.seen && !parent.muted) text += node.data; return; }
        if (node.nodeType !== 1 || ignored.has(node.tagName) || ++visited > 20000) return;
        if (node.tagName === 'BR') { flush(); return; }
        const style = getComputedStyle(node);
        const standIn = node.type === 'file' || shown(node) !== node;
        if ((style.display === 'none' || Number(style.opacity) === 0) && !standIn) return;
        const seen = style.visibility === 'visible', pointer = style.cursor === 'pointer';
        const block = !/^(inline|contents|table-cell)/.test(style.display);
        if (block) flush(); else if (style.display === 'table-cell' && clean(text)) text += ' | ';
        const rect = node.getBoundingClientRect();
        // Pages also put click handlers on plain elements; the pointer cursor, which children inherit, gives them away.
        const clickable = pointer && !parent.pointer && !parent.control;
        const listed = (node.matches(selector) || clickable) && (standIn || (seen && rect.width > 0 && rect.height > 0));
        if (listed) {
          const holds = !standIn && Boolean(node.shadowRoot || node.querySelector?.(selector));
          // A container is a row only when it can be used itself or says what it is.
          if (!holds || node.tabIndex >= 0 || clickable || liveRegion(node) || ownName(node) || ['dialog', 'alertdialog'].includes(node.getAttribute('role'))) {
            flush();
            const signature = elementSignature(node);
            lines.push({element: node, signature, brief: holds});
            if (!holds && signature.name.length <= 160) return;
          }
        }
        if (node.tagName === 'IFRAME') { flush(); if (seen && rect.width > 1) lines.push({row: `iframe "${cut(node.title || node.src, 120)}" (its content is not read)`}); return; }
        const inner = {seen, pointer, control: listed || parent.control, muted: parent.muted || (node.tagName === 'LABEL' && Boolean(node.control))};
        const children = node.shadowRoot ? node.shadowRoot.childNodes : node.tagName === 'SLOT' && node.assignedNodes().length ? node.assignedNodes() : node.childNodes;
        for (const child of children || []) visit(child, inner);
        if (block) flush(/^H[1-6]$/.test(node.tagName) ? `${'#'.repeat(node.tagName[1])} ` : '');
      };
      // An SVG or XML document has no body.
      const root = document.body || document.documentElement;
      if (root) visit(root, {});
      flush();
      for (const line of lines) {
        if (!line.element) continue;
        line.ref = page.ids.get(line.element);
        if (!line.ref) page.ids.set(line.element, line.ref = `${page.prefix}.${page.next++}`);
        const top = covering(shown(line.element));
        line.hint = line.signature.name ? '' : hintOf(line.element);
        line.row = `[${line.ref}] ${describe(line.element, line.signature, line.brief)}`;
        line.covered = Boolean(top);
      }
      if (visited > 20000) lines.push({row: '… the page has more than 20000 elements; the rest was not read'});
      if (refs.size > 5000) for (const [ref, entry] of refs) if (!entry.element.isConnected) refs.delete(ref);
      return lines;
    };
    const deliver = line => refs.set(line.ref, {element: line.element, signature: line.signature});
    const around = element => cut(clean(element.closest?.('tr,li,[role=row],[role=listitem],article,fieldset,section')?.innerText), 80);
    const find = ref => {
      const entry = refs.get(ref);
      if (!entry?.element.isConnected) {
        // The page may have drawn the same control again, or an equal one that belongs to something
        // else; only the caller can tell, so it is named and not taken.
        const alike = entry ? read().filter(line => line.element && same(line.signature, entry.signature)).slice(0, 3) : [];
        alike.forEach(deliver);
        throw new Error(`stale_reference: that control is no longer on the page. ${alike.length
          ? `An equal one is there now: ${alike.map(line => line.row + (around(line.element) && ` in "${around(line.element)}"`)).join('; ')}.` : 'Take a new browser_snapshot.'}`);
      }
      if (entry.element.type !== 'file' && !elementVisible(shown(entry.element))) throw new Error('stale_reference: that control is no longer visible. Take a new browser_snapshot.');
      const now = elementSignature(entry.element);
      if (!same(now, entry.signature)) {
        entry.signature = now;
        throw new Error(`stale_reference: ${ref} changed and is now ${describe(entry.element, now)}. Use it again only if that is the control you mean.`);
      }
      return entry.element;
    };
    const cover = top => {
      const dialogs = 'dialog,[role=dialog],[role=alertdialog]';
      const dialog = top.closest?.(dialogs) || top.querySelector?.(dialogs) || top;
      return new Error(`element is covered by ${describe(dialog, elementSignature(dialog), true)}`);
    };
    // Chrome shows a tab that a page opens to the user, and this session would stay behind on the old page.
    const stayHere = element => {
      const opensTab = target => target && !/^_(self|parent|top)$/i.test(target) && !Array.from(document.querySelectorAll('iframe,frame')).some(frame => frame.name === target);
      for (const [node, name] of [[element.closest?.('a[href],area[href]'), 'target'], [element.form, 'target'], [element, 'formtarget']]) {
        if (node && opensTab(node.getAttribute(name) ?? (name === 'target' ? document.querySelector('base[target]')?.target : ''))) node.setAttribute(name, '_self');
      }
    };
    Object.assign(page, {find, shown, coveringAt, cover, stayHere});
    if (operation === 'browser_act') {
      const element = args.ref ? find(args.ref) : undefined;
      if (args.action !== 'scroll' && !element) throw new Error('stale_reference: take a new browser_snapshot.');
      if (element && (element.disabled || element.getAttribute('aria-disabled') === 'true')) {
        throw new Error('The element is disabled.');
      }
      if (element && args.action !== 'scroll' && covering(shown(element))) {
        // A bar that stays at the edge of the window only covers what is scrolled under it.
        shown(element).scrollIntoView({block: 'center', inline: 'nearest', behavior: 'instant'});
        const top = covering(shown(element));
        if (top) throw cover(top);
      }
      if (element && args.action !== 'scroll') stayHere(element);
      switch (args.action) {
        case 'click':
          element.click();
          break;
        case 'fill':
        case 'type': {
          const text = String(args.text ?? '');
          element.focus({preventScroll: true});
          if (element.tagName === 'SELECT') {
            if (args.action !== 'fill') throw new Error('Use fill to choose an option of a select.');
            // By what the page shows: in a list whose values count from 0, "4" is the value of the option "5".
            const option = Array.from(element.options).find(item => optionText(item) === optionText({text}))
              || Array.from(element.options).find(item => item.value === text);
            if (!option || option.disabled) throw new Error('No enabled option matches the given value or text.');
            element.selectedIndex = option.index;
          } else if (element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement || element instanceof HTMLSelectElement) {
            if (element.readOnly) throw new Error('The field is read-only.');
            const prototype = element instanceof HTMLInputElement ? HTMLInputElement.prototype
              : element instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLSelectElement.prototype;
            const value = args.action === 'type' ? element.value + text : text;
            Object.getOwnPropertyDescriptor(prototype, 'value').set.call(element, value);
          } else if (element.isContentEditable) {
            element.textContent = (args.action === 'type' ? element.textContent : '') + text;
          } else {
            throw new Error('The element is not an editable field.');
          }
          element.dispatchEvent(new Event('input', {bubbles: true}));
          element.dispatchEvent(new Event('change', {bubbles: true}));
          break;
        }
        case 'scroll':
          (element || window).scrollBy({left: args.delta_x ?? 0, top: args.delta_y ?? 600, behavior: 'instant'});
          break;
        default:
          throw new Error('Unsupported browser action.');
      }
      return {acted: true};
    }
    const lines = read();
    const key = line => line.element ? `${line.row}\n${JSON.stringify(line.signature)}` : line.row;
    const refOf = row => row.match(/^\[([^\]]+)\]/)?.[1];
    const before = page.rows;
    const needles = String(args.query ?? '').toLowerCase().split('|').map(part => part.trim()).filter(Boolean);
    const partial = needles.length > 0 || Boolean(args.changes && before);
    const tally = rows => rows.reduce((times, row) => times.set(row, (times.get(row) || 0) + 1), new Map());
    let picked = lines, gone = 0, sorted = false;
    if (needles.length) {
      picked = lines.filter(line => needles.some(needle => `${line.row}\n${line.signature?.value ?? ''}\n${line.signature?.href ?? ''}`.toLowerCase().includes(needle)));
    } else if (partial) {
      const known = tally(before);
      picked = lines.filter(line => { const count = known.get(key(line)); if (count) known.set(key(line), count - 1); return !count; });
      // A control that is still there with a new state is in the list, not gone.
      const still = new Set(picked.map(line => line.ref).filter(Boolean));
      for (const [row, count] of known) if (!still.has(refOf(row))) gone += count;
      // A sorted table has the rows it had. What only a search has shown is in `before` without its place, so the last
      // whole read is what counts.
      const was = page.order ?? [], now = lines.map(key), [earlier, later] = [was, now].map(tally);
      const stayed = rows => rows.filter(row => earlier.get(row) === later.get(row)).join('\n');
      sorted = stayed(was) !== stayed(now);
    }
    // Equal controls are told apart by the text of the largest part of the page that holds only one of
    // them: its table row, its list item, its card.
    const twins = new Map();
    const above = element => element.parentElement || element.getRootNode?.().host;
    const kindOf = ({signature, hint}) => `${signature.role}\n${signature.name}\n${hint}`;
    for (const line of picked) {
      if (!line.element) continue;
      const kind = kindOf(line), holders = twins.get(kind) || new Map();
      for (let holder = line.element; holder; holder = above(holder)) holders.set(holder, (holders.get(holder) || 0) + 1);
      twins.set(kind, holders);
    }
    const placeOf = line => {
      const {element} = line, holders = twins.get(kindOf(line));
      let holder = element;
      while (holders.get(above(holder)) === 1) holder = above(holder);
      return holder === element || !above(holder) ? '' : cut(clean(holder.innerText), 100);
    };
    const rows = [], elements = [], linked = new Set();
    let optionRoom = 100000;
    const textOf = line => {
      let {row} = line;
      if (line.covered) row += ' covered';
      if (!partial || !line.element) return row;
      // Out of its place in the page, a row has to say which of several equal controls it is, and where a link goes.
      const place = placeOf(line);
      if (place) row += ` in "${place}"`;
      return needles.length && line.signature.href ? `${row} -> ${cut(line.element.href || line.signature.href, 300)}` : row;
    };
    // What does not fit is left out before the last quarter: a dialog or a message is often the last thing in a page.
    const texts = picked.map(textOf), order = [...texts.keys()], fitting = new Set();
    let room = args.limit ?? 20000;
    const fit = (indices, rest) => {
      for (const index of indices) {
        if (room <= rest || fitting.has(index) || texts[index].length >= room) return;
        room -= texts[index].length + 1;
        fitting.add(index);
      }
    };
    fit([...order].reverse(), room * 3 / 4);
    fit(order, 0);
    // A look the caller is not shown must not count as read, and a query shows only its matches: what
    // else changed since the last full reply still has to come with the next one.
    if (!args.peek && needles.length && before) {
      const seen = picked.filter((line, index) => fitting.has(index));
      const replaced = new Set(seen.map(line => line.ref).filter(Boolean));
      const keys = new Set(before);
      page.rows = [...before.filter(row => !replaced.has(refOf(row))), ...seen.filter(line => line.ref || !keys.has(line.row)).map(key)];
    } else if (!args.peek) {
      const missed = partial ? new Set(picked.filter((line, index) => !fitting.has(index))) : new Set();
      page.order = lines.map(key);
      page.rows = page.order.filter((row, index) => !missed.has(lines[index]));
    }
    for (const index of order) {
      if (!fitting.has(index)) {
        if (index === 0 || fitting.has(index - 1)) rows.push(`… ${picked.length - fitting.size} more rows: pass query to find something in them`);
        continue;
      }
      const line = picked[index];
      rows.push(texts[index]);
      if (!line.element) continue;
      if (!args.peek || args.deliver) deliver(line);
      if (!args.elements) continue;
      const {element, signature} = line;
      // Links with one name and one target are one choice; as several they share its probability.
      const link = signature.href && `${signature.name}\n${element.href}`;
      if (linked.has(link)) continue;
      if (link) linked.add(link);
      const item = {ref: line.ref, role: signature.role, name: signature.name, value: signature.value, type: signature.type};
      for (const flag of ['checked', 'disabled', 'readOnly']) if (signature[flag]) item[flag] = true;
      if (['true', 'false'].includes(checkedOf(element))) item.on = checkedOf(element) === 'true';
      if (line.hint) item.hint = line.hint;
      const place = placeOf(line);
      if (place) item.place = place;
      if (element.tagName === 'SELECT' && optionRoom > 0) {
        item.options = Array.from(element.options).slice(0, 250).map(option => ({text: optionText(option)}));
        for (const {text} of item.options) optionRoom -= text.length + 12;
      }
      if (line.covered) item.covered = true;
      if (liveRegion(element)) {
        const rect = element.getBoundingClientRect();
        if (rect.bottom <= 0 || rect.right <= 0 || rect.top >= globalThis.innerHeight || rect.left >= globalThis.innerWidth) item.offscreen = true;
      }
      elements.push(item);
    }
    if (gone) rows.push(`${gone} earlier row(s) gone`);
    // An overlay covers and frees everything behind it, so that is one line and not a row for each.
    const freed = partial && !needles.length ? lines.filter(line => !line.covered && page.covered?.has(line.ref)).map(line => line.ref) : [];
    if (freed.length) rows.push(`no longer covered: ${freed.slice(0, 10).join(', ')}${freed.length > 10 ? ` and ${freed.length - 10} more` : ''}`);
    if (!args.peek) page.covered = new Set(lines.filter(line => line.covered).map(line => line.ref));
    if (sorted) rows.push('the rows that stayed are in another order: take a browser_snapshot to see it');
    if (!rows.length) rows.push(needles.length ? 'no row matches the query' : partial ? 'nothing on the page changed' : 'the page shows nothing');
    if (performance.getEntriesByType('navigation')[0]?.domContentLoadedEventEnd === 0) rows.push('… the page is still being built: wait_for with stable: true returns when it is there');
    return {url: location.href, title: document.title, ready: document.readyState === 'complete',
      [partial && !needles.length ? 'changes' : 'rows']: rows.join('\n'), ...(needles.length ? {matches: picked.length} : {}), ...(args.elements ? {elements} : {})};
  } catch (error) {
    if (args.reportErrors) return {error: String(error?.message || error)};
    throw error;
  }
}

// Notes from here on when the page last changed. Typing, ticking and scrolling change no node.
export function settleBegin() {
  const watch = globalThis.__macUseWatch ??= {};
  watch.began = watch.last = performance.now();
  watch.note ??= () => { watch.last = performance.now(); };
  watch.observer?.disconnect();
  watch.observer = new MutationObserver(watch.note);
  watch.observer.observe(document, {subtree: true, childList: true, attributes: true, characterData: true});
  for (const type of ['input', 'change', 'scroll']) document.addEventListener(type, watch.note, true);
}

export function settlePoll() {
  const watch = globalThis.__macUseWatch;
  // A document that arrived after settleBegin has no notes.
  return watch ? {idle: performance.now() - watch.last, touched: watch.last > watch.began} : {arrived: true};
}

// The part of an address that belongs to one owner: example.com, example.com.br.
export function siteOf(url) {
  const parts = new URL(url).hostname.split('.');
  return parts.slice(/^(com?|net|org|gov|edu|ac)$/.test(parts.at(-2)) && parts.at(-1).length === 2 ? -3 : -2).join('.');
}

// Requests the page sent since `mark` and still waits for, all of them or those to one site. An answer that
// keeps streaming counts for a second.
export function pendingRequests(open, mark, now = Date.now(), site) {
  let count = 0;
  for (const {sent, answered, url} of open?.values() ?? []) if (sent >= mark && !(now - answered > 1000) && (!site || siteOf(url) === site)) count++;
  return count;
}

// A request still open while the page has been still for `stillMs` is a poll or a stream, not the answer to the action.
// `answerMs` is how long a page that has not changed at all is given: some answer a click by a timer.
const settleLimits = {pollMs: 50, quietMs: 150, answerMs: 500, idleCapMs: 2000, stillMs: 3000, pendingCapMs: 10000};
// Fields that search while the user types wait about 300 ms before they ask.
const typingLimits = {...settleLimits, quietMs: 350};
// `quick` is for a caller that already knows its next step and only needs this one to have landed.
const limitsFor = (args, typing) => args.quick ? {...settleLimits, pollMs: 20, quietMs: 40} : typing ? typingLimits : settleLimits;

// Polled from the service worker because timers in a background tab are throttled.
export async function settle(session, limits = settleLimits, ctx) {
  const start = Date.now();
  let lastPending = start;
  for (;;) {
    await new Promise(resolve => setTimeout(resolve, limits.pollMs));
    const tab = await ownedTab(session, ctx);
    let poll;
    try {
      [{result: poll}] = await executePageScript({target: {tabId: tab.id}, func: settlePoll}, ctx);
    } catch {
      poll = {idle: 0};
    }
    if (poll?.arrived) {
      await loaded(session, ctx);
      return {settle_ms: Date.now() - start, settled: true};
    }
    const now = Date.now();
    // A page that was still loading its advertisements before the action says nothing about the action by it.
    const loading = tab.status === 'loading' && !limits.wasLoading;
    const pending = pendingRequests(debuggerTabs.get(tab.id)?.open, limits.mark ?? start) + (loading ? 1 : 0);
    const idle = poll?.idle ?? 1e9;
    if (pending > 0) lastPending = now;
    if (pending === 0 && idle >= limits.quietMs && (poll?.touched !== false || now - start >= (limits.answerMs ?? 0))) {
      return {settle_ms: now - start, settled: true};
    }
    const still = !loading && now - start >= limits.stillMs && idle >= limits.stillMs;
    if (still || now - start >= limits.pendingCapMs || (pending === 0 && now - lastPending >= limits.idleCapMs)) {
      return {settle_ms: now - start, settled: false};
    }
  }
}

export function loadPoll() {
  const watch = globalThis.__macUseWatch, load = performance.getEntriesByType('navigation')[0];
  // The scripts that build a page run before its DOMContentLoaded, when the document already counts as interactive.
  return {isNew: !watch, idle: watch ? performance.now() - watch.last : 0, text: document.body?.innerText.length ?? 0,
    arriving: load?.responseEnd === 0, parsing: load ? !load.domContentLoadedEventEnd : document.readyState === 'loading',
    read: Boolean(globalThis.__macUsePage?.rows)};
}

const unanswered = tab => new Error(`The server of ${tab.pendingUrl || 'this page'} has not answered yet. The tab goes on loading; use wait_for with browser: true, or navigate again.`);

const loadLimits = {pollMs: 50, quietMs: 100, textMs: 300, stillTextMs: 1500, othersMs: 1000, capMs: 4000, lateMs: 14000};

// Waits until a new document has its content, so a page is not read as an empty shell. Its load event can be
// ten seconds later: that waits for every advertisement, and a page that polls is never done asking.
export async function loaded(session, ctx, limits = loadLimits) {
  const start = Date.now();
  let parsed, text, since;
  // Once per request: a page with a slow advertisement is still loading when it is read right after this.
  if (ctx) ctx.waited = true;
  for (;; await new Promise(resolve => setTimeout(resolve, limits.pollMs))) {
    const tab = await ownedTab(session, ctx);
    const state = debuggerTabs.get(tab.id);
    if (state?.dialog) return tab;
    const late = Date.now() - start >= limits.lateMs;
    // Until the server answers, the tab still holds the document it is leaving.
    if (!tab.url || tab.pendingUrl) {
      if (late) throw unanswered(tab);
      continue;
    }
    const [{result: page}] = await executePageScript({target: {tabId: tab.id}, func: loadPoll}, ctx);
    const now = Date.now();
    if (page?.isNew) {
      parsed = undefined;
      await executePageScript({target: {tabId: tab.id}, func: settleBegin}, ctx);
    }
    if (!page?.parsing) parsed ??= now;
    if (page?.text !== text) { text = page?.text; since = now; }
    const done = tab.status !== 'loading' && !pendingRequests(state?.open, 0) && (page?.idle ?? 1e9) >= limits.quietMs;
    if (done || page?.read) return tab;
    // Text that has stopped growing is the content, unless the page asks for more: for a moment anybody's
    // answer counts, then only that of its own site. Before its scripts ran a page needs more patience, and one
    // the server is still sending is not there.
    const still = text >= 200 && !page?.arriving ? now - since : 0;
    const site = now - parsed >= limits.othersMs ? siteOf(tab.url) : undefined;
    const shown = parsed && still >= limits.textMs && !pendingRequests(state?.open, 0, now, site);
    if (shown || still >= (parsed ? limits.stillTextMs : limits.capMs) || now - parsed >= limits.capMs || late) return tab;
  }
}

async function groupTab(tab) {
  const [existing] = await chrome.tabGroups.query({windowId: tab.windowId, title: 'mac-use'});
  if (existing) {
    return chrome.tabs.group({groupId: existing.id, tabIds: [tab.id]});
  }
  const groupId = await chrome.tabs.group({tabIds: [tab.id], createProperties: {windowId: tab.windowId}});
  await chrome.tabGroups.update(groupId, {title: 'mac-use', color: 'grey', collapsed: true});
  return groupId;
}

// ctx belongs to one request: `aborted` stops a request that outlived its deadline from acting
// later, and `allowActive` is the caller's decision to act on a tab the user is using.
async function ownedTab(session, ctx) {
  if (ctx?.aborted) throw new Error('This request was abandoned after its deadline.');
  const entry = sessions.get(session);
  if (!entry) throw new Error('No owned tab. Use browser_open first.');
  const tab = await chrome.tabs.get(entry.tabId);
  if ((entry.takenOver || tab.active) && !ctx?.allowActive) {
    throw new Error('human_activity: the user selected this tab. Prefer browser_close, then browser_open for a new background tab. If the work must happen in this tab, retry with allow_while_user_active: true, unless the user said not to interrupt them.');
  }
  return tab;
}

// A hidden tab renders no frames, so dialogs and animated UI never appear, and Chrome freezes
// tabs in a collapsed group, so page scripts never return. Focus emulation keeps the owned tab
// rendering and unfrozen while it stays a background tab. The debugger stays attached (Chrome
// shows its yellow bar) until browser_close.
async function keepAwake(tabId) {
  let state = debuggerTabs.get(tabId);
  if (!state) {
    await chrome.debugger.attach({tabId}, '1.3');
    state = {};
    debuggerTabs.set(tabId, state);
  }
  if (!state.awake) {
    await chrome.debugger.sendCommand({tabId}, 'Emulation.setFocusEmulationEnabled', {enabled: true});
    // Page events report a JavaScript dialog, which blocks every script in the page; network events
    // report what the page still waits for. Response bodies are not needed, so none are kept.
    await chrome.debugger.sendCommand({tabId}, 'Page.enable');
    state.open = new Map();
    await chrome.debugger.sendCommand({tabId}, 'Network.enable', {maxTotalBufferSize: 0, maxResourceBufferSize: 0});
    state.awake = true;
  }
  return state;
}

function validURL(raw) {
  const url = new URL(raw);
  if (!['http:', 'https:'].includes(url.protocol)) throw new Error('Only HTTP and HTTPS URLs are supported.');
  return url.href;
}

export async function handleRequest(request, ctx = {}) {
  const {operation, session, arguments: args = {}} = request;
  if (typeof session !== 'string' || !/^[a-f0-9-]{36}$/i.test(session)) throw new Error('Invalid browser session.');
  if (args.allow_while_user_active !== undefined && typeof args.allow_while_user_active !== 'boolean') throw new Error('allow_while_user_active must be a boolean.');
  if (args.query !== undefined && typeof args.query !== 'string') throw new Error('query must be a string.');
  ctx.allowActive = args.allow_while_user_active === true;
  if (operation === 'browser_status') return {connected: true, mode: 'current_chrome_profile', hasTab: sessions.has(session), version: extensionVersion};
  if (operation === 'browser_close') {
    const entry = sessions.get(session);
    if (!entry) return {closed: false, released: false};
    // A tab that a script opened since the last look is told now or never.
    const opened = debuggerTabs.get(entry.tabId)?.opened;
    const released = {released: true, ...(opened === undefined ? {} : {tab_opened: opened})};
    if (debuggerTabs.has(entry.tabId)) {
      await chrome.debugger.detach({tabId: entry.tabId});
      debuggerTabs.delete(entry.tabId);
    }
    let tab;
    try { tab = await chrome.tabs.get(entry.tabId); }
    catch {
      sessions.delete(session);
      return {closed: false, ...released};
    }
    if (entry.takenOver || tab.active) {
      sessions.delete(session);
      return {closed: false, ...released};
    }
    sessions.delete(session);
    try {
      await chrome.tabs.remove(entry.tabId);
      return {closed: true, ...released};
    } catch {
      return {closed: false, ...released};
    }
  }
  if (operation === 'browser_open') {
    const url = validURL(args.url);
    if (sessions.has(session)) {
      const entry = sessions.get(session);
      const tab = await chrome.tabs.get(entry.tabId).catch(() => undefined);
      if (tab && !tab.active && !entry.takenOver) return handleRequest({operation: 'browser_navigate', session, arguments: args}, ctx);
      // The user took the previous tab; leave it to them and open another.
      await handleRequest({operation: 'browser_close', session});
    }
    if (sessions.size >= 32) throw new Error('Release an existing mac-use browser session first.');
    const window = await chrome.windows.getLastFocused({windowTypes: ['normal']});
    if (window.incognito) throw new Error('Open a regular Chrome window in the profile you want to use.');
    // Navigate only as part of creating a new inactive tab; never update an existing one.
    activatedDuringCreation.clear();
    creatingTab = true;
    let tab;
    try { tab = await chrome.tabs.create({windowId: window.id, url, active: false}); }
    finally { creatingTab = false; }
    sessions.set(session, {tabId: tab.id, takenOver: tab.active || activatedDuringCreation.has(tab.id)});
    activatedDuringCreation.clear();
    if (!tab.active && !sessions.get(session)?.takenOver) {
      await chrome.tabs.update(tab.id, {muted: true});
      // Wake the tab before it joins the collapsed group. The next call retries a failed attach.
      try { await keepAwake(tab.id); } catch {}
      // Grouping is cosmetic; a failure must not fail browser_open.
      try { sessions.get(session).groupId = await groupTab(tab); } catch {}
    }
    // The tab is open whatever happens next, so a page that cannot be read yet does not fail the call.
    try {
      await loaded(session, ctx);
      return await handleRequest({operation: 'browser_snapshot', session, arguments: args}, ctx);
    } catch (error) {
      return {url, loading: true, next: `The tab is open but its page was not read: ${error.message}`};
    }
  }
  if (extendedTools.includes(operation)) return extendedRequest(operation, session, args, ctx);
  if (!['browser_snapshot', 'browser_act'].includes(operation)) throw new Error('Unknown browser operation.');
  if (operation === 'browser_act') {
    if (!['click', 'fill', 'type', 'scroll'].includes(args.action)) throw new Error('Unsupported browser action.');
    if (args.action !== 'scroll' && typeof args.ref !== 'string') throw new Error('An element ref from browser_snapshot is required.');
    if (['delta_x', 'delta_y'].some(key => args[key] !== undefined && !Number.isFinite(args[key]))) throw new Error('Scroll distances must be finite.');
  }
  let tab = await ownedTab(session, ctx);
  // Snapshots and DOM actions do not need the debugger; without it the deadline still bounds the call.
  try { await keepAwake(tab.id); } catch {}
  if (debuggerTabs.get(tab.id)?.dialog) return {dialog: debuggerTabs.get(tab.id).dialog};
  if (tab.status === 'loading' && !ctx.waited) tab = await loaded(session, ctx);
  if (new URL(tab.url).protocol !== 'about:') validURL(tab.url);
  const run = (world, func, funcArgs) => executePageScript({target: {tabId: tab.id}, world, func, args: funcArgs}, ctx);
  const wasLoading = tab.status === 'loading';
  let settled = {};
  if (operation === 'browser_act') {
    const mark = Date.now();
    await run('ISOLATED', settleBegin);
    const [acted] = await run('ISOLATED', pageOperation, [operation, {...args, reportErrors: true}]);
    if (acted?.result?.error) throw new Error(acted.result.error);
    if (!acted?.result) throw new Error('The page did not answer the action.');
    settled = await settle(session, {...limitsFor(args, ['fill', 'type'].includes(args.action)), mark, wasLoading}, ctx);
    args.changes = true;
  }
  const results = await run('ISOLATED', pageOperation, ['browser_snapshot', {...args, reportErrors: true}]);
  // Selection during the call withholds the result: it may show what the user is now doing.
  await ownedTab(session, ctx);
  if (!results[0]?.result || results[0].result.error) throw new Error(`The page did not return a snapshot${results[0]?.result ? `: ${results[0].result.error}` : '.'}`);
  // Not told in a look the caller is not shown, or it would be lost.
  const state = debuggerTabs.get(tab.id), opened = args.peek ? undefined : state?.opened;
  if (opened !== undefined) state.opened = undefined;
  return {...results[0].result, ...settled, ...(opened === undefined ? {} : {tab_opened: opened})};
}

async function executePageScript(options, ctx) {
  if (ctx?.aborted) throw new Error('This request was abandoned after its deadline.');
  const tab = await chrome.tabs.get(options.target.tabId);
  if (!tab.url) throw unanswered(tab);
  if (new URL(tab.url).protocol !== 'about:') {
    // By default Chrome holds a script back until the document is parsed, which can take a slow page ten seconds.
    try { return await chrome.scripting.executeScript({...options, injectImmediately: true}); }
    catch (error) {
      if (!/showing error page/.test(error?.message)) throw error;
      throw new Error(`The page did not load: Chrome shows an error page for ${tab.url}. Check the address or the server, then navigate again.`);
    }
  }
  // chrome.scripting cannot inject into about: pages; evaluate through the debugger instead.
  const source = {tabId: tab.id};
  const state = await keepAwake(tab.id);
  const command = (method, params = {}) => chrome.debugger.sendCommand(source, method, params);
  await command('Page.enable');
  const {frameTree} = await command('Page.getFrameTree');
  let contextId;
  if (options.world !== 'MAIN') {
    ({executionContextId: contextId} = await command('Page.createIsolatedWorld', {frameId: frameTree.frame.id, worldName: 'mac-use-about'}));
    state.contextId = contextId;
  }
  const result = await command('Runtime.evaluate', {
    expression: `(${options.func.toString()})(...${JSON.stringify(options.args || [])})`,
    ...(contextId ? {contextId} : {}), returnByValue: true
  });
  if (result.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description || result.exceptionDetails.text);
  return [{result: result.result?.value}];
}

// Per-tab debugger state, attached by keepAwake for as long as the tab is owned.
// Dialogs opened while detached are not observable.
const debuggerTabs = new Map();
const dialogWaiters = new Set();
chrome.debugger.onEvent.addListener((source, method, params) => {
  const state = debuggerTabs.get(source.tabId);
  if (!state) return;
  if (method === 'Page.javascriptDialogOpening') {
    state.dialog = params;
    for (const waiter of dialogWaiters) if (waiter.tabId === source.tabId) waiter.opened();
  }
  if (method === 'Page.javascriptDialogClosed') state.dialog = undefined;
  // Images, fonts, beacons and sockets do not decide whether a page can be read.
  if (method === 'Network.requestWillBeSent' && ['Document', 'Script', 'Stylesheet', 'XHR', 'Fetch'].includes(params.type)) state.open?.set(params.requestId, {sent: Date.now(), url: params.request?.url, loader: params.loaderId});
  if (method === 'Network.responseReceived' && state.open?.has(params.requestId)) state.open.get(params.requestId).answered = Date.now();
  if (method === 'Network.loadingFinished' || method === 'Network.loadingFailed') state.open?.delete(params.requestId);
  // Without a user gesture Chrome blocks it.
  if (method === 'Page.windowOpen' && params.userGesture) state.opened = params.url;
  // Nothing reports the end of what the previous document still waited for.
  if (method === 'Page.frameNavigated' && !params.frame.parentId) for (const [id, {loader}] of state.open ?? []) if (loader !== params.frame.loaderId) state.open.delete(id);
  if (method === 'Runtime.executionContextCreated') {
    const context = params.context;
    if (context.origin === `chrome-extension://${chrome.runtime.id}` || context.name === 'mac-use-about') state.contextId = context.id;
  }
});
chrome.debugger.onDetach.addListener(source => debuggerTabs.delete(source.tabId));

const extendedTools = ['browser_navigate', 'browser_click', 'browser_type', 'browser_pointer',
  'browser_dialog', 'browser_set_input_files', 'browser_download', 'page'];

// Runs in the same isolated world as snapshot references.
export function resolveTarget(args) {
  // executeScript drops thrown messages; with reportErrors the reason is returned instead.
  try {
    const page = globalThis.__macUsePage;
    const element = args.ref ? page?.find?.(args.ref) : args.css_selector ? document.querySelector(args.css_selector) : undefined;
    if ((args.ref || args.css_selector) && !element?.isConnected) throw new Error(args.ref ? 'stale_reference: take a new browser_snapshot.' : 'No element matches this css_selector.');
    if (!element) {
      if (!Number.isFinite(args.x) || !Number.isFinite(args.y) || args.x < 0 || args.y < 0 || args.x >= innerWidth || args.y >= innerHeight) throw new Error('A ref or finite viewport x,y is required.');
      return {x: args.x, y: args.y};
    }
    if (element.disabled || element.getAttribute('aria-disabled') === 'true') throw new Error('The element is disabled.');
    const target = page?.shown?.(element) ?? element;
    target.scrollIntoView({block: 'center', inline: 'nearest', behavior: 'instant'});
    const rect = target.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) throw new Error('The element is not visible.');
    // The middle can lie under a badge or a sticky bar while the rest of the control is free.
    let point, first;
    for (const [across, down] of [[0.5, 0.5], [0.2, 0.5], [0.8, 0.5], [0.5, 0.2], [0.5, 0.8]]) {
      const x = rect.left + rect.width * across, y = rect.top + rect.height * down;
      const hit = document.elementFromPoint(x, y);
      const top = page?.coveringAt ? page.coveringAt(target, x, y) : hit === target || target.contains(hit) ? undefined : hit;
      if (!top) { point = {x, y}; break; }
      first ??= top;
    }
    if (!point) throw page?.cover?.(first) ?? new Error('element is covered');
    if (args.follow) page?.stayHere?.(element);
    if (args.focus) {
      element.focus({preventScroll: true});
      if (args.replace) { if (element.select) element.select(); else getSelection().selectAllChildren(element); }
    }
    return {...point, href: element.href, ...(args.focus ? {singleLine: element.tagName === 'INPUT'} : {})};
  } catch (error) {
    if (args.reportErrors) return {error: String(error?.message || error)};
    throw error;
  }
}

export function pageQuery(args) {
  if (args.action === 'get_text') return (args.css_selector ? document.querySelector(args.css_selector) : document.body)?.innerText || '';
  return Array.from(document.querySelectorAll(args.css_selector)).slice(0, 200).map(element => ({
    tag: element.tagName.toLowerCase(), text: element.innerText,
    attributes: Object.fromEntries((args.attributes || []).map(name => [name, element.getAttribute(name)]))
  }));
}

async function extendedRequest(operation, session, args, ctx) {
  let tab = await ownedTab(session, ctx);
  const run = async (func, values, world = 'ISOLATED') => {
    await ownedTab(session, ctx);
    const result = await executePageScript({target: {tabId: tab.id}, world, func, args: values}, ctx);
    if (!result[0] || result[0].error) throw new Error('Page script failed.');
    await ownedTab(session, ctx);
    return result[0].result;
  };
  const allow = ctx.allowActive ? {allow_while_user_active: true} : {};
  const reading = {...allow, query: args.query, elements: args.elements};
  const snapshot = async extra => ({...await handleRequest({operation: 'browser_snapshot', session, arguments: {...reading, changes: true}}, ctx), ...extra});
  if (operation === 'browser_navigate') {
    if (typeof args.url !== 'string') throw new Error('url must be a string.');
    const url = new URL(args.url);
    if (!['http:', 'https:', 'about:'].includes(url.protocol)) throw new Error('Only HTTP, HTTPS and about URLs are supported.');
    // A page that failed to load, or never came, runs no script and has no refs to forget.
    await run(() => { globalThis.__macUseSnapshot = globalThis.__macUsePage = undefined; }, []).catch(error => { if (!/did not load|has not answered/.test(error.message)) throw error; });
    await keepAwake(tab.id).catch(() => {});
    await ownedTab(session, ctx);
    await chrome.tabs.update(tab.id, {url: url.href});
    await new Promise(resolve => setTimeout(resolve, 50));
    await loaded(session, ctx);
    return handleRequest({operation: 'browser_snapshot', session, arguments: reading}, ctx);
  }
  const began = Date.now(), wasLoading = tab.status === 'loading';
  // A script's answer is what it returns. The page is only worth reading again when the script changed it.
  const scriptResult = async value => {
    const result = {result: clip(value ?? null)};
    const {touched} = await run(settlePoll, []) ?? {};
    const now = await ownedTab(session, ctx);
    if (!pendingRequests(debuggerTabs.get(tab.id)?.open, began) && touched === false && (wasLoading || now.status !== 'loading') && now.url === tab.url) return {...result, url: now.url};
    await settle(session, {...settleLimits, mark: began, wasLoading}, ctx);
    return {...result, ...await handleRequest({operation: 'browser_snapshot', session, arguments: {...reading, changes: true, limit: 3000}}, ctx)};
  };
  if (operation === 'page') {
    if (!['execute_javascript', 'get_text', 'query_dom', 'click_element', 'insert_text', 'type_keystrokes'].includes(args.action)) throw new Error('Unsupported page action.');
    args = {...args, css_selector: args.css_selector || args.selector};
    if (args.action === 'get_text' || args.action === 'query_dom') {
      if (args.action === 'query_dom' && typeof args.css_selector !== 'string') throw new Error('css_selector is required.');
      if (args.attributes !== undefined && (!Array.isArray(args.attributes) || args.attributes.some(a => typeof a !== 'string'))) throw new Error('attributes must be strings.');
      return {result: clip(await run(pageQuery, [args]))};
    }
    if (args.action !== 'execute_javascript') return extendedRequest(args.action === 'click_element' ? 'browser_click' : 'browser_type', session,
      {...args, mode: args.action === 'type_keystrokes' ? 'keystrokes' : 'insert_text'}, ctx);
    if (typeof args.javascript !== 'string') throw new Error('javascript is required.');
  }
  if (operation === 'browser_download') {
    if (typeof args.ref !== 'string' || typeof args.directory !== 'string' || !args.directory.startsWith('/')) throw new Error('ref and absolute directory are required.');
    const target = await run(resolveTarget, [{...args, reportErrors: true}]);
    if (target?.error) throw new Error(target.error);
    if (!target?.href) throw new Error('The ref is not a link.');
    const url = validURL(target.href);
    await ownedTab(session, ctx);
    const id = await chrome.downloads.download({url, filename: `mac-use/${crypto.randomUUID()}`, saveAs: false, conflictAction: 'uniquify'});
    const deadline = Date.now() + 10000;
    for (;;) {
      await ownedTab(session, ctx);
      const [item] = await chrome.downloads.search({id});
      if (item?.state === 'complete') {
        try { return await snapshot({download_path: item.filename}); }
        catch (error) { throw new Error(`${error.message}; completed download remains at ${item.filename}`); }
      }
      if (item?.state === 'interrupted') throw new Error(`Download interrupted: ${item.error}`);
      if (Date.now() >= deadline) {
        await chrome.downloads.cancel(id);
        throw new Error('Download timed out and was cancelled.');
      }
      await new Promise(resolve => setTimeout(resolve, 100));
    }
  }
  if (operation === 'browser_type' && (typeof args.text !== 'string' || !['insert_text', 'keystrokes'].includes(args.mode ?? 'insert_text'))) throw new Error('text and valid mode are required.');
  if (operation === 'browser_dialog' && !['inspect', 'accept', 'dismiss'].includes(args.action)) throw new Error('Unsupported dialog action.');
  if (operation === 'browser_dialog' && args.prompt_text !== undefined && typeof args.prompt_text !== 'string') throw new Error('prompt_text must be a string.');
  if (operation === 'browser_set_input_files' && (typeof args.ref !== 'string' || !Array.isArray(args.paths) || args.paths.some(p => typeof p !== 'string' || !p.startsWith('/') || p.includes('\0')))) throw new Error('ref and absolute paths are required.');
  if (operation === 'browser_pointer' && !['hover', 'right_click', 'double_click', 'scroll', 'drag'].includes(args.action)) throw new Error('Unsupported pointer action.');
  const source = {tabId: tab.id};
  let state;
  try { state = await keepAwake(tab.id); }
  catch (error) {
    // Chrome refuses its debugger on a page that holds a frame of another extension. What does not need it still works.
    if (operation === 'browser_click' && args.ref && (args.button ?? 'left') === 'left' && (args.click_count ?? 1) === 1) {
      return handleRequest({operation: 'browser_act', session, arguments: {...reading, action: 'click', ref: args.ref}}, ctx);
    }
    if (operation === 'browser_type' && args.ref && (args.mode ?? 'insert_text') === 'insert_text' && !args.text.endsWith('\n')) {
      return handleRequest({operation: 'browser_act', session, arguments: {...reading, action: args.replace ? 'fill' : 'type', ref: args.ref, text: args.text}}, ctx);
    }
    if (operation === 'page') {
      await run(settleBegin, []);
      const {value, error: failure} = await run(async code => {
        try { return {value: await (0, eval)(code)}; } catch (error) { return {error: String(error)}; }
      }, [args.javascript], 'MAIN');
      if (failure) throw new Error(failure);
      return scriptResult(value);
    }
    throw new Error(`Chrome refused trusted input on this page (${error.message}). Use browser_act with a ref.`);
  }
  if (state.dialog && operation !== 'browser_dialog') return {dialog: state.dialog};
  const command = async (method, params = {}) => {
    await ownedTab(session, ctx);
    const result = await chrome.debugger.sendCommand(source, method, params);
    await ownedTab(session, ctx);
    return result;
  };
  const key = async (key, code, windowsVirtualKeyCode, text) => {
    await command('Input.dispatchKeyEvent', {type: 'keyDown', key, code, windowsVirtualKeyCode, text});
    await command('Input.dispatchKeyEvent', {type: 'keyUp', key, code, windowsVirtualKeyCode});
  };
  // The browser handles a dialog by itself; the page answers nothing while one is open.
  if (operation !== 'browser_dialog') await command('Runtime.enable');
  if (operation === 'browser_dialog') {
    if (args.action === 'inspect') return {dialog: state.dialog || null};
    await command('Page.handleJavaScriptDialog', {accept: args.action === 'accept', ...(args.prompt_text === undefined ? {} : {promptText: args.prompt_text})});
    state.dialog = undefined;
  } else if (operation === 'browser_set_input_files') {
    if (!state.contextId) throw new Error('Snapshot execution context unavailable. Take a browser_snapshot first.');
    const result = await command('Runtime.evaluate', {contextId: state.contextId,
      expression: `(() => { const element = globalThis.__macUseSnapshot?.get(${JSON.stringify(args.ref)})?.element; return element?.isConnected ? element : null; })()`, returnByValue: false});
    if (!result.result?.objectId || result.exceptionDetails) throw new Error('stale_reference: take a new browser_snapshot.');
    const objectId = result.result.objectId;
    try {
      const {node} = await command('DOM.describeNode', {objectId});
      if (node.attributes?.includes('disabled')) throw new Error('The element is disabled.');
      if (node.nodeName !== 'INPUT' || !node.attributes?.some((value, index, all) => value === 'type' && all[index + 1] === 'file')) throw new Error('Reference is not a file input.');
      await command('DOM.setFileInputFiles', {backendNodeId: node.backendNodeId, files: args.paths});
    } finally { await command('Runtime.releaseObject', {objectId}); }
  } else if (operation === 'page') {
    await run(settleBegin, []);
    const evaluate = async expression => {
      const result = await within(command('Runtime.evaluate', {expression, returnByValue: true, awaitPromise: true}), 20000);
      if (result === expired) throw new Error('The script did not finish within 20 seconds. It may still be running in the page.');
      return result;
    };
    let result = await evaluate(args.javascript);
    const reason = () => result.exceptionDetails?.exception?.description || result.exceptionDetails?.exception?.value || result.exceptionDetails?.text || '';
    // Refused before any of it ran, a script can be run again inside a function or a block. The same
    // error thrown while it ran comes with a stack, and then a second run could repeat an effect.
    const refused = !result.exceptionDetails?.stackTrace && !reason().includes('\n') ? reason() : '';
    if (/^SyntaxError: (Illegal return statement|await is only valid)/.test(refused)) result = await evaluate(`(async () => {${args.javascript}\n})()`);
    else if (/^SyntaxError: Identifier '.*' has already been declared/.test(refused)) result = await evaluate(`{${args.javascript}\n}`);
    if (result.exceptionDetails) throw new Error(String(reason()).split('\n').slice(0, 3).join(' '));
    if (state.dialog) return {dialog: state.dialog};
    return scriptResult(result.result?.value);
  } else {
    const point = async values => {
      const point = await run(resolveTarget, [{...values, reportErrors: true}]);
      if (point?.error) throw new Error(point.error);
      if (!Number.isFinite(point?.x) || !Number.isFinite(point?.y) || point.x < 0 || point.y < 0) throw new Error('A ref or finite viewport x,y is required.');
      return point;
    };
    // Counts the events of the input that arrive in the page. What goes into a frame, or an element that hides
    // its content, is not seen from here and counts as arrived.
    const watchInput = position => run(position => {
      const input = globalThis.__macUseInput ??= {};
      if (!input.listening) for (const type of ['pointermove', 'mousemove', 'pointerdown', 'mousedown', 'wheel', 'keydown', 'keyup']) window.addEventListener(type, () => { input.seen++; }, true);
      input.listening = true;
      const targetIn = root => position ? root.elementFromPoint(position.x, position.y) : root.activeElement;
      let target = targetIn(document);
      for (let inner; target?.shadowRoot && (inner = targetIn(target.shadowRoot)) && inner !== target;) target = inner;
      input.seen = !target || /^(I?FRAME|OBJECT|EMBED)$/.test(target.tagName) || (target.tagName.includes('-') && !target.shadowRoot) ? 1 : 0;
    }, [position]);
    // A document that came since then says by itself that the input arrived.
    const inputSeen = () => run(() => globalThis.__macUseInput?.seen ?? 1, []);
    const mouse = (type, position, extra = {}) => command('Input.dispatchMouseEvent', {type, ...position, ...extra});
    const click = async (position, button, count) => {
      if (!['left', 'right', 'middle'].includes(button) || ![1, 2, 3].includes(count)) throw new Error('Invalid button or click_count.');
      for (let n = 1; n <= count; n++) {
        await mouse('mouseMoved', position);
        await mouse('mousePressed', position, {button, clickCount: n});
        await mouse('mouseReleased', position, {button, clickCount: n});
      }
    };
    const checksTrustedInput = operation === 'browser_type' ? (args.mode ?? 'insert_text') === 'keystrokes' : !(operation === 'browser_pointer' && args.action === 'hover');
    await run(settleBegin, []);
    if (operation === 'browser_type') {
      const field = args.ref || args.css_selector ? await point({...args, focus: true, follow: true}) : {};
      if ((args.mode ?? 'insert_text') === 'insert_text') {
        // In a single-line field a line break has one meaning: submit.
        const submits = field.singleLine && /\r?\n$/.test(args.text);
        await command('Input.insertText', {text: submits ? args.text.replace(/\r?\n$/, '') : args.text});
        if (submits) await key('Enter', 'Enter', 13, '\r');
      } else {
        await watchInput(null);
        for (const character of args.text.replace(/\r\n/g, '\n')) {
          // A line break or a tab only submits or moves on as the key itself.
          if (character === '\n') await key('Enter', 'Enter', 13, '\r');
          else if (character === '\t') await key('Tab', 'Tab', 9, undefined);
          else {
            await command('Input.dispatchKeyEvent', {type: 'keyDown', key: character, text: character});
            await command('Input.dispatchKeyEvent', {type: 'keyUp', key: character});
          }
        }
      }
    } else {
      const at = async values => { const {x, y} = await point(values); return {x, y}; };
      const position = await at({...args, follow: operation === 'browser_click' || args.action === 'double_click'});
      const destination = operation === 'browser_pointer' && args.action === 'drag' ? await at({ref: args.to_ref, x: args.to_x, y: args.to_y}) : null;
      await watchInput(position);
      if (operation === 'browser_click') await click(position, args.button ?? 'left', args.click_count ?? 1);
      else if (args.action === 'hover') await mouse('mouseMoved', position);
      else if (args.action === 'right_click' || args.action === 'double_click') await click(position, args.action === 'right_click' ? 'right' : 'left', args.action === 'double_click' ? 2 : 1);
      else if (args.action === 'scroll') {
        const deltaX = args.delta_x ?? 0, deltaY = args.delta_y ?? 600;
        if (!Number.isFinite(deltaX) || !Number.isFinite(deltaY)) throw new Error('Scroll distances must be finite.');
        await mouse('mouseWheel', position, {deltaX, deltaY});
      } else {
        await mouse('mousePressed', position, {button: 'left', clickCount: 1});
        try { await mouse('mouseMoved', destination, {button: 'left', buttons: 1}); }
        finally { await mouse('mouseReleased', destination, {button: 'left', clickCount: 1}); }
      }
    }
    // Chrome can acknowledge input a moment before the page has it.
    for (let tries = 0; checksTrustedInput && args.text !== '' && await inputSeen() === 0; tries++) {
      if (tries === 5) throw new Error('trusted_input_not_delivered: Chrome dropped trusted input to this tab; use browser_act (click/fill/type) or browser_type mode insert_text.');
      await new Promise(resolve => setTimeout(resolve, 50));
    }
  }
  if (state.dialog) return {dialog: state.dialog};
  const settled = await settle(session, {...limitsFor(args, operation === 'browser_type'), mark: began, wasLoading}, ctx);
  if (state.dialog) return {dialog: state.dialog};
  return snapshot(settled);
}

// The host closes the connection, and with it every tab, on a message over 1 MB.
export function bounded(response) {
  return new TextEncoder().encode(JSON.stringify(response)).length <= 1000000 ? response
    : {id: response.id, ok: false, error: 'The answer is larger than 1 MB. Pass query, or a css_selector for a smaller part of the page.'};
}

// One value is cut far below that; no reader needs more of it.
function clip(value) {
  const text = typeof value === 'string' ? value : JSON.stringify(value) ?? '';
  return text.length <= 100000 ? value : `${text.slice(0, 100000)}… cut, ${text.length} characters in all`;
}

// One page that never answers (frozen, discarded or stuck in script) must not hold the queue
// and starve every later request. The abandoned request is aborted so it cannot act when the
// page wakes, and its tab is closed because an injected script may already be queued there.
// A JavaScript dialog also blocks the page, but only until browser_dialog handles it, so the
// call that opened it reports the dialog and keeps the tab.
export async function runRequest(request, deadlineMs = requestDeadlineMs, dialogGraceMs = 250) {
  const ctx = {aborted: false};
  const blocked = Symbol('blocked');
  const tabId = sessions.get(request.session)?.tabId;
  const waiter = {tabId};
  const dialog = new Promise(resolve => { waiter.opened = () => resolve(blocked); });
  dialogWaiters.add(waiter);
  const work = handleRequest(request, ctx);
  work.catch(() => {});
  let outcome;
  try {
    outcome = await Promise.race([within(work, deadlineMs), dialog]);
    // Input that was only dispatched may still return by itself; give it a moment.
    if (outcome === blocked && await within(work, dialogGraceMs) !== expired) outcome = await work;
    if (outcome !== expired && outcome !== blocked) return outcome;
  } finally {
    dialogWaiters.delete(waiter);
    ctx.aborted = true;
  }
  if (outcome === blocked && debuggerTabs.get(tabId)?.dialog) return {dialog: debuggerTabs.get(tabId).dialog};
  await release(request.session);
  throw new Error(`tab_unresponsive: the page did not answer within ${deadlineMs / 1000} seconds, so its tab was released. Use browser_open again.`);
}

function badge(text, title) {
  chrome.action.setBadgeText({text});
  chrome.action.setTitle({title});
}

function disconnected(connection, error) {
  if (port !== connection) return;
  port = undefined;
  badge('OFF', error || 'mac-use disconnected. Reconnecting automatically; click to retry now.');
  // Let any running request settle before releasing session handles.
  requests = requests.then(async () => {
    for (const session of [...sessions.keys()]) await release(session);
  });
}

function connect() {
  if (port) return;
  const connection = chrome.runtime.connectNative(hostName);
  const connectedAt = Date.now();
  port = connection;
  badge('ON', 'mac-use connected. Reconnects automatically.');
  connection.onMessage.addListener(request => {
    requests = requests.then(async () => {
      if (port !== connection) return;
      let response;
      try { response = {id: request.id, ok: true, ...(await runRequest(request))}; }
      catch (error) { response = {id: request.id, ok: false, error: String(error.message || error)}; }
      if (port === connection) connection.postMessage(bounded(response));
    }).catch(() => {});
  });
  connection.onDisconnect.addListener(() => {
    const error = chrome.runtime.lastError?.message;
    disconnected(connection, error);
    // A connection that fails at once is retried by the alarm, not in a tight loop.
    if (Date.now() - connectedAt >= 5000) setTimeout(connect, 1000);
  });
}

chrome.tabs.onActivated.addListener(({tabId}) => {
  if (creatingTab) activatedDuringCreation.add(tabId);
  for (const entry of sessions.values()) if (entry.tabId === tabId) entry.takenOver = true;
});
chrome.tabs.onRemoved.addListener(tabId => {
  for (const [session, entry] of sessions) if (entry.tabId === tabId) sessions.delete(session);
});
chrome.tabs.onUpdated.addListener((tabId, changeInfo) => {
  if (changeInfo.groupId === undefined) return;
  for (const entry of sessions.values()) {
    if (entry.tabId === tabId && entry.groupId !== undefined && changeInfo.groupId !== entry.groupId) {
      entry.takenOver = true;
    }
  }
});
chrome.action.onClicked.addListener(() => {
  if (!port) connect();
});
chrome.runtime.onInstalled.addListener(connect);
chrome.runtime.onStartup.addListener(connect);
chrome.alarms.create('keep-connected', {periodInMinutes: 0.5});
chrome.alarms.onAlarm.addListener(alarm => {
  if (alarm.name === 'keep-connected') connect();
});
connect();
